# capture

Analog capture (File > Open Device) driven through the capture bar, asserted
from the file it records and from whether the player keeps answering.

## What it needs

A DirectShow video capture device and an audio capture device on the machine
the suite runs on, and a built player. No rig: the probe reports
`NeedsRig = $false`.

On the host that is whatever camera is installed (e2eSoft VCam here). On a
test guest it is the avs-vcamera virtual camera in `vcamera`, which
`..\playback\Install-OutputDevices.ps1` provisions alongside `vaudio` and
`vdisplay`: a test pattern with its frame number drawn in, three sizes in two
formats, and an audio pin of its own. The suite takes whatever
`CLSID_VideoInputDeviceCategory` lists first. `CaptureAudioDevice` in
`testbed.config.psd1` picks the audio source by a friendly-name substring;
otherwise the first audio capture device is used (on a guest, vaudio's
microphone). `CaptureVideoDevice` does the same for the camera, for a machine
whose first video device is not the one to test.

## Cases

`record-with-previews`: Record Video and Record Audio with both previews on,
uncompressed AVI, 6 s. The AVI must have exactly one video and one audio
stream and its video must run most of the 6 s. Before the fix for
clsid2/mpc-hc#4285 the audio preview pin was rendered after the AVI mux was
in the graph, `CFGManager::Connect` attached it to the mux's spare input, and
the mux waited on that phantom stream forever: a 0.48 s file with two audio
streams. The stream headers are read straight from the RIFF `strh` chunks, so
nothing but PowerShell is needed.

`resolution-changes`: select the next video dimension four times while
previewing. Each one tears the graph down and rebuilds it
(`CMainFrame::BuildGraphVideoAudio`); every change must return, the window
must keep answering, and WM_CLOSE must still end the process. The rebuild
path from clsid2/mpc-hc#4280. Skipped when the device offers one dimension.

