#!/usr/bin/env python3
"""A mock UPnP-AV / DLNA MediaRenderer, for testing DLNA senders without a TV.

It answers SSDP M-SEARCH on 239.255.255.250:1900 (and can announce itself with
NOTIFY), serves a device description and the AVTransport, RenderingControl and
ConnectionManager service descriptions over HTTP, and implements the SOAP
actions a sender drives a renderer with. The transport has a playback clock
that advances in real time while PLAYING, and the CurrentURI is actually
fetched over HTTP, a Range request paced to that clock, so the sender's media
server sees a renderer streaming rather than one request and silence.

Every request and every state change is logged with a timestamp, to stdout and
optionally as JSON lines to a file, so a test asserts on what the device saw
rather than on what the sender believes it did.

Every awkward renderer behaviour is its own switch, so one failure mode can be
walked at a time: a device that drops off the network, one that goes into
network standby and keeps saying PLAYING, one that holds the last frame at the
end, one that refuses the URI.

Standard library only; Python 3.8 or later.
"""
import argparse
import datetime
import email.utils
import json
import random
import re
import socket
import struct
import sys
import threading
import time
import urllib.parse
import uuid as uuidlib
import xml.etree.ElementTree as ET
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from xml.sax.saxutils import escape as xml_escape

SSDP_ADDR = '239.255.255.250'
SSDP_PORT = 1900

DEVICE_TYPE = 'urn:schemas-upnp-org:device:MediaRenderer:1'
AVT = 'urn:schemas-upnp-org:service:AVTransport:1'
RCS = 'urn:schemas-upnp-org:service:RenderingControl:1'
CMS = 'urn:schemas-upnp-org:service:ConnectionManager:1'
SERVICES = {
    # short name: (service type, service id)
    'AVTransport': (AVT, 'urn:upnp-org:serviceId:AVTransport'),
    'RenderingControl': (RCS, 'urn:upnp-org:serviceId:RenderingControl'),
    'ConnectionManager': (CMS, 'urn:upnp-org:serviceId:ConnectionManager'),
}

DEFAULT_SINK = ','.join('http-get:*:%s:*' % m for m in (
    'video/mp4', 'video/x-matroska', 'video/webm', 'video/mpeg', 'video/mp2t', 'video/x-msvideo',
    'video/quicktime', 'audio/mpeg', 'audio/mp4', 'audio/flac', 'audio/x-flac', 'audio/wav',
    'audio/aac', 'audio/ogg', 'audio/L16;rate=44100;channels=2', 'image/jpeg', 'image/png'))

# UPnP error codes the mock answers with
UPNP_ERRORS = {
    401: 'Invalid Action',
    402: 'Invalid Args',
    501: 'Action Failed',
    701: 'Transition not available',
    702: 'No contents',
    710: 'Seek mode not supported',
    711: 'Illegal seek target',
    714: 'Illegal MIME-type',
    716: 'Resource not found',
    718: 'Invalid InstanceID',
}

SOAP_ENVELOPE = ('<?xml version="1.0" encoding="utf-8"?>\r\n'
                 '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"'
                 ' s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
                 '<s:Body>%s</s:Body></s:Envelope>')


def local_name(tag):
    return tag.rsplit('}', 1)[-1] if '}' in tag else tag.rsplit(':', 1)[-1]


def parse_hms(text):
    """H+:MM:SS[.F+] to seconds; None for NOT_IMPLEMENTED, empty or junk."""
    m = re.match(r'^\s*(\d+):(\d{1,2}):(\d{1,2})(?:\.(\d+))?\s*$', text or '')
    if not m:
        return None
    secs = int(m.group(1)) * 3600 + int(m.group(2)) * 60 + int(m.group(3))
    if m.group(4):
        secs += float('0.' + m.group(4))
    return float(secs)


