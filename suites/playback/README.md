# playback suite

Plays generated clips in the player under test and asserts on what reached
the output devices -- not on what the player says it did.

```
New-PlaybackClips.ps1     ffmpeg-synthesised clips and clips.json, the
                          declaration of what each contains (media\, gitignored);
                          the RAR fixture is built only when WinRAR's rar.exe
                          is on the host (stored members)
Invoke-Suite.ps1          the suite: deploy the player, run the cases, assert
Run-PlayerCase.guest.ps1  target side: start the player in the console session,
                          grab a frame part-way, post menu commands and probe
                          the playlist's list control, the toolbar and the main
                          window geometry at given times, make timed HTTP
                          requests to the player's web server (and close or
                          accept dialogs they raise), wait for the player to exit
Run-ApiCase.guest.ps1     target side for the /slave API cases: host a window
                          the player connects back to, send it WM_COPYDATA
                          commands at given times (as src/MPCTestAPI does),
                          record every reply in order, close with CMD_CLOSEAPP
```

## How a case works

1. A fresh portable profile: `mpc-hc64.ini` is written beside the deployed
   exe, so the player runs in ini mode and nothing carries over from the last
   case or the guest's history. `UpdaterAutoCheck=0` is always in it; without
   it an unattended player sits behind its first-run prompt (one case is
   about that prompt and leaves the key out). A case that is
   the second run of a scenario keeps the history file
   (`mpc-hc64.history.ini`, where positions and track choices live) and
   rewrites only the settings.
2. The player is started from the command line in the console session
   (`<clip> /play /close`, plus whatever the case is about) and left alone,
   or, for a scenario that ends part-way, sent WM_CLOSE at a given time so
   that its own shutdown runs. A case can also post menu commands
   (WM_COMMAND) to the player's window at given times; that is how the
   end-of-file cases seek, change rate and reopen. The same mechanism can
   post a raw message instead of a WM_COMMAND (`3:msg:16:0` posts
   WM_CLOSE at 3 s), which is how a case closes the frame while a modal
   prompt owns the main window handle. And a case can probe
   the player's playlist list control at given times, which is how the
   playlist cases see the list's state.