`preview-after-reselect`: reselect the current dimension three times, 5 s
apart (the clsid2/mpc-hc#4302 reporter's recipe), then read the camera's
frame number out of the preview twice, a second apart, with `PrintWindow` on
the frame's view pane (control id 59648) and the strip geometry from the
dimension combo's text. The number must decode both times and advance.
Before the fix `CFGManager::m_pUnks` kept the previous EVR-CP presenter alive
after its EVR had left the graph: it went on being painted into the same
window with a dangling pointer to its EVR (the 2.8.3.2 access violation in
#4302), and the next `FindInterface` could hand it, rather than the live
presenter, back to the frame. Unfixed `f61fd09188` on `win10-parity-2`:
frame 98 before, then 151 and 151 after the reselections, so the preview is
frozen. Skipped when the view cannot be captured or the camera draws no strip
(VCam on the host).

`record-camera-audio`: `record-with-previews` with no audio device
configured, so `CMainFrame::OpenCapture` takes audio from the video device's
own audio pin (`m_pAudCap = m_pVidCap`), the path a capture card such as the
#4280 reporter's HVR-2250 takes. The audio stream must also run most of the
6 s. Skipped when the video device has no audio output pin, as VCam has not.
The pre-fix build fails it the same way: 0.03 s of video, two audio streams.

`preview-with-mpcvr`: preview only, with MPC Video Renderer as the output
renderer. From 270018c359 capture replaced MPCVR with EVR-CP, after the
#2424 and #2737 crashes; clsid2/mpc-hc#4494 allows it again, because MPCVR
0.8.1 and later no longer crash (`preview-mpcvr-sd`). So `filtergraph.log`
must show MPC Video Renderer connected, the player must show no "Unexpected
error" box, keep answering and close. Unfixed 2.8.2 also put MPCVR in the
graph, by accident (#4280, be66b4b8b1), and hung on close, which this still
catches. A build that still has the block fails the case. It records nothing,
so it does not depend on the #4285 mux fix (#4300, a761b87396). Skipped
when there is no MPCVR, neither `MPCVR\` beside the player (a release zip has
it, a source build does not) nor a registered one.

`preview-mpcvr-sd`: the #2424 / #2737 crash. Open the device once, write its
saved type in the ini as YUY2 720x576 with a VIDEOINFOHEADER and `rcSource`
set to the picture (the media type of the #2424 card), and open it again with
MPC Video Renderer. MPCVR must connect to the Smart Tee, show no "Unexpected
error" box, and the camera's frame number must advance in the preview. The
graph has to be built at that format: a format change on a running graph keeps
the renderer, which is never offered the new type.

MPCVR pads the width to the GPU's texture row pitch (720 to 768) and asks
upstream with `QueryAccept`; ksproxy says yes but keeps sending 720 wide
samples, which the Smart Tee preview pin passes straight through. MPCVR before
0.8 then reads 884736 bytes from each 829440 byte buffer and faults on the next
page, called from `qcap.dll`. That needs a GPU that pads a 1440 byte row: on a
Radeon 780M, 0.7.1 and 0.7.3 fail and 0.8.1 and 0.11.1 pass. The Hyper-V guests
never pad (WARP and the Hyper-V adapter both give a 1440 byte pitch), so there
the case runs the same graph but passes with any MPCVR. To see the crash, run
it on a test-signed host with avs-vcamera installed and `CaptureVideoDevice`
set to `avs-vcamera`, no `MPCVR\` beside the player, and an MPCVR older than
0.8 registered: the player refuses an `MPCVR\` folder older than 0.9 and
prefers a newer one to a registered MPCVR. Skipped when there is no MPCVR
beside the player or registered, or when the device does not open at YUY2
720x576.

`record-mkv`: record to Matroska for `-MkvSeconds` (default 8) and walk the
file's Segment from end to end. It must hold one Info and one Tracks, and
every SeekHead entry must point at an element of the ID it names. The muxer
writes the SeekHead into a `Void` reserved at the start, sized for the
duration or for 24 hours, and used to write it over Info and Tracks when it
did not fit (bug ledger 149, patch773). A normal build cannot reach that in a
test's time, so the case only guards Matroska recording in general. To see
the bug, build with `voidlen = 300` forced after the reservation is computed
in `CMatroskaMuxerFilter::ThreadProc` and run with `-MkvSeconds 30`: unfixed,
the file does not parse and ffprobe finds no streams; fixed, the SeekHead
keeps Info, Tracks, Cues and Tags and drops the cluster entries. Everything
between the SeekHead and Info must also be `Void` elements: the loop that
covered that gap wrapped at its first width, so a gap of 2 to 125 bytes was
left as bare 0x80 filler with no header. `voidlen = 100` with `-MkvSeconds 1`
reaches it, since the SeekHead still fits: unfixed fails on the filler,
fixed passes. ffmpeg plays the unfixed file without a warning, so this case
is the check.

`preview-mpcvr-cropalign`: the kswdmcap.ax divide-by-zero behind DrDump
problem 793646, raised on clsid2/mpc-hc#4494. When MPCVR proposes its padded
stride, the proposal travels through the Smart Tee into the capture driver's
proxy, and `kswdmcap.ax` checks the proposed `rcSource` alignment by dividing by
`CropAlignY` without checking it. Devices that report `CropAlignX` and
`CropAlignY` 0 and an empty `rcSource` take the player down there, called from
`qcap.dll`, with any MPCVR up to 0.11.1 (dumps from 1.9.22 to 2.8.2). The case
gives avs-vcamera such a format through its format table (`vcamprobe formats
set`, no administrator rights: YUY2 704x576, `CropAlign` 0, `rcSource` empty),
opens the device there with MPCVR as `preview-mpcvr-sd` does, and resets the
camera to its compiled-in formats afterwards. Same GPU condition as
`preview-mpcvr-sd`: on a Radeon 780M MPCVR 0.11.1 fails it and MPCVR with the
proposal made only to a filter that takes its allocator passes; on the Hyper-V
guests it passes with any MPCVR. Skipped without MPCVR, or without vcamprobe
(`VCameraProbe` in `testbed.config.psd1`, default `C:\vcamera\vcamprobe.exe`)
or a camera driver that takes a format table.

## Running

    pwsh -File suites\capture\Invoke-Suite.ps1 -PlayerBinary <exe> -Case record-with-previews
    pwsh -File suites\capture\Invoke-Suite.ps1 -PlayerBinary <exe> -VMName <guest>

With `-VMName` the player (with `mpciconlib.dll` and `D3DX9_43.dll`, from
beside the exe or the checkout's `distrib\x64`) and this script go to
`C:\mpc-test\capture` on the guest, and the script runs there in its host
mode as the console user, from an interactive scheduled task: the capture bar
is driven with window messages, which only reach windows on the caller's
desktop. The guest runs Windows PowerShell 5.1, so the script stays within
it. The cases' folders come back to `-OutDir`.

The camera draws its frame number into every frame as 32 black and white
blocks along the top. `vcamera\tests\avicheck.py` reads them back from an
uncompressed recording, with the audio's frequency per channel (the camera's
own audio is 1000 Hz left, 1500 Hz right), so a case can assert that the
picture kept advancing rather than only that the file is long enough.

Each case gets `results\<case>\player\` with its own copy of the exe and a
portable `mpc-hc64.ini`, so the machine's own player settings are untouched,
and `filtergraph.log` there lists every filter connection the player made.

## Traps

The ini has to sit beside the exe, which is why the exe is copied. The
`/device` switch opens the configured device at startup; without
`UpdaterAutoCheck=0` the first-run prompt would block it. The Record button
is driven by `WM_COMMAND` `BN_CLICKED` to the dialog, not a posted click, so
it does not depend on the pointer; the mouse suite is the place for anything
that does.