def format_hms(seconds):
    seconds = max(0, int(seconds or 0))
    return '%d:%02d:%02d' % (seconds // 3600, (seconds // 60) % 60, seconds % 60)


# ------------------------------------------------------------------ logging --


class EventLog:
    """One line per event: human text on stdout, JSON lines in --log."""

    def __init__(self, path):
        self.t0 = time.monotonic()
        self.lock = threading.Lock()
        self.file = open(path, 'a', encoding='utf-8') if path else None

    def __call__(self, event, **fields):
        rel = time.monotonic() - self.t0
        record = {'t': datetime.datetime.now().isoformat(timespec='milliseconds'),
                  'rel': round(rel, 3), 'ev': event}
        record.update(fields)
        detail = ' '.join('%s=%s' % (k, json.dumps(v) if isinstance(v, str) and (' ' in v or not v) else v)
                          for k, v in fields.items())
        with self.lock:
            sys.stdout.write('%8.3f  %-18s %s\n' % (rel, event, detail))
            sys.stdout.flush()
            if self.file:
                self.file.write(json.dumps(record) + '\n')
                self.file.flush()

    def close(self):
        if self.file:
            self.file.close()


# ---------------------------------------------------------- descriptions --


def device_description(opts):
    services = ''.join(
        '<service><serviceType>%s</serviceType><serviceId>%s</serviceId>'
        '<SCPDURL>/%s/scpd.xml</SCPDURL><controlURL>/%s/control</controlURL>'
        '<eventSubURL>/%s/event</eventSubURL></service>' % (stype, sid, short, short, short)
        for short, (stype, sid) in SERVICES.items())
    return ('<?xml version="1.0" encoding="utf-8"?>\r\n'
            '<root xmlns="urn:schemas-upnp-org:device-1-0" xmlns:dlna="urn:schemas-dlna-org:device-1-0">'
            '<specVersion><major>1</major><minor>0</minor></specVersion>'
            '<device>'
            '<deviceType>%s</deviceType>'
            '<friendlyName>%s</friendlyName>'
            '<manufacturer>%s</manufacturer>'
            '<manufacturerURL>https://github.com/adipose/mpc-hc-tests</manufacturerURL>'
            '<modelDescription>Mock UPnP-AV MediaRenderer</modelDescription>'
            '<modelName>%s</modelName><modelNumber>1</modelNumber>'
            '<UDN>%s</UDN>'
            '<dlna:X_DLNADOC>DMR-1.50</dlna:X_DLNADOC>'
            '<serviceList>%s</serviceList>'
            '</device></root>') % (DEVICE_TYPE, xml_escape(opts.name), xml_escape(opts.manufacturer),
                                   xml_escape(opts.model), opts.uuid, services)


def scpd(actions, variables):
    """actions: [(name, [(arg, 'in'|'out', variable), ...])];
    variables: [(name, type, [allowed values] or None, sendEvents)]"""
    action_xml = ''.join(
        '<action><name>%s</name><argumentList>%s</argumentList></action>' % (
            name, ''.join('<argument><name>%s</name><direction>%s</direction>'
                          '<relatedStateVariable>%s</relatedStateVariable></argument>' % a for a in args))
        for name, args in actions)
    var_xml = ''.join(
        '<stateVariable sendEvents="%s"><name>%s</name><dataType>%s</dataType>%s</stateVariable>' % (
            'yes' if events else 'no', name, dtype,
            '<allowedValueList>%s</allowedValueList>' % ''.join(
                '<allowedValue>%s</allowedValue>' % v for v in allowed) if allowed else '')
        for name, dtype, allowed, events in variables)
    return ('<?xml version="1.0" encoding="utf-8"?>\r\n'
            '<scpd xmlns="urn:schemas-upnp-org:service-1-0">'
            '<specVersion><major>1</major><minor>0</minor></specVersion>'
            '<actionList>%s</actionList><serviceStateTable>%s</serviceStateTable></scpd>') % (action_xml, var_xml)


def avtransport_scpd(seek_modes):
    iid = ('InstanceID', 'in', 'A_ARG_TYPE_InstanceID')
    return scpd([
        ('SetAVTransportURI', [iid, ('CurrentURI', 'in', 'AVTransportURI'),
                               ('CurrentURIMetaData', 'in', 'AVTransportURIMetaData')]),
        ('GetMediaInfo', [iid, ('NrTracks', 'out', 'NumberOfTracks'),
                          ('MediaDuration', 'out', 'CurrentMediaDuration'),
                          ('CurrentURI', 'out', 'AVTransportURI'),
                          ('CurrentURIMetaData', 'out', 'AVTransportURIMetaData'),
                          ('NextURI', 'out', 'NextAVTransportURI'),
                          ('NextURIMetaData', 'out', 'NextAVTransportURIMetaData'),
                          ('PlayMedium', 'out', 'PlaybackStorageMedium'),
                          ('RecordMedium', 'out', 'RecordStorageMedium'),
                          ('WriteStatus', 'out', 'RecordMediumWriteStatus')]),
        ('GetTransportInfo', [iid, ('CurrentTransportState', 'out', 'TransportState'),
                              ('CurrentTransportStatus', 'out', 'TransportStatus'),
                              ('CurrentSpeed', 'out', 'TransportPlaySpeed')]),
        ('GetPositionInfo', [iid, ('Track', 'out', 'CurrentTrack'),
                             ('TrackDuration', 'out', 'CurrentTrackDuration'),
                             ('TrackMetaData', 'out', 'CurrentTrackMetaData'),
                             ('TrackURI', 'out', 'CurrentTrackURI'),
                             ('RelTime', 'out', 'RelativeTimePosition'),
                             ('AbsTime', 'out', 'AbsoluteTimePosition'),
                             ('RelCount', 'out', 'RelativeCounterPosition'),
                             ('AbsCount', 'out', 'AbsoluteCounterPosition')]),
        ('GetTransportSettings', [iid, ('PlayMode', 'out', 'CurrentPlayMode'),
                                  ('RecQualityMode', 'out', 'CurrentRecordQualityMode')]),
        ('GetCurrentTransportActions', [iid, ('Actions', 'out', 'CurrentTransportActions')]),
        ('Stop', [iid]),
        ('Play', [iid, ('Speed', 'in', 'TransportPlaySpeed')]),
        ('Pause', [iid]),
        ('Seek', [iid, ('Unit', 'in', 'A_ARG_TYPE_SeekMode'), ('Target', 'in', 'A_ARG_TYPE_SeekTarget')]),
    ], [
        ('TransportState', 'string', ['STOPPED', 'PLAYING', 'TRANSITIONING', 'PAUSED_PLAYBACK',
                                      'NO_MEDIA_PRESENT'], False),
        ('TransportStatus', 'string', ['OK', 'ERROR_OCCURRED'], False),
        ('TransportPlaySpeed', 'string', ['1'], False),
        ('PlaybackStorageMedium', 'string', ['NETWORK', 'NONE'], False),
        ('RecordStorageMedium', 'string', ['NOT_IMPLEMENTED'], False),
        ('RecordMediumWriteStatus', 'string', ['NOT_IMPLEMENTED'], False),
        ('CurrentPlayMode', 'string', ['NORMAL'], False),
        ('CurrentRecordQualityMode', 'string', ['NOT_IMPLEMENTED'], False),
        ('NumberOfTracks', 'ui4', None, False),
        ('CurrentTrack', 'ui4', None, False),
        ('CurrentTrackDuration', 'string', None, False),
        ('CurrentMediaDuration', 'string', None, False),
        ('CurrentTrackMetaData', 'string', None, False),
        ('CurrentTrackURI', 'string', None, False),
        ('AVTransportURI', 'string', None, False),
        ('AVTransportURIMetaData', 'string', None, False),
        ('NextAVTransportURI', 'string', None, False),
        ('NextAVTransportURIMetaData', 'string', None, False),
        ('RelativeTimePosition', 'string', None, False),
        ('AbsoluteTimePosition', 'string', None, False),
        ('RelativeCounterPosition', 'i4', None, False),
        ('AbsoluteCounterPosition', 'i4', None, False),
        ('CurrentTransportActions', 'string', None, False),
        ('LastChange', 'string', None, True),
        ('A_ARG_TYPE_SeekMode', 'string', seek_modes or ['TRACK_NR'], False),
        ('A_ARG_TYPE_SeekTarget', 'string', None, False),
        ('A_ARG_TYPE_InstanceID', 'ui4', None, False),
    ])


def renderingcontrol_scpd():
    iid = ('InstanceID', 'in', 'A_ARG_TYPE_InstanceID')
    ch = ('Channel', 'in', 'A_ARG_TYPE_Channel')
    return scpd([
        ('GetVolume', [iid, ch, ('CurrentVolume', 'out', 'Volume')]),
        ('SetVolume', [iid, ch, ('DesiredVolume', 'in', 'Volume')]),
        ('GetMute', [iid, ch, ('CurrentMute', 'out', 'Mute')]),
        ('SetMute', [iid, ch, ('DesiredMute', 'in', 'Mute')]),
    ], [
        ('Volume', 'ui2', None, False),
        ('Mute', 'boolean', None, False),
        ('LastChange', 'string', None, True),
        ('A_ARG_TYPE_Channel', 'string', ['Master'], False),
        ('A_ARG_TYPE_InstanceID', 'ui4', None, False),
    ])


def connectionmanager_scpd():
    return scpd([
        ('GetProtocolInfo', [('Source', 'out', 'SourceProtocolInfo'), ('Sink', 'out', 'SinkProtocolInfo')]),
        ('GetCurrentConnectionIDs', [('ConnectionIDs', 'out', 'CurrentConnectionIDs')]),
        ('GetCurrentConnectionInfo', [('ConnectionID', 'in', 'A_ARG_TYPE_ConnectionID'),
                                      ('RcsID', 'out', 'A_ARG_TYPE_RcsID'),
                                      ('AVTransportID', 'out', 'A_ARG_TYPE_AVTransportID'),
                                      ('ProtocolInfo', 'out', 'A_ARG_TYPE_ProtocolInfo'),
                                      ('PeerConnectionManager', 'out', 'A_ARG_TYPE_ConnectionManager'),
                                      ('PeerConnectionID', 'out', 'A_ARG_TYPE_ConnectionID'),
                                      ('Direction', 'out', 'A_ARG_TYPE_Direction'),
                                      ('Status', 'out', 'A_ARG_TYPE_ConnectionStatus')]),
    ], [
        ('SourceProtocolInfo', 'string', None, True),
        ('SinkProtocolInfo', 'string', None, True),
        ('CurrentConnectionIDs', 'string', None, True),
        ('A_ARG_TYPE_ConnectionStatus', 'string', ['OK', 'ContentFormatMismatch', 'InsufficientBandwidth',
                                                   'UnreliableChannel', 'Unknown'], False),
        ('A_ARG_TYPE_ConnectionManager', 'string', None, False),
        ('A_ARG_TYPE_Direction', 'string', ['Input', 'Output'], False),
        ('A_ARG_TYPE_ProtocolInfo', 'string', None, False),
        ('A_ARG_TYPE_ConnectionID', 'i4', None, False),
        ('A_ARG_TYPE_AVTransportID', 'i4', None, False),
        ('A_ARG_TYPE_RcsID', 'i4', None, False),
    ])


def parse_didl(text):
    """The fields of the first item of a DIDL-Lite document that a renderer uses."""
    out = {}
    if not text:
        return out
    try:
        root = ET.fromstring(text)
    except ET.ParseError as exc:
        out['error'] = 'DIDL-Lite does not parse: %s' % exc
        return out
    for el in root.iter():
        name = local_name(el.tag)
        if name == 'title' and 'title' not in out:
            out['title'] = el.text or ''
        elif name == 'class' and 'upnpClass' not in out:
            out['upnpClass'] = el.text or ''
        elif name == 'res' and 'protocolInfo' not in out:
            out['protocolInfo'] = el.get('protocolInfo', '')
            if el.get('duration') is not None:
                out['duration'] = el.get('duration')
            if el.get('size') is not None:
                out['size'] = el.get('size')
            out['resURI'] = (el.text or '').strip()
    return out


class SoapFault(Exception):
    def __init__(self, code, description=None):
        Exception.__init__(self, code)
        self.code = code
        self.description = description or UPNP_ERRORS.get(code, 'Error')


# --------------------------------------------------------------- renderer --


class Renderer:
    """The transport, the clock and the failure switches."""

    def __init__(self, opts, log):
        self.opts = opts
        self.log = log
        self.lock = threading.RLock()
        self.exit = threading.Event()
        self.state = 'NO_MEDIA_PRESENT'
        self.uri = ''
        self.metadata = ''
        self.didl = {}
        self.duration = opts.duration or 0.0
        self.base_pos = 0.0          # position at base_time
        self.base_time = None        # monotonic time the clock last started, None while not running
        self.frozen_at = None        # position the clock is held at (standby, end hold)
        self.first_play = None       # monotonic time of the first PLAYING
        self.standby = False
        self.vanished = False
        self.ended_held = False
        self.volume = opts.volume
        self.mute = False
        self.fetch_gen = 0
        self.fetcher = None
        self.counts = {}
        self.http = None
        self.ssdp = None

    # ------------------------------------------------------------- clock --

    def position(self, now=None):
        with self.lock:
            if self.frozen_at is not None:
                return self.frozen_at
            if self.state == 'PLAYING' and self.base_time is not None:
                pos = self.base_pos + ((now or time.monotonic()) - self.base_time)
                return min(pos, self.duration) if self.duration > 0 else pos
            return self.base_pos

    def set_state(self, state, why=''):
        with self.lock:
            if state == self.state:
                return
            old = self.state
            now = time.monotonic()
            if old == 'PLAYING' and self.base_time is not None:
                self.base_pos = self.position(now)
                self.base_time = None
            self.state = state
            if state == 'PLAYING':
                self.base_time = now
                if self.first_play is None:
                    self.first_play = now
            self.log('state', old=old, new=state, pos=round(self.position(now), 2), why=why)

    def tick(self):
        """Runs every 200 ms: the end of the media and the timed switches."""
        o = self.opts
        with self.lock:
            now = time.monotonic()
            since = now - self.first_play if self.first_play is not None else None
            if since is not None and not self.vanished and o.vanish_after and since >= o.vanish_after:
                self.vanish()
            if since is not None and not self.standby and not self.vanished and o.standby_after \
                    and since >= o.standby_after:
                self.enter_standby()
            if self.vanished or self.standby or self.ended_held:
                return
            if self.state == 'PLAYING' and self.duration > 0 and self.position(now) >= self.duration:
                if o.hold_at_end:
                    self.ended_held = True
                    self.frozen_at = self.duration
                    self.log('end-hold', pos=round(self.duration, 2),
                             note='keeps reporting PLAYING with RelTime held at the duration')
                else:
                    self.log('media-end', pos=round(self.duration, 2))
                    self.set_state('STOPPED', why='end of media')
                    self.base_pos = 0.0

    # ---------------------------------------------------- failure switches --

    def enter_standby(self):
        with self.lock:
            self.standby = True
            pos = self.position()
            self.stop_fetch('standby')
            if self.opts.standby_state:
                self.set_state(self.opts.standby_state, why='standby')
                self.frozen_at = 0.0 if self.opts.standby_state == 'NO_MEDIA_PRESENT' else pos
            else:
                self.frozen_at = pos
            self.log('standby', pos=round(pos, 2), reports=self.opts.standby_state or 'PLAYING',
                     note='answers SOAP, clock frozen, fetches nothing, ignores transport commands')

    def vanish(self):
        with self.lock:
            self.vanished = True
            self.stop_fetch('vanished')
            self.log('vanish', mode=self.opts.vanish_mode, pos=round(self.position(), 2))
        if self.ssdp:
            self.ssdp.vanish()
        if self.http:
            self.http.vanish(self.opts.vanish_mode)

    # ------------------------------------------------------------ fetching --

    def start_fetch(self, offset_secs):
        with self.lock:
            self.fetch_gen += 1
            if self.opts.no_fetch or not self.uri:
                return
            self.fetcher = Fetcher(self, self.uri, offset_secs, self.fetch_gen)
            self.fetcher.start()

    def stop_fetch(self, why):
        with self.lock:
            self.fetch_gen += 1
            if self.fetcher and self.fetcher.is_alive():
                self.fetcher.stop_reason = why

    # ----------------------------------------------------------- actions --

    def count(self, action):
        self.counts[action] = self.counts.get(action, 0) + 1

    def handle(self, service, action, args):
        """Returns [(name, value)] out arguments, or raises SoapFault."""
        o = self.opts
        with self.lock:
            self.count(action)
            if service in (AVT, RCS) and 'InstanceID' in args and args['InstanceID'].strip() not in ('0', ''):
                raise SoapFault(718)

            if service == AVT:
                if action == 'SetAVTransportURI':
                    uri = (args.get('CurrentURI') or '').strip()
                    if o.refuse_uri:
                        raise SoapFault(o.refuse_uri)
                    if not uri:
                        raise SoapFault(402, 'Invalid Args: no CurrentURI')
                    if self.standby:
                        return []  # taken and ignored, like a receiver whose network chip answers alone
                    self.stop_fetch('new URI')
                    self.uri = uri
                    self.metadata = args.get('CurrentURIMetaData') or ''
                    self.didl = parse_didl(self.metadata)
                    d = parse_hms(self.didl.get('duration', ''))
                    self.duration = d if d else (o.duration or 0.0)
                    self.base_pos = 0.0
                    self.base_time = None
                    self.frozen_at = None
                    self.ended_held = False
                    self.log('uri', uri=uri, duration=self.duration, didl=self.didl)
                    if self.state in ('NO_MEDIA_PRESENT', 'PLAYING', 'PAUSED_PLAYBACK', 'TRANSITIONING'):
                        self.set_state('STOPPED', why='SetAVTransportURI')
                    return []
                if action == 'Play':
                    if self.standby:
                        return []
                    if not self.uri:
                        raise SoapFault(701)
                    if self.state == 'PLAYING':
                        return []
                    resume = self.state == 'PAUSED_PLAYBACK'
                    self.set_state('PLAYING', why='Play')
                    if not resume or self.fetcher is None or not self.fetcher.is_alive():
                        self.start_fetch(self.base_pos)
                    return []
                if action == 'Pause':
                    if self.standby:
                        return []
                    if self.state != 'PLAYING':
                        raise SoapFault(701)
                    self.set_state('PAUSED_PLAYBACK', why='Pause')
                    return []
                if action == 'Stop':
                    if self.standby:
                        return []
                    if self.state == 'NO_MEDIA_PRESENT':
                        raise SoapFault(701)
                    self.stop_fetch('Stop')
                    self.set_state('STOPPED', why='Stop')
                    self.base_pos = 0.0
                    self.frozen_at = None
                    self.ended_held = False
                    return []
                if action == 'Seek':
                    unit = (args.get('Unit') or '').strip()
                    target = (args.get('Target') or '').strip()
                    if o.no_seek or unit not in o.seek_modes:
                        raise SoapFault(710)
                    secs = parse_hms(target)
                    if secs is None:
                        raise SoapFault(402, 'Invalid Args: target %s' % target)
                    if self.standby:
                        return []
                    if not self.uri or self.state == 'NO_MEDIA_PRESENT':
                        raise SoapFault(701)
                    if self.duration > 0 and secs > self.duration:
                        raise SoapFault(711)
                    playing = self.state == 'PLAYING'
                    self.base_pos = secs
                    self.base_time = time.monotonic() if playing else None
                    self.frozen_at = None
                    self.ended_held = False
                    self.log('seek', unit=unit, target=secs)
                    if playing:
                        self.start_fetch(secs)
                    else:
                        self.stop_fetch('seek while not playing')
                    return []
                if action == 'GetTransportInfo':
                    return [('CurrentTransportState', self.state), ('CurrentTransportStatus', 'OK'),
                            ('CurrentSpeed', '1')]
                if action == 'GetPositionInfo':
                    pos = self.position()
                    rel = format_hms(pos) if self.uri else '0:00:00'
                    return [('Track', '1' if self.uri else '0'),
                            ('TrackDuration', format_hms(self.duration) if self.uri else '0:00:00'),
                            ('TrackMetaData', self.metadata or 'NOT_IMPLEMENTED'),
                            ('TrackURI', self.uri), ('RelTime', rel), ('AbsTime', rel),
                            ('RelCount', '2147483647'), ('AbsCount', '2147483647')]
                if action == 'GetMediaInfo':
                    return [('NrTracks', '1' if self.uri else '0'),
                            ('MediaDuration', format_hms(self.duration) if self.uri else '0:00:00'),
                            ('CurrentURI', self.uri), ('CurrentURIMetaData', self.metadata),
                            ('NextURI', ''), ('NextURIMetaData', ''),
                            ('PlayMedium', 'NETWORK' if self.uri else 'NONE'),
                            ('RecordMedium', 'NOT_IMPLEMENTED'), ('WriteStatus', 'NOT_IMPLEMENTED')]
                if action == 'GetTransportSettings':
                    return [('PlayMode', 'NORMAL'), ('RecQualityMode', 'NOT_IMPLEMENTED')]
                if action == 'GetCurrentTransportActions':
                    acts = {'PLAYING': 'Pause,Stop,Seek', 'PAUSED_PLAYBACK': 'Play,Stop,Seek',
                            'STOPPED': 'Play,Seek'}.get(self.state, '')
                    return [('Actions', acts)]
                raise SoapFault(401)

            if service == RCS:
                if action == 'GetVolume':
                    return [('CurrentVolume', str(self.volume))]
                if action == 'SetVolume':
                    try:
                        v = int((args.get('DesiredVolume') or '').strip())
                    except ValueError:
                        raise SoapFault(402)
                    if v < 0 or v > 100:
                        raise SoapFault(402)
                    self.log('volume', old=self.volume, new=v)
                    self.volume = v
                    return []
                if action == 'GetMute':
                    return [('CurrentMute', '1' if self.mute else '0')]
                if action == 'SetMute':
                    m = (args.get('DesiredMute') or '').strip().lower()
                    if m not in ('0', '1', 'true', 'false', 'yes', 'no'):
                        raise SoapFault(402)
                    new = m in ('1', 'true', 'yes')
                    self.log('mute', old=self.mute, new=new)
                    self.mute = new
                    return []
                raise SoapFault(401)

            if service == CMS:
                if action == 'GetProtocolInfo':
                    return [('Source', ''), ('Sink', o.sink)]
                if action == 'GetCurrentConnectionIDs':
                    return [('ConnectionIDs', '0')]
                if action == 'GetCurrentConnectionInfo':
                    return [('RcsID', '0'), ('AVTransportID', '0'),
                            ('ProtocolInfo', self.didl.get('protocolInfo', '')),
                            ('PeerConnectionManager', ''), ('PeerConnectionID', '-1'),
                            ('Direction', 'Input'), ('Status', 'OK')]
                raise SoapFault(401)

            raise SoapFault(401)


# ----------------------------------------------------------------- fetcher --


class Fetcher(threading.Thread):
    """Streams the CurrentURI the way a renderer does: one Range request from
    the playback position, read no further ahead of the clock than a buffer."""

    def __init__(self, renderer, url, offset_secs, gen):
        threading.Thread.__init__(self, daemon=True)
        self.r = renderer
        self.url = url
        self.offset_secs = offset_secs
        self.gen = gen
        self.stop_reason = None

    def rate(self, total):
        r = self.r
        if total and r.duration > 0:
            return total / r.duration
        return r.opts.fetch_rate

    def run(self):
        r, o, log = self.r, self.r.opts, self.r.log
        u = urllib.parse.urlsplit(self.url)
        if u.scheme != 'http' or not u.hostname:
            log('fetch-error', error='not an http URL', url=self.url)
            return
        path = u.path + ('?' + u.query if u.query else '')
        total = None
        with r.lock:
            size = r.didl.get('size')
        if size and size.isdigit():
            total = int(size)
        offset = int(self.offset_secs * self.rate(total)) if total and self.offset_secs > 0 else 0
        got = 0
        reason = 'eof'
        sock = None
        try:
            sock = socket.create_connection((u.hostname, u.port or 80), timeout=10,
                                            source_address=(o.bind, 0) if o.bind not in ('', '0.0.0.0') else None)
            request = ('GET %s HTTP/1.1\r\nHost: %s\r\nRange: bytes=%d-\r\n'
                       'User-Agent: %s\r\ngetcontentFeatures.dlna.org: 1\r\n'
                       'transferMode.dlna.org: Streaming\r\nConnection: close\r\n\r\n') % (
                path, u.netloc, offset, o.user_agent)
            sock.sendall(request.encode('latin-1'))
            head = b''
            while b'\r\n\r\n' not in head:
                chunk = sock.recv(4096)
                if not chunk:
                    break
                head += chunk
                if len(head) > 65536:
                    break
            header, _, body = head.partition(b'\r\n\r\n')
            lines = header.decode('latin-1').split('\r\n')
            status = lines[0] if lines else ''
            headers = {}
            for line in lines[1:]:
                k, _, v = line.partition(':')
                headers[k.strip().lower()] = v.strip()
            m = re.search(r'/(\d+)\s*$', headers.get('content-range', ''))
            if m:
                total = int(m.group(1))
            elif headers.get('content-length', '').isdigit() and offset == 0:
                total = int(headers['content-length'])
            log('fetch-start', status=status, range='bytes=%d-' % offset,
                contentRange=headers.get('content-range', ''), contentLength=headers.get('content-length', ''),
                contentType=headers.get('content-type', ''),
                contentFeatures=headers.get('contentfeatures.dlna.org', ''), total=total)
            code = status.split(' ')[1] if len(status.split(' ')) > 1 else ''
            if code not in ('200', '206'):
                reason = 'HTTP ' + code
                return
            got = len(body)
            rate = self.rate(total)
            buffer_bytes = max(o.buffer_secs * rate, 256 * 1024)
            last_progress = time.monotonic()
            sock.settimeout(1.0)
            while True:
                if r.fetch_gen != self.gen or r.exit.is_set():
                    reason = self.stop_reason or 'superseded'
                    break
                allowed = r.position() * rate + buffer_bytes
                if offset + got >= allowed:
                    time.sleep(0.1)
                else:
                    want = int(min(64 * 1024, allowed - (offset + got)))
                    try:
                        data = sock.recv(max(want, 1))
                    except socket.timeout:
                        data = None
                    if data == b'':
                        reason = 'eof'
                        break
                    if data:
                        got += len(data)
                now = time.monotonic()
                if now - last_progress >= o.progress_secs:
                    last_progress = now
                    log('fetch-progress', bytes=got, at=offset + got, total=total, pos=round(r.position(), 2))
        except Exception as exc:  # the server went away, refused us, timed out
            reason = 'error: %s' % exc
        finally:
            if sock:
                try:
                    sock.close()
                except OSError:
                    pass
            log('fetch-end', reason=reason, bytes=got, at=offset + got, total=total)


# --------------------------------------------------------------------- http --


class Handler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    server_version = 'MockDLNA/1.0'
    sys_version = ''

    def log_message(self, fmt, *args):
        pass  # everything worth knowing goes through the event log

    @property
    def r(self):
        return self.server.renderer

    def handle(self):
        r = self.r
        if r.vanished and r.opts.vanish_mode == 'blackhole':
            # accepted, and never a byte back: what a TV whose network dropped mid-exchange looks like
            r.log('blackhole', peer=self.client_address[0])
            r.exit.wait()
            return
        BaseHTTPRequestHandler.handle(self)

    def allowed(self):
        o = self.r.opts
        peer = self.client_address[0]
        if o.answer_all or peer in (o.bind, '127.0.0.1'):
            return True
        self.r.log('http-refused', peer=peer, path=self.path, note='not this machine; --answer-all to allow')
        self.reply(403, b'', 'text/plain')
        return False

    def reply(self, code, body, ctype='text/xml; charset="utf-8"', extra=None):
        self.send_response(code)
        self.send_header('Content-Type', ctype)
        self.send_header('Content-Length', str(len(body)))
        self.send_header('Connection', 'close')
        self.send_header('Date', email.utils.formatdate(usegmt=True))
        self.send_header('EXT', '')
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != 'HEAD':
            self.wfile.write(body)
        self.close_connection = True

    def do_GET(self):
        if not self.allowed():
            return
        r = self.r
        pages = {
            '/description.xml': lambda: device_description(r.opts),
            '/AVTransport/scpd.xml': lambda: avtransport_scpd(r.opts.seek_modes),
            '/RenderingControl/scpd.xml': renderingcontrol_scpd,
            '/ConnectionManager/scpd.xml': connectionmanager_scpd,
        }
        path = self.path.split('?')[0]
        page = pages.get(path)
        r.log('http-get', peer=self.client_address[0], path=path, status=200 if page else 404)
        if not page:
            self.reply(404, b'', 'text/plain')
            return
        self.reply(200, page().encode('utf-8'))

    do_HEAD = do_GET

    def do_SUBSCRIBE(self):
        if not self.allowed():
            return
        self.r.log('http-subscribe', peer=self.client_address[0], path=self.path, status=501)
        self.reply(501, b'', 'text/plain')

    do_UNSUBSCRIBE = do_SUBSCRIBE

    def do_POST(self):
        if not self.allowed():
            return
        r = self.r
        length = int(self.headers.get('Content-Length') or 0)
        body = self.rfile.read(length) if length > 0 else b''
        short = self.path.split('?')[0].strip('/').split('/')[0]
        service = SERVICES.get(short, (None,))[0]
        soapaction = (self.headers.get('SOAPACTION') or '').strip().strip('"')
        action, args = '', {}
        try:
            root = ET.fromstring(body)
            body_el = next(el for el in root.iter() if local_name(el.tag) == 'Body')
            act = list(body_el)[0]
            action = local_name(act.tag)
            args = {local_name(c.tag): (c.text or '') for c in act}
        except Exception as exc:
            r.log('soap-bad', peer=self.client_address[0], path=self.path, error=str(exc))
            self.fault(401, 'Invalid Action: the envelope does not parse')
            return
        logged = {k: (v if k != 'CurrentURIMetaData' else '(%d chars)' % len(v)) for k, v in args.items()}
        if not service or self.path.rstrip('/').split('/')[-1] != 'control':
            r.log('soap', service=short, action=action, args=logged, status=404)
            self.reply(404, b'', 'text/plain')
            return
        if soapaction and soapaction != '%s#%s' % (service, action):
            r.log('soap-mismatch', soapaction=soapaction, body='%s#%s' % (service, action))
        try:
            outs = r.handle(service, action, args)
        except SoapFault as fault:
            r.log('soap', service=short, action=action, args=logged, status=500,
                  fault=fault.code, description=fault.description)
            self.fault(fault.code, fault.description)
            return
        r.log('soap', service=short, action=action, args=logged, status=200,
              out={k: v for k, v in outs if k not in ('TrackMetaData', 'CurrentURIMetaData', 'Sink')})
        xml = ''.join('<%s>%s</%s>' % (k, xml_escape(str(v)), k) for k, v in outs)
        body = SOAP_ENVELOPE % ('<u:%sResponse xmlns:u="%s">%s</u:%sResponse>' % (action, service, xml, action))
        self.reply(200, body.encode('utf-8'))

    def fault(self, code, description):
        detail = ('<s:Fault><faultcode>s:Client</faultcode><faultstring>UPnPError</faultstring>'
                  '<detail><UPnPError xmlns="urn:schemas-upnp-org:control-1-0">'
                  '<errorCode>%d</errorCode><errorDescription>%s</errorDescription>'
                  '</UPnPError></detail></s:Fault>') % (code, xml_escape(description))
        self.reply(500, (SOAP_ENVELOPE % detail).encode('utf-8'))


class HttpServer(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 32
    allow_reuse_address = False

    def __init__(self, renderer):
        self.renderer = renderer
        ThreadingHTTPServer.__init__(self, (renderer.opts.bind, renderer.opts.port), Handler)
        self.thread = threading.Thread(target=self.serve_forever, kwargs={'poll_interval': 0.2}, daemon=True)

    def start(self):
        self.thread.start()

    def vanish(self, mode):
        if mode == 'blackhole':
            return  # the listener stays; Handler.handle() swallows every connection
        # refuse: the port closes, so a connect is refused at once.
        # unaccepted: the port stays open and nothing is accepted any more, so the
        # connect completes in the kernel's backlog and then nothing is ever read.
        threading.Thread(target=self._stop, args=(mode,), daemon=True).start()

    def _stop(self, mode):
        self.shutdown()
        if mode == 'refuse':
            self.server_close()
        self.renderer.log('http-' + mode, port=self.server_address[1])


# --------------------------------------------------------------------- ssdp --


class Ssdp:
    def __init__(self, renderer):
        self.r = renderer
        o = renderer.opts
        self.location = 'http://%s:%d/description.xml' % (o.ip, o.port)
        self.targets = ['upnp:rootdevice', o.uuid, DEVICE_TYPE] + [s[0] for s in SERVICES.values()]
        self.silent = False
        self.boot_id = int(time.time())

        self.listen = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
        self.listen.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.listen.bind(('', SSDP_PORT))
        iface = socket.inet_aton(o.bind if o.bind not in ('', '0.0.0.0') else o.ip)
        self.listen.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP,
                               socket.inet_aton(SSDP_ADDR) + iface)
        self.listen.settimeout(0.5)

        # answers and announcements leave from the device's own address, which is
        # what a sender takes the device's address to be
        self.send = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
        self.send.bind((o.bind if o.bind not in ('', '0.0.0.0') else '', 0))
        self.send.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, iface)
        self.send.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_TTL, struct.pack('b', o.ttl))
        self.thread = threading.Thread(target=self.run, daemon=True)

    def start(self):
        self.thread.start()
        if self.r.opts.notify:
            threading.Thread(target=self.announce_loop, daemon=True).start()

    def usn(self, target):
        return self.r.opts.uuid if target == self.r.opts.uuid else '%s::%s' % (self.r.opts.uuid, target)

    def headers(self, target):
        return ('CACHE-CONTROL: max-age=1800\r\nLOCATION: %s\r\nSERVER: %s\r\n'
                'USN: %s\r\nBOOTID.UPNP.ORG: %d\r\nCONFIGID.UPNP.ORG: 1\r\n') % (
            self.location, self.r.opts.user_agent, self.usn(target), self.boot_id)

    def run(self):
        o, log = self.r.opts, self.r.log
        while not self.r.exit.is_set():
            try:
                data, addr = self.listen.recvfrom(8192)
            except socket.timeout:
                continue
            except OSError:
                break
            text = data.decode('latin-1', 'replace')
            first, _, rest = text.partition('\r\n')
            if not first.upper().startswith('M-SEARCH'):
                continue
            hdr = {}
            for line in rest.split('\r\n'):
                k, _, v = line.partition(':')
                hdr[k.strip().upper()] = v.strip()
            st = hdr.get('ST', '')
            if hdr.get('MAN', '').strip('"') != 'ssdp:discover':
                continue
            if st == 'ssdp:all':
                answers = list(self.targets)
            elif st in self.targets:
                answers = [st]
            else:
                continue  # a search for something this is not; nothing to say or log
            local = o.answer_all or addr[0] in (o.ip, o.bind, '127.0.0.1')
            answered = local and not self.silent
            log('ssdp-search', peer='%s:%d' % addr, st=st, answered=answered,
                **({} if local else {'note': 'not this machine; --answer-all to answer it'}))
            if not answered:
                continue
            try:
                mx = max(0.0, min(float(hdr.get('MX', '1') or 1), 5.0))
            except ValueError:
                mx = 1.0
            time.sleep(random.uniform(0, min(mx, 1.0)) * o.mx_fraction)
            for target in answers:
                msg = ('HTTP/1.1 200 OK\r\nDATE: %s\r\nEXT:\r\nST: %s\r\n%s\r\n') % (
                    email.utils.formatdate(usegmt=True), target, self.headers(target))
                try:
                    self.send.sendto(msg.encode('latin-1'), addr)
                except OSError as exc:
                    log('ssdp-error', error=str(exc))

    def notify(self, nts):
        for target in self.targets:
            msg = 'NOTIFY * HTTP/1.1\r\nHOST: %s:%d\r\nNT: %s\r\nNTS: %s\r\n%s\r\n' % (
                SSDP_ADDR, SSDP_PORT, target, nts, self.headers(target))
            if nts == 'ssdp:byebye':
                msg = 'NOTIFY * HTTP/1.1\r\nHOST: %s:%d\r\nNT: %s\r\nNTS: %s\r\nUSN: %s\r\n\r\n' % (
                    SSDP_ADDR, SSDP_PORT, target, nts, self.usn(target))
            try:
                self.send.sendto(msg.encode('latin-1'), (SSDP_ADDR, SSDP_PORT))
            except OSError as exc:
                self.r.log('ssdp-error', error=str(exc))
        self.r.log('ssdp-notify', nts=nts, targets=len(self.targets))

    def announce_loop(self):
        while not self.r.exit.is_set() and not self.silent:
            self.notify('ssdp:alive')
            self.r.exit.wait(self.r.opts.notify_interval)

    def vanish(self):
        self.silent = True
        if self.r.opts.byebye_on_vanish:
            self.notify('ssdp:byebye')
        self.r.log('ssdp-silent')

    def close(self):
        if self.r.opts.notify and not self.silent:
            self.notify('ssdp:byebye')
        for s in (self.listen, self.send):
            try:
                s.close()
            except OSError:
                pass


