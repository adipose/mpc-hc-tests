# dlna-mock

A mock UPnP-AV / DLNA MediaRenderer, for testing DLNA **senders** without a
TV or a receiver.

It answers SSDP `M-SEARCH` on `239.255.255.250:1900`, serves a device
description and the AVTransport, RenderingControl and ConnectionManager
service descriptions over HTTP, and implements the SOAP actions a sender
drives a renderer with. The transport has a playback clock that advances in
real time while `PLAYING` and stops at the end of the media.

It also **fetches the `CurrentURI` over HTTP**: one `Range: bytes=<offset>-`
request from the playback position, read no further ahead of the clock than
a buffer (10 s by default), so the sender's media server sees a renderer
streaming for the whole length of the file rather than one request and then
silence. A seek starts a new request at the matching byte offset.

Every renderer failure it can act out is its own switch, so a sender can be
walked through one at a time.

Standard library only, Python 3.8 or later. No dependencies, no build step.

## What this is not

It is not a media renderer: it fetches bytes and models the transport, but
decodes and displays nothing. Codecs are never looked at, only the MIME type
in the `GetProtocolInfo` sink list a sender chooses by.

It does not do eventing. `SUBSCRIBE` is answered 501, so a sender has to poll
the transport, which is what most do with real renderers anyway.

## Usage

```
py -3 mock_dlna.py --bind 10.4.4.4 --name "Mock Renderer" --log mock.jsonl
```

`--bind` is the address the HTTP port listens on, the interface SSDP is
joined on, and the source address of the media fetch. A sender's discovery
usually skips loopback, so for a real sender it has to be one of the machine's
own LAN addresses. The default, `127.0.0.1`, is for exercising the mock by
hand.

The mock only answers searches and HTTP requests that come from the machine
it runs on (`--bind` and `127.0.0.1`), so other hosts on the LAN never see it
even though it is on the LAN's interface. `--answer-all` lifts that, for a
sender on another machine. It sends no unsolicited announcements unless asked
(`--notify`), and those go out with a multicast TTL of 1.

### The log

One event per line: human-readable on stdout, and with `--log FILE` also as
JSON lines, each with a local timestamp (`t`), seconds since start (`rel`) and
an event name (`ev`):

| `ev` | When |
| --- | --- |
| `up`, `down` | start, with the switches in force; exit, with every action counted |
| `ssdp-search` | a search the mock is the answer to; `answered` says whether it did |
| `ssdp-notify` | an announcement sent |
| `http-get` | the description or an SCPD fetched |
| `soap` | every action: `service`, `action`, `args`, `status`, and `out` or `fault` |
| `uri` | a URI taken, with what the DIDL-Lite said (`title`, `protocolInfo`, `duration`, `size`) |
| `state` | a transport state change, `old` to `new`, at `pos`, and `why` |
| `seek`, `volume`, `mute` | what the device did with them |
| `fetch-start` | the media request's status line and `Content-Range`, `Content-Type`, `contentFeatures.dlna.org` |
| `fetch-progress` | every 5 s while reading: bytes so far, byte offset, total, playback position |
| `fetch-end` | why the fetch stopped (`eof`, `superseded`, `Stop`, `standby`, `vanished`, an error) |
| `media-end`, `end-hold` | the clock reached the duration |
| `standby`, `vanish` | a failure switch firing |
| `blackhole`, `http-refused`, `http-unaccepted` | what happened to a connection after vanishing |

### Options

| Option | Effect |
| --- | --- |
| `--name`, `--model`, `--manufacturer` | what the description says the device is |
| `--uuid` | the UDN; default derived from `--name`, so it is stable across runs |
| `--bind`, `--ip`, `--port` | listening address, address put in `LOCATION`, HTTP port (49152) |
| `--run-secs N` | how long to stay up (120) |
| `--log FILE` | JSON lines as well as stdout |
| `--no-ssdp` | answer no searches; add the device by address |
| `--notify` | also send `ssdp:alive` at start and every `--notify-interval`, `ssdp:byebye` on exit |
| `--answer-all` | answer other machines too |
| `--sink LIST` | the `GetProtocolInfo` Sink list; the default takes the common video and audio types |
| `--seek-modes LIST` | `A_ARG_TYPE_SeekMode` in the AVTransport SCPD and the units `Seek` takes (`REL_TIME,ABS_TIME`) |
| `--duration N` | media length when the DIDL-Lite has no `duration` |
| `--buffer-secs N` | how far ahead of the clock the fetch may read (10) |
| `--volume N` | initial volume |
| `--no-fetch` | never fetch the media |

### Failure switches

Each is one behaviour, so a sender can be walked through one failure at a
time. The timed ones count from the first `PLAYING`.

| Option | What the device does |
| --- | --- |
| `--vanish-after N` | stops answering anything: SSDP goes quiet, the fetch stops, and HTTP goes as `--vanish-mode` says |
| `--vanish-mode refuse` | (default) the port closes, so a connect is refused at once |
| `--vanish-mode blackhole` | connections are accepted and never answered, a TV whose network dropped mid-exchange |
| `--vanish-mode unaccepted` | the port stays open but nothing is accepted any more, so connects sit in the backlog |
| `--byebye-on-vanish` | sends `ssdp:byebye` as it goes, which a TV pulled off the network would not |
| `--standby-after N` | network standby: SOAP still answered, the clock frozen, the fetch closed, and `Play`, `Seek`, `Stop` and new URIs accepted and ignored |
| `--standby-state STATE` | what standby reports: `PLAYING` (default), `STOPPED` or `NO_MEDIA_PRESENT` (RelTime 0) |
| `--hold-at-end` | at the end of the media goes on reporting `PLAYING` with RelTime held at the duration |
| `--refuse-uri [CODE]` | answers `SetAVTransportURI` with a SOAP fault, 714 Illegal MIME-type unless a code is given |
| `--no-seek` | answers every `Seek` with 710 Seek mode not supported |

Network standby is the case behind clsid2/mpc-hc#4133: a Sony Bravia switched
off with its remote answers AVTransport from its network chip with the
`PLAYING` it last had, while nothing on it plays.

### Errors it answers with

UPnP faults are HTTP 500 with a `UPnPError` detail: 401 for an unknown action
or an envelope that does not parse, 402 for bad arguments, 701 for a
transition the state does not allow (`Play` with no URI, `Pause` when not
playing, `Stop` with no media), 710 for a seek unit not offered, 711 for a
seek past the end, 718 for an `InstanceID` other than 0.

## Things it is good at catching

- giving up on a renderer that has gone, and how long that takes, for each
  way of going: refused, accepted and silent, or never accepted
- a renderer that says `PLAYING` and is not: whether the sender notices the
  frozen clock and the fetching that stopped, and does not mistake the end of
  the media held on the last frame for it
- treating a refusal and a lost device differently: one may take the file
  re-encoded, the other takes nothing
- what the sender puts in the DIDL-Lite and the HTTP response headers, which
  are logged as the device received them
- `Range` handling in the sender's media server, from the start and after a
  seek