3. Evidence is collected from outside the player:
   - **sound** -- the WAV the virtual audio endpoint wrote while the case
     ran, checked by `wavcheck.py`: tone per channel, and how long it lasted.
     One WAV per render stream: a player that opens a second file (next
     file in folder) leaves two, in order, and a case can assert on each;
   - **picture** -- the frame the virtual monitor was sent, captured by
     `vdisplayctl` part-way through: the colour a quarter of the way in from
     each corner of where the fitted picture should be;
   - **list state** -- the playlist's list control, read over plain integer
     list-view messages (safe cross-process): how many entries, which one
     is selected, the scroll position, and which scrollbars are showing.
     The control is found by walking the player's windows for a
     `SysListView32` whose parent chain includes the playlist bar's window
     (titled `Playlist`, docked or floating) -- the Subresync bar keeps a
     list view too. The same probe also records the main toolbar's buttons
     (the command ids, in order): `TB_GETBUTTON` writes its `TBBUTTON`
     into memory allocated in the player, read back over
     `ReadProcessMemory`, and the toolbar is the `ToolbarWindow32` whose
     first button is `ID_LEFTSEPARATOR` -- PlaceButtons adds it before
     anything else. And it records the main window's geometry: the window
     rect, the DWM extended frame bounds (their difference is the invisible
     border the player inflates its work area by), the maximized state and
     the primary monitor's work area;
   - **SMTC session** -- for a case with `UseSMTC=1`, the player's System
     Media Transport Controls session as Windows reports it to anything
     outside the player (the taskbar flyout, a Bluetooth head unit), read by
     the `smtc` control step: its title, artist, album, playback status and
     timeline at given times, and a play/pause sent through it, as a head
     unit's button does;
   - **web answers** -- for a case with the web interface on, timed HTTP
     requests to `http://127.0.0.1:<port>` (the server binds IPv4 only):
     status, elapsed ms, and the body (saved as `http-<n>.bin`). A
     4xx/5xx is an answer; a refused connection is status 0. A case can
     also close a dialog a web command raised (WM_CLOSE, then IDCANCEL,
     to the dialog window) so the player can still be closed, or accept
     one (IDOK, e.g. the RAR entry selector's Select button);
   - **API replies** -- for a `/slave` case, the guest hosts a window the
     player connects back to (`CMD_CONNECT` carries its window handle),
     sends commands as `WM_COPYDATA` at given times and records every
     notification that comes back, in order, with timestamps. The player
     sends its notifications with a blocking `SendMessage`, so the guest
     pumps messages on its own thread through every wait; a reply to a
     query arrives re-entrantly, before the query's `SendMessage` returns.
     What is asserted is the protocol itself: the track list's selected
     index, the volume and mute round trip;
   - **process** -- exited by itself, exit code 0.

The clips are built so that content identifies itself: four flat colour
quadrants (orientation), a different sine per channel and per audio track
(which track, which channel), and a subtitle track that draws one solid
band in a colour of its own (which track was rendered). Nothing is compared
against a stored image.

One observation from writing the subtitle cases, not asserted: the internal
renderer put the ASS drawing (`{n5\pos(640,360)\p1}`, an 800x120 box
around the origin) with its bottom-right corner at the position, scaled 1.2x
horizontally and 1.5x vertically on a 1920x1080 screen, where libass would
centre the box there. The band cases only ask which colour is present.

## Cases

| Case | Asserts | Tracker history |
|---|---|---|
| `plays-to-end-and-exits` | `/play /close` exits 0 by itself; 4.0 s of audio, 440 Hz left, 880 Hz right | the baseline the others stand on |
| `default-audio-track` | of two tracks, the one flagged default in the container plays | #99, #1551, #2093, #2673, #3935 |
| `fullscreen-second-monitor` | `/fullscreen /monitor 2` fills the second (virtual) monitor, right way up | #1614, #2859, #2892 |
| `rotation-metadata` | 90 degrees of display rotation is honoured, in the direction ffmpeg's autorotation renders it | #375, #3832, #3909 |
| `remember-position-first-run` | with the option on, closing the window 8 s into a 20 s clip leaves that position in `mpc-hc64.history.ini`, and 8 s of audio was heard | #1595, #1805, #2287, #2659, #3182, #3352, #3847 |
| `remember-position-resumes` | opening the clip again on the same profile plays the remaining 12 s, not 20 | same |
| `remember-position-off-starts-over` | with the option off and the position still on file, the whole 20 s plays | same |
| `repeat-file-forever` | `Loop=1 LoopMode=0`: the 4 s clip is still sounding, same tones, when the window is closed at 10 s | #1691, #1850, #2488, #3324, #3738 |
| `next-file-in-folder` | `AfterPlayback=1`: a.mkv is followed by b.mkv from the same folder, two captures with the two clips' tones | #414, #697, #1419, #2200, #2209, #2579 |
| `default-subtitle-track` | of two ASS tracks, the one flagged default is rendered: its cyan band is in the frame, not track 1's magenta one | #1551, #2452, #2876, #3283, #3914 |
| `external-subtitle-autoload` | `ext.ass` beside `ext.mkv` is loaded unasked and rendered (magenta band) | #1121, #1164, #1894, #3152 |
| `mpcvr-sdr-range` | MPC Video Renderer: 8 bit BT.709 at Y 128 limited comes out at 130.4, the 16-235 expansion | |
| `mpcvr-hdr-to-sdr-125` | 10 bit PQ 0.65 converted to SDR for a 125 nit display comes out at 233.3 | |
| `mpcvr-hdr-to-sdr-200` | the same clip for a 200 nit display comes out at 206.7, and not at the 125 nit level | |
| `mpcvr-hdr-to-sdr-dark` | 10 bit PQ 0.25 for a 200 nit display comes out at 35.2 | |
| `filters-reset-once-from-version-8` | a profile at `SettingsVersion=8` with two internal filters set to 0 comes back at version 9 with both re-enabled | a0735130e |
| `filters-kept-off-at-version-9` | the same profile at the current version keeps both filters at 0: the reset runs once, not on every launch | a0735130e |
| `add-keeps-playing` | a second instance adding a file with `/add` does not pause what is playing: the running clip sounds unbroken until the close at 8 s (about 7 s from the start of playback), and the second instance exits 0 | #3838; 76ee7f64f4 (regression since f82f61855e) |
| `start-position` | `/play /close /start 12000` on a 20 s clip plays about 8 s and exits 0 | bb8bf48324 (regression since f82f61855e) |
| `redirect-start-position` | a redirected open carrying `/start 12000` starts there: the second capture (the redirected clip) lasts about 8 s | bb8bf48324 |
| `redirect-multi-file-order` | two redirects 300 ms apart (one selection, as Explorer sends it): the first file keeps playing first and the second plays after it: 1600 Hz, then 1200 Hz | #3991, #4168, #4171; 2ac66df928 |
| `dub-with-add-is-one-entry` | `<video> /dub <audio> /add` adds one playlist entry: after the playing clip ends the dub sounds (300 Hz), and there is no third capture | #4224, #4232; b18fd6036a |
| `playlist-loops-twice` | `LoopMode=1 LoopNum=2` (counted loop, not forever): a two-entry playlist plays a, b, a, b — four captures, the two tones alternating — then stops | 2df5c77369 |
| `image-waits-without-duration` | a durationless image (`still.png` through the Generate Still Video filter, `StillVideoDuration=3`) at the head of a playlist does not advance on its own: no audio ever reaches the endpoint | fba51949c1 |
| `speed-kept-after-end` | a posted `ID_PLAY_INCRATE` (2x) before the end: the replay posted after end-of-stream still runs at 2x — the second capture lasts about 2 s, not 4 | #3595, #3915; fb9f5dd489 |
| `forced-does-not-outrank-default` | of a forced track and a default track (no languages), the default one plays | #3935; 9b4408c5c8 |
| `playlist-selection-follows-skip` | next/previous move the list's selection with the playing item: on a three-entry playlist the selection sits at 2, 2 (left behind until it catches up with the playing item), then follows 1, 2, 1 | #3840, #3996; b1741976ea |
| `playlist-shows-current-after-hidden` | a 30-entry playlist (`list30.mpcpl`) opened at entry 20 (saved playlist position) with the panel hidden: showing the panel scrolls entry 20 fully into view | #4094, #3889; 66d467b094 (#4108) |
| `playlist-no-horizontal-scrollbar` | a 30-entry playlist restored at startup (`default.mpcpl`, panel shown, no file on the command line): vertical scrollbar present, no horizontal one | #3972; fbcb10020f (#3988) |
| `folder-add-skips-duplicates` | a folder given twice, the second time in upper case: two entries, and the saved `default.mpcpl` lists a.mkv with its autoloaded a.srt and b.mkv with its autoloaded b.wav, which is not an entry of its own | perf backlog R6 (patch910) |
| `toolbar-layout-with-duplicates-is-discarded` | a saved revision-1 layout naming Stop twice is discarded: the probed toolbar has no duplicate button and holds the default buttons | #3829; a0968dc305 (#3839) |
| `toolbar-layout-without-movable-buttons-is-kept` | a saved revision-1 layout with every movable button removed (just the separators and the volume button) is honoured: no play/pause/stop on the probed toolbar | #4220; 90d2b12d68 |
| `toolbar-old-layout-has-no-duplicates` | a layout as 2.5.5 saved it (no ButtonLayoutRevision) does not put Play, Pause or Stop on the toolbar twice, and loads in its saved order rather than being replaced by the defaults | #3829; #3839; e650c468a6 (#4296) |
| `web-modal-command-does-not-freeze` | a `wm_command=815` (Options) POST holds the web thread for the 5 s SendMessageTimeout, so the GET after it goes out at ~8 s with Options still open and answers 200 within 3000 ms (unfixed: the thread stays stuck behind the modal, status 0); the overdue dialog and player closes follow | #4053; a77c59b537 |
| `web-playlist-click-with-chapters` | the remote's playlist click (`wm_command=-3&index=1`) on chaptered media opens playlist entry 2: the last capture is twotracks.mkv's 1200 Hz, not chapters.mkv's 440/880 (the click is at 6 s; chapters.mkv's own capture is not required, since a slow first launch may not have started it yet) | #4078, #4093; 4802b44e4b |
| `web-status-json-escapes-paths` | `/status.json` parses, and its `path` field equals the real path of `json test\it's ünïcode & co.mkv` exactly | #4053; a77c59b537 |
| `history-exclude-filter` | `HistoryExcludeFilter=secret` (semicolon-separated substrings, case-insensitive on the full path): `SECRET-clip.mkv` plays but leaves no entry in the history ini, while `stereo.mkv` in a second run on the same profile is recorded | #3985, #3920, #4196; f310dc2461 (#3987) |
| `history-title-with-line-break` | `linebreak.mkv`'s segment title carries an LF and a CR LF, its second line `[Injected]` and its third `third=x`; with `TitleBarTextTitle=1` the history ini holds the title as one `Title=` line with the breaks turned into spaces, and has no `[Injected]` section and no `third=` key (unfixed: the title is cut at the first break and the rest becomes a section and a key) | ledger 81; patch881 |
| `close-during-first-run-prompt` | a WM_CLOSE is posted to the frame while the first-run update-check prompt is up (the profile leaves `UpdaterAutoCheck` out so the prompt appears; the close has to be a posted message, because the runner's timed close would fire only after the prompt was dismissed); after the prompt is dismissed the player exits 0 by itself, and the saved profile's `UpdaterAutoCheck=0` proves the prompt was answered | #3989; 92583276c5 |
| `thumbnails-errors-exit-nonzero` | `/thumbnails /minimized` on a missing source exits by itself with code 1 (pre-fix: a message box nobody could dismiss, so a hang); a control run on `stereo.mkv` exits 0 and leaves `stereo.mkv_thumbs.jpg` beside the clip | #4228; 40de2ddea8 (#4234) |
| `favorite-restores-its-own-ab-range` | a favorite with A-B 10-12 s on `steps.mkv`, opened over a playing `stereo.mkv`, loops its range: `Get-ToneTimeline.ps1` hears the 800 Hz segment more than once through and nothing at 1000 Hz or above (unfixed: it starts at mark A and plays on to the end, 800 Hz once, then 900-1200 Hz) | #3863; patch760 |
| `toolbar-older-layout-keeps-its-order` | a layout as 2.5.4 saved it (no left separator, no ButtonLayoutRevision) loads in its saved order | e650c468a6 (#4296) |
| `secondary-sub-position-defaults-to-8` | a profile without `SecondarySubVerPos` saves it back as 8, the constructor's default (unfixed: 0, the missing-key fallback `LoadSettings` used) | #4299; 51937d1eee |
| `floating-playlist-restored-after-fullscreen` | with `HideWindowedControls=1`, a seeded floating playlist (`[ToolBars\Playlist] DockState=59423, Visible=1`) is hidden entering fullscreen and visible again after leaving it (unfixed 2.8.0: the autohide path can't reveal a floating bar and it stays hidden) | #4083; 5f9e5d66df |
| `zoom-stays-in-work-area` | zoom-in on an audio-only file showing the logo moves the window nowhere; a window seeded to fill the work area stays inside it and maximises on one zoom-in (unfixed 2.6.4: zooms the logo's window, and grows a full window past the work area without maximising) | #3826; a9d0cf671b |
| `rar-skip-within-archive` | a two-entry stored rar (selector dialog accepted with IDOK): skip-forward opens the second entry — 1600 Hz follows 440/880 Hz, not the next file in the folder (unfixed 2.5.5: `twotracks.mkv`, 1200 Hz) | #3644; 19432a0678 |
| `replaygain-track-gain` | a FLAC tagged `REPLAYGAIN_TRACK_GAIN=-6.00 dB`: `ReplayGainMode=1` captures about 6 dB quieter than `ReplayGainMode=0` (FLAC only; the commit reads container metadata as ffmpeg keeps it, which covers FLAC, MP4 and ID3v2 but not Opus) | #4155; 2607141ae5 |
| `hlg-on-evrcp-is-not-washed-out` | a 10-bit HLG flat field at signal 0.5 on EVR-CP comes out at 96.4, the HLG-to-SDR shader's own math (unfixed 2.8.2: no conversion, the 0.5 signal shows as-is, measured 126.4) | #4287; f185a85594 |
| `api-reports-selected-audio-track` | `/slave` API, `twotracks.mkv` (default is track 2): the `CMD_LISTAUDIOTRACKS` reply ends in the selected index 1, not -1 (unfixed 2.8.2 tested `dwFlags == EXCLUSIVE`, but the switcher forwards LAV Splitter's ENABLED); the current-track query says 1 on both builds, as the control | #4213; e7053ee236 |
| `api-volume-and-mute-round-trip` | `/slave` API: `CMD_SETVOLUME 40` / `CMD_SETMUTE 1` then 0 are answered by the volume/mute queries (40, 1, still 40 while muted, 0; the commands are new in #4075, so 2.8.0 never answers), and the capture goes silent for the muted stretch and comes back | #4075; d9f4975bff |
| `cover-art-next-file-in-same-folder` | `art\b.wav` opened over a playing `art\a.wav` (same folder, a has no art) shows its own `b.png`: the frame on the plugged monitor has the red picture in the player's view (unfixed 2.6.4 kept the folder cached from a's empty search and shows the logo) | c9a1ceda5e |
| `open-dialog-icon-with-translation` | with German active (`Lang\mpcresources.de.dll`), the Open dialog's icon static (id 128) holds an icon (unfixed 2.8.1 looked it up in the satellite DLL, which has none, and left it empty) | #4119; 10c2c03ebd |
| `modeless-dialog-follows-dpi-change` | Organize Favorites open at 100%, the primary monitor switched live to 125% (DisplayConfig, effective DPI checked, put back to 100% after): its OK button is laid out again at the new DPI, 101x26 -> 116x35 on Windows 10 and 11, and stays inside the dialog (unfixed 2.5.5 keeps it 102x26; Windows resizes the window itself on both, so that is not asserted) | #3678; e704c6b7af |
| `status-pane-reaches-time-pane` | while `long.mkv` plays, the status label (`IDC_PLAYERSTATUS`) ends 8 px before the time label (`IDC_PLAYERTIME`), read from the frame (unfixed 2.6.1 sizes it to its text: 201 px, 740 px short) | #3782; a99d7ce7c9 |
| `color-dialog-follows-color-commands` | with the Color controls dialog open and the profile at brightness 20, Increase brightness and then Reset color settings move its brightness slider to 21 and then 0, read over `TBM_GETPOS` (unfixed cd94df90a2, 2.8.5.83, stays at 20) | #4515 |
| `size-grip-after-dpi-change` | modern Dark, Organize Favorites at 100% then the monitor live to 125%: the size grip glyph, cut from the dialog's own rendering (PrintWindow) at the grip's rect, is six equal squares before (2x2, both builds) and after (3x3) (unfixed 2.8.0 draws clipped bars after the change: 2x3 3x3 2x3 3x1 3x1 2x1) | #4085, #4037; 410e511aa6 |
| `reopen-dialog-after-language-change` | German, open and cancel Organize Favorites, switch to French on the Options Theme page, reopen Organize Favorites and grow it 80 px: the player survives and saves `InterfaceLanguage=1036` (unfixed 2.7.1 read the cached template from the freed German DLL in `OnSize` and died with 0xC000041D) | #3902; f261d1b782 |
| `status-audio-icon-light-theme` | Windows 11 style light (the toolbar above the bar, sampled from the screen, is light), Audio Info off in the status bar: the bar is black like every other theme's, and the strip right of the time label, cut from a screen capture of the bar, is the bar's own colour (88%, measured) with a glyph on it (unfixed 2.8.3.18 makes the bar 249,249,249 and blits the classic 33x21 bitmap onto it: a black box, 28% bar colour) | #4301; b8651f58a9 |
| `status-audio-icon-after-options-toggle` | Audio Info turned off in Options (Theme page, `IDC_CHECK12`) with a file open and paused: the strip as shown already matches the bar invalidated whole and repainted (unfixed 2.8.3.18 leaves the time text the label left behind there, 211 pixels off) | #4301; b8651f58a9 |
| `status-audio-icon-follows-theme-change` | Windows 11 style dark, then the Options theme mode combo to Light: the toolbar above turns light (40,40,40 -> 249,249,249) and the status bar stays black with the glyph on it; before the change both builds pass (unfixed 2.8.3.18 turns the bar 249,249,249 with the bitmap's black box on it) | #4301; b8651f58a9 |
| `no-stale-frame-after-stop` | EVR-CP, `bluered.mkv` (blue first second, then red) stopped in the red part: after Pause and after Play from stopped the video pane's centre, read from the screen every ~18 ms, is never red before frame 0's blue (unfixed develop 8f79ced007: red for two reads after both, the pre-stop frame painted by `MoveVideoWindow` while the presenter was still stopped); reads taken before each stop must see red, and the last read after each command must be blue | #4257; patch767 |
| `status-audio-icon-follows-dpi-change` | Windows 11 style dark, the monitor live to 125% (the guests' 1024x768 offers no more) and back: the speaker and its "2ch" grow with the bar's DPI, 31x16 -> 38x20 px, stay clear of the strip's edges, and return to 31x16 (develop f61fd09188: the 20x11 bitmap at both scales) | #4257; a7c0081880 |
| `fullscreen-exit-keeps-size-across-dpi` | window on the 100% primary, fullscreen monitor the plugged 3840x2160 at 200% (`FullScreenMonitor={plugged}`, `FullscreenSeparateControls=0`): two fullscreen round trips each give back the 1038x718 window (unfixed patch769: WM_DPICHANGED's 96/192 rect taken on exit, 519x359 then 406x180) | #4319 |
| `dsm-trailing-bytes-plays-to-end` | `tail.dsm`, PCM in DSM written by the clip script with two zero bytes after the last packet: plays its 4.0 s, 440/880 Hz, and exits 0 (unfixed a19e22c0a6: `Sync()` returns without moving, `DemuxLoop` spins at full CPU, never exits) | patch770 |
| `subtitle-shift-after-track-change` | `subshift.mkv` with `RenderSSAUsingLibass=1`, paused: Next subtitle on the SRT track, next subtitle track (the libass ASS, which the Subresync bar cannot edit), then Shift subtitle up twice; the player is still there for the close at 10 s and exits 0 (unfixed d74fa713a8: 0xC0000005 at the first shift, `SaveSubtitle` through a null `m_pSubStream`) | patch771 |
| `dsm-trailing-bytes-seek-near-end` | the same file with `/start 3950`, past the last packet's start, so `FindSyncPoint`'s scan reaches the end: exits 0 (unfixed: the scan spins on the same `Sync()`) | patch770 |
| `web-pages-escape-media-text` | `markup.mkv`, whose title and audio track name are `<img src=x onerror=alert(1)>`, with `TitleBarTextTitle=1`: `/status.html` carries the title, and `/variables.html`'s audiotrack paragraph has it escaped (unfixed, before #4334: the raw tag). The script side, `javascript.js` writing the title with `innerHTML`, needs a browser and is not checked | #4334 (patch776) |
| `m3u-lists-itself` | `m3u\self.m3u` lists `clip.mkv`, then itself as `self.m3u` and as `..\m3u\SELF.m3u`: the clip plays once (one 4.0 s capture, 440/880 Hz) and `/play /close` exits 0 (unfixed develop 6898c670d6: `ParseM3UPlayList` recurses until the stack overflows) | #4350 (patch789) |
| `m3u-lists-itself-through-another` | `m3u\a.m3u` lists `a.mkv` and `b.m3u`, which lists `b.mkv` and `a.m3u`: with `LoopMode=1`, `LoopNum=1` the two clips play once each, in order, and the player exits 0 (unfixed: the two open each other until the stack overflows) | #4350 (patch789) |
| `pause-when-minimized` | `PauseWhenMinimized=1`, `steps.mkv` (video, tone stepping every 2 s), `SC_MINIMIZE` posted at 3 s and `SC_RESTORE` at 7, closed at 11: the frame is iconic at 4 s and not at 8, the captures sound for 4-8 s (about 6) and the last tone fits that much playing, so it was a pause and not a mute (unfixed develop, which has no such setting: about 10 s) | patch789 |
| `pause-when-minimized-user-pause-wins` | the same, with Play posted at 4 s and Pause at 6 while minimized: the restore must not resume the user's pause, 3-5.5 s of sound (about 4) | patch789 |
| `pause-when-minimized-off` | the setting off (the default), minimized 3-7 s: playback is not interrupted, at least 8.5 s of sound | patch789 |
| `vertical-align-applies-at-once` | EVR-CP, `long.mkv` playing in a seeded tall window: Options > Playback > Vertical alignment set to Top and OKed puts the picture at the pane's top, then Bottom at its bottom, at the same height as before; the read before Options is the control (centred, bars to spare). Rows read from the screen (unfixed develop cd72cbace3: centred both times, until the next resize) | #4440 (patch845) |
| `fps-rate-ignores-unused-ids` | EVR-CP, `flat_sdr.mkv` (24 fps): a posted FPS25 item (5021) makes `/status.json`'s `rate` 25/24, and after 1.00x the unused rate id 5015 leaves it at 1 (unfixed develop 98ce8e37f3: an `\|\|` that is always true sends 5015 down the fps path, 25/24 again) | ledger 19 (patch819) |
| `info-bar-chapter-after-hidden-pause` | `chapters.mkv` with the information bar hidden, paused at 7 s and the bar shown with View > Information at 8 s: its Chapter line names the chapter of the paused position, read from the time label (unfixed develop ce7d91a750: `one (1/3)`, the chapter it had at open) | #4385 (patch840) |
| `info-bar-dvd-after-hidden-pause` | the sample DVD (`-SampleDvd`, a dvdauthor build with chapters at 0, 10 and 20 s; skipped without one), the information bar hidden, Next chapter at 4 s, paused at 6 s, shown with View > Information at 7 s: the Location line names chapter 02/03 (unfixed develop ce7d91a750: `-`, as set at open) | #4385 (patch840) |
| `autocopy-libass-embedded` | `autocopy.mkv`'s embedded ASS line with `RenderSSAUsingLibass=1`, auto-copy toggled on at 3 s: at 5.5 s the clipboard holds the line without its tags, `Auto-copy line` and `second row` (unfixed 99f6619212: the runner's sentinel, nothing was copied, because libass gets the embedded events and auto-copy read the internal renderer's empty parse) | patch862 |
| `autocopy-libass-external` | the same line as `autocopy-ext.ass` beside `autocopy-ext.mkv`, libass on: the same clipboard text (copied before the fix too) | patch862 |
| `autocopy-internal-embedded` | `autocopy.mkv` with libass off: the same clipboard text, from the internal renderer (unchanged by the fix) | patch862 |
| `dvd-opens-evr-cp` | the sample DVD (`-SampleDvd`, skipped without one) in EVR-CP, closed at 8 s: the player exits (unfixed develop c3b1ef26ae: the render thread's HLG input pin check deadlocks with the DVD's in-band format change, the player stays at "Opening..." and ignores WM_CLOSE) | patch841 |
| `libass-buffered-embedded-track` | `subs.mkv` with `RenderSSAUsingLibass=1` and `SPCSize2=10`, so libass renders on the queue's thread: the default track's cyan band is in the frame and the player exits 0. A player from before the change runs this without the thread (the buffer was forced off with libass) and passes too; what fails on it is `unit\test_SubPicQueue.cpp` | patch865 |
| `libass-buffered-external-file` | the same settings on `ext.mkv` + `ext.ass`: the magenta band | patch865 |
| `libass-buffered-after-seek` | the same on `subs.mkv` with a seek back posted at 1.5 s, which drops what the thread rendered ahead: the band is in the frame captured at 2.5 s | patch865 |
| `templateless-dialog-follows-dpi-change` | Pan&Scan presets (4105, a CDpiAwareResizableDialog with no GetDialogTemplateID or SetupAnchors) open at 100%, the primary monitor live to 125%, then the dialog grown by 80 px: its OK button is laid out again at the new DPI and stays inside the dialog, and after the resize OK keeps its distance from the bottom-right corner and the preset list grows with it (unfixed: controls keep their 100% size and lose their anchors) | patch869 |
| `property-sheet-follows-dpi-change` | File > Properties (814) open at 100%, the primary monitor live to 125%, then the sheet grown by 80 px: its Close button and the Details page's Type field are laid out again at the new DPI, Close stays inside the sheet and keeps its distance from the bottom-right corner after the resize (unfixed: both keep their 100% size around 125% text) | patch869 |
| `info-bar-tooltips-removed-on-close` | a four-file playlist with the statistics and information bars shown, skipped to the next file three times: no tooltip of the player's process (`TTM_GETTOOLCOUNT`) holds more tools after the skips than after the first open, give or take one (unfixed: the statistics bar's tooltip gains one tool per line on every open, because `RemoveAllLines` never removed them) | patch874 |
| `album-in-info-bar` | `album.mp3`, `album.flac` and `album.m4a` (ID3v2 TALB, FLAC ALBUM, MP4 alb) with the information bar shown: an Album line saying `Sine Sessions` right after Author; `noalbum.mp3` (title and artist only) has Author and no Album line (unfixed develop 760caa2541: no Album line for any of them) | #4497 (patch879) |
| `album-in-media-overlay` | the same four runs with `UseSMTC=1`: the player's session in Windows' media overlay (`GlobalSystemMediaTransportControlsSessionManager`, read in the console session) has AlbumTitle `Sine Sessions` for the tagged clips and empty for `noalbum.mp3` (unfixed: empty for all). Skipped, with the reason, when the session manager cannot be read or holds no session for the player | #4497 (patch879) |
| `mp4-track-name-from-udta` | `tracknames.mp4`, whose one tx3g track has its `hdlr` name cut short by a byte as in #634 and the whole name 简体中文 in `trak/udta/name`: after `ID_STREAM_SUB_NEXT`, `/variables.html`'s subtitletrack paragraph carries 简体中文 (without the `udta/name` atom: `ç®€ä½“ä¸­æ–`, the `hdlr` name decoded as CP-1252) | #634 (patch907) |
| `smtc-follows-next-file` | `UseSMTC=1`, `stereo.mkv` skipped to `long.mkv` at 3 s, the player's SMTC session read from outside it: after the skip it reports the second file's 20 s end and a moving position, a pause posted at 10 s shows as Paused, and a play/pause sent through SMTC resumes it (unfixed develop e1bbff4c83: the first file's 4 s end, a frozen position, Playing through the pause) | #4450 (patch868) |

`-Case <pattern>` runs only the cases whose name matches (one pattern per
argument, `-like` wildcards), e.g. `-Case default-audio-track` or
`-Case 'remember-position-*'`. A skipped case is not counted at all.

Two groups skip themselves, with a note naming the folder, when the player
under test lacks what they need. The `mpcvr-*` cases need `MPCVR\` beside the
exe, which only the installer and the release zips make. The two translation
cases need `Lang\mpcresources.de.dll` and `.fr.dll` built for the exe's own
version: the player loads a translation only when its file version is the
exe's major.minor.patch.0, and otherwise runs in English without a word. A
slot has them only if it built the translations, and a later project-only build
leaves the old ones behind. `build.bat Build x64 Translations` rebuilds them.

Each was checked the other way round when written: the default-track capture
is rejected against the other track's tone, the stereo capture against
swapped channels, so a pass means something. The two PQ 0.65 cases are each
other's control: the same clip at two display targets must come out at two
different levels, so a stuck value cannot pass both.

The renderer cases differ from the rest in three ways:

- MPC Video Renderer keeps its settings in the registry, not the player's ini,
  under the user that runs the player. `Invoke-PlayerCase -Renderer` hands them
  to `Run-PlayerCase.guest.ps1`, which applies them as that user and puts back
  what was there.
- The ini pins `LastGPUCheck` and the LAV `HWAccel`. Without them MPC-HC writes
  `UseD3D11` back to 1 on a fresh profile, and a Direct3D 9 case would quietly
  run on Direct3D 11.
- The clips are flat fields, 25 s long, captured at 12 s. On a guest with no
  GPU the renderer takes several seconds to start and compiles its shaders, so
  at 3 s the frame is still the player's logo. The expected level is worked out
  from the clip's declaration by `Get-FieldLevel`, not read off another
  renderer, and `New-PlaybackClips.ps1` refuses to write a clip that does not
  decode back to the code value it was given.

## What it needs on the target

Two virtual devices, siblings of the tuner emulator:

- **vaudio-endpoint** -- a sound card that records what is played to it;
- **idd-vdisplay** -- a monitor that can be plugged, unplugged and read back.

Both work on a guest with no GPU and no audio hardware, and both are
submodules here (`tests\vaudio`, `tests\vdisplay`). Running the suite against
a provisioned guest needs them checked out, not built; building
(`tools\Install-Toolchain.ps1`, then `tools\Build.ps1`, in each) is only for
installing the drivers. `$env:MPC_TEST_VAUDIO` and `$env:MPC_TEST_VDISPLAY`
point the suite at other checkouts.

`Install-OutputDevices.ps1` provisions one guest: installs both drivers,
proves each works there (a plug/capture/unplug, and a two-tone played and read
back), and checkpoints the result. On a pooled rig, run it for every guest with
the pool closed to claims.

Installing a driver changes what a guest *is*, so the suite does not do it
unasked. If the devices are absent it reports that and counts itself skipped.
`-InstallDrivers` installs them first: use it on a guest you hold and will
revert, or as part of provisioning a pool.

```powershell
.\tests\suites\playback\Invoke-Suite.ps1 -VMName <guest> -OutDir <dir> `
    -PlayerBinary <path\to\mpc-hc64.exe> [-InstallDrivers]
```

Artefacts per case land in `-OutDir`: the guest's JSON, the captured WAV and
the captured PNG, so a failure can be looked at rather than re-run.

## Not yet here

Driving a running player goes as far as posted WM_COMMAND messages
(seek, play, change rate, reopen), read-only probes of the playlist's
list control and the main toolbar's buttons, HTTP requests against
the web interface, and the `/slave` API (WM_COPYDATA commands to the
player, its replies recorded). A `CMD_SETPOSITION`-before-load case
for 3d06f27984 was considered and dropped: an early SETPOSITION is a
no-op on the unfixed build too (`SeekTo` has no graph yet), so there
is no observable difference to assert -- the commit's real fix needs
a media close already in flight when the command lands, a race the
harness cannot stage (the comment at the API cases in
Invoke-Suite.ps1 says more). HDR cases
need a Windows 11 guest (the virtual monitor does HDR there) and a
renderer that outputs HDR.