# --------------------------------------------------------------------- main --


def main():
    p = argparse.ArgumentParser(description='A mock UPnP-AV / DLNA MediaRenderer.')
    p.add_argument('--name', default='Mock Renderer', help='friendlyName in the device description')
    p.add_argument('--model', default='MockRenderer')
    p.add_argument('--manufacturer', default='mpc-hc-tests')
    p.add_argument('--uuid', default='', help='the UDN, uuid:... (default: derived from --name)')
    p.add_argument('--ip', default='', help='address put in LOCATION (default: --bind)')
    p.add_argument('--bind', default='127.0.0.1',
                   help='address the HTTP port is bound to, the interface SSDP is joined on, '
                        'and the source of the media fetch')
    p.add_argument('--port', type=int, default=49152, help='HTTP port for the description and control')
    p.add_argument('--run-secs', type=float, default=120.0, help='how long to stay up')
    p.add_argument('--log', default='', help='also write every event as a JSON line to this file')
    p.add_argument('--no-ssdp', action='store_true', help='answer no searches; add the device by address')
    p.add_argument('--notify', action='store_true', help='also send NOTIFY ssdp:alive, and byebye on exit')
    p.add_argument('--notify-interval', type=float, default=60.0)
    p.add_argument('--ttl', type=int, default=1, help='multicast TTL of announcements')
    p.add_argument('--answer-all', action='store_true',
                   help='answer searches and HTTP from other machines too (default: this machine only)')
    p.add_argument('--mx-fraction', type=float, default=0.1,
                   help='how much of the MX window to spread an answer over (1.0 is what UPnP allows)')
    p.add_argument('--sink', default=DEFAULT_SINK, help='GetProtocolInfo Sink list')
    p.add_argument('--seek-modes', default='REL_TIME,ABS_TIME',
                   help='A_ARG_TYPE_SeekMode allowed values in the AVTransport SCPD, and the units Seek takes')
    p.add_argument('--volume', type=int, default=50, help='initial volume, 0-100')
    p.add_argument('--duration', type=float, default=0.0,
                   help='media length in seconds when the DIDL-Lite carries no duration')
    p.add_argument('--fetch-rate', type=float, default=1024 * 1024,
                   help='bytes/s read ahead when the stream rate cannot be worked out from size and duration')
    p.add_argument('--buffer-secs', type=float, default=10.0,
                   help='how far ahead of the playback position the fetch may read')
    p.add_argument('--progress-secs', type=float, default=5.0, help='interval of fetch-progress events')
    p.add_argument('--user-agent', default='Linux/4.9 UPnP/1.0 DLNADOC/1.50 MockDLNA/1.0')
    p.add_argument('--no-fetch', action='store_true', help='never fetch the media URL')
    # failure switches, one behaviour each
    p.add_argument('--vanish-after', type=float, default=0.0,
                   help='N seconds after the first PLAYING, stop answering entirely')
    p.add_argument('--vanish-mode', choices=['refuse', 'blackhole', 'unaccepted'], default='refuse',
                   help='refuse: the port closes; blackhole: connections are accepted and never answered; '
                        'unaccepted: the port stays open and nothing is accepted')
    p.add_argument('--byebye-on-vanish', action='store_true', help='send ssdp:byebye when vanishing')
    p.add_argument('--standby-after', type=float, default=0.0,
                   help='N seconds after the first PLAYING, go into network standby: keep answering SOAP, '
                        'clock frozen, fetching stopped, transport commands ignored')
    p.add_argument('--standby-state', choices=['PLAYING', 'STOPPED', 'NO_MEDIA_PRESENT'], default='',
                   help='the state standby reports (default PLAYING)')
    p.add_argument('--hold-at-end', action='store_true',
                   help='at the end of the media keep reporting PLAYING with RelTime held at the duration')
    p.add_argument('--refuse-uri', type=int, nargs='?', const=714, default=0, metavar='CODE',
                   help='answer SetAVTransportURI with this UPnP error (default 714 Illegal MIME-type)')
    p.add_argument('--no-seek', action='store_true', help='answer every Seek with 710')
    opts = p.parse_args()

    if not opts.ip:
        opts.ip = opts.bind
    if not opts.uuid:
        opts.uuid = 'uuid:' + str(uuidlib.uuid5(uuidlib.NAMESPACE_URL, 'mpc-hc-tests/dlna-mock/' + opts.name))
    elif not opts.uuid.startswith('uuid:'):
        opts.uuid = 'uuid:' + opts.uuid
    if opts.standby_state == 'PLAYING':
        opts.standby_state = ''
    opts.seek_modes = [m.strip() for m in opts.seek_modes.split(',') if m.strip()]

    log = EventLog(opts.log)
    r = Renderer(opts, log)
    switches = {k: v for k, v in vars(opts).items()
                if k in ('vanish_after', 'vanish_mode', 'standby_after', 'standby_state', 'hold_at_end',
                         'refuse_uri', 'no_seek', 'no_fetch') and v}
    try:
        r.http = HttpServer(r)
    except OSError as exc:
        log('error', error='cannot listen on %s:%d: %s' % (opts.bind, opts.port, exc))
        return 2
    r.http.start()
    if not opts.no_ssdp:
        try:
            r.ssdp = Ssdp(r)
        except OSError as exc:
            log('error', error='cannot join SSDP on %s: %s' % (opts.bind, exc))
            return 2
        r.ssdp.start()
    log('up', name=opts.name, uuid=opts.uuid, location='http://%s:%d/description.xml' % (opts.ip, opts.port),
        ssdp=not opts.no_ssdp, switches=switches)

    deadline = time.monotonic() + opts.run_secs
    try:
        while time.monotonic() < deadline:
            r.tick()
            time.sleep(0.2)
    except KeyboardInterrupt:
        pass
    r.exit.set()
    r.stop_fetch('exit')
    if r.ssdp:
        r.ssdp.close()
    log('down', state=r.state, pos=round(r.position(), 2), actions=r.counts)
    time.sleep(0.3)
    log.close()
    return 0


if __name__ == '__main__':
    sys.exit(main())
