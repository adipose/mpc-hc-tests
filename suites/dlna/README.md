# dlna

MPC-HC's DLNA cast sender against `..\..\dlna-mock` (a mock UPnP-AV
MediaRenderer), one renderer failure at a time. The Chromecast half has its
own mock in `..\..\cast-mock`; this is the SSDP/SOAP sibling the chromecast
suite's README left out of scope.

Every case is judged from two records the player has no hand in: the mock's
JSON-lines log of each SSDP search, HTTP request, SOAP action, transport state
change and media fetch, and `casting.log`. The cast window's status line is
read as well, since that is what the user is told.

## What it needs

A built player, Python 3.8 or later (`py -3` or `python`), ffmpeg on `PATH`
for the clips, and `MediaInfo.dll`, without which casting will not start:
beside the player, or named by `-MediaInfo`, `MPC_TEST_MEDIAINFO` or
`DlnaMediaInfo` in `testbed.config.psd1`. No rig: the probe reports
`NeedsRig = $false`, and everything runs on the machine the suite is started
on.

The player's discovery skips loopback, so the mock binds to one of this
machine's own LAN addresses: `-Address`, or `DlnaMockAddress` in
`testbed.config.psd1`, or by default the address of the interface with the
default route. The mock answers only searches and requests from this machine,
so nothing else on the LAN sees it. Port 1900 is shared with Windows' SSDP
service (`SO_REUSEADDR`); the HTTP port is `-MockPort`, 49377.

## Cases

`device-vanishes`: `--vanish-after 10`, the renderer's port closes 10 s into
playback. The session must fail as a lost device ("the device is gone") within
25 s of the vanish, end with "The cast device is no longer reachable", and not
be retried: one `SetAVTransportURI` and no transcode in `casting.log`. Before
the fix for clsid2/mpc-hc#4133 every failure was retried once with the audio
re-encoded. With the device gone that retry never reaches the mock, so
`casting.log` is the record of it.

`device-vanishes-blackhole`: the same with `--vanish-mode blackhole`, the
port accepting connections and never answering, as a TV whose network
dropped. Each poll then costs the sender its 2 s receive timeout.

`standby`: `--standby-after 15`, network standby as on the #4133 Sony Bravia:
`PLAYING` with a frozen clock, the media fetch closed, transport commands
ignored. The session must fail as lost with "so the device is taken for gone"
28 to 45 s after the standby, and the line must name the 30 s no-fetch rule
("it has fetched nothing in that time"). The 120 s clip is 14 MB and the mock
reads 10 s ahead, so it has a fifth of it when it stops, and the 60 s rule for
a fully fetched file cannot be what fired.

`standby-reports-stopped`: the same standby with `--standby-state STOPPED`.
A renderer that says `STOPPED` after playing has finished as far as a sender
can tell, so the session must end as Ended, not fail.

`end-hold`: `--hold-at-end` on a 20 s clip. The renderer goes on saying
`PLAYING` with its clock at the duration. That is the end of the media, so the
session must end as Ended ("so the media is taken to have ended") and never be
taken for gone. The mock has fetched the whole clip by then, so the 60 s rule
decides, and the case takes about 85 s.

`refuse-uri`: `--refuse-uri`, `SetAVTransportURI` answered with 714 Illegal
MIME-type. A refusal is not a lost device: the sender must retry once with the
audio re-encoded (a transcode in `casting.log`, then a second
`SetAVTransportURI`), and give up with "Casting failed" when that is refused
too. Exactly two must reach the mock.

`normal-playback`: no switch, a 30 s clip. Pause, play, a seek to 20 s and
volume 30 are driven from the cast window and must arrive as `Pause`, a
second `Play`, `Seek REL_TIME 00:00:20` and `SetVolume 30`; the mock must have
fetched the media (again from the seek's offset) and the session must end as
Ended when the clock runs out.

## Running

    pwsh -File suites\dlna\Invoke-Suite.ps1 -PlayerBinary <exe> -MediaInfo <MediaInfo.dll>
    pwsh -Command "& .\suites\dlna\Invoke-Suite.ps1 -PlayerBinary <exe> -Case 'standby','end-hold'"

The whole suite takes about seven minutes. Each case leaves
`results\<case>\` with `mock.jsonl` (the device's view), `mock.out.txt` (the
same as text) and `casting.log`. The player is copied once into
`results\player\` with `LAVFilters64` (the refusal case transcodes) and
`MediaInfo.dll`, and gets a fresh portable `mpc-hc64.ini` per case with
`DebugLogMask=32`, so nothing is saved between cases and the machine's own
settings and cast devices are untouched. The clips are generated into
`media\<clip>\`, one per folder: when a file ends, the cast window's
auto-next steps to the next file in its folder, and a case that ends has to
end there.

## How the player is driven

`/new "<clip>" /castto <mock name>`: the player opens the clip, finds the mock
by discovery and starts the session. The cast window is driven with window
messages scoped to the player's process: `BN_CLICKED` from the play/pause
button, and for the seek and volume trackbars `TBM_SETPOS` and then the
`WM_HSCROLL` with `TB_THUMBPOSITION` a trackbar sends its parent when the
thumb is let go. Nothing depends on the pointer. The player is closed with
`WM_CLOSE` and waited for, so the end of `casting.log` is kept.

## Measured

Fixed build (46f4571b4e, patch889) and the unfixed public test build
`patch666-cast23`, 2026-12-05:

| Case | Fixed | Unfixed |
| --- | --- | --- |
| `device-vanishes` | pass: lost 11.9 s after the vanish, ends at 10.0 s | fail: "the session failed: no response", then re-encoded and handed over again |
| `device-vanishes-blackhole` | pass: lost 11.9 s after the vanish | fail: as above |
| `standby` | pass: taken for gone 31.2 s after the standby, no-fetch rule, 2.9 MB of 14 MB fetched | fail: never ends |
| `standby-reports-stopped` | pass | pass |
| `end-hold` | pass: taken as ended 60.2 s after the end | fail: never ends |
| `refuse-uri` | pass: two `SetAVTransportURI`, both 714, one transcode between | casting passes; the status check fails (below) |
| `normal-playback` | pass | fails (below) |

The unfixed build is 2.8.1, whose cast window has other control ids: id
22125 is its play button, so its status reads "Play" and the window cannot be
driven. Those two failures are the suite's assumption about the window, not
casting; the case checks run from the logs are what tell the builds apart.
