# MPC-HC test framework

Integration tests for MPC-HC, run against the build of whichever branch this
repository is mounted in. It is mounted as the `tests\` submodule of an MPC-HC
checkout; nothing under `src/` depends on it, and a branch that never
initialises it is unaffected. Six submodules of its own carry the test
devices, the mock Cast receiver and the driver-side runtime stand-in. The player-side additions the suites
drive are in upstream develop; `hooks\` carries them for older branches.

Where MPC-HC already declares it (clsid2/mpc-hc#4316), the submodule is
`update = none`, so the player's own `git submodule update --init --recursive`
skips it. Fetch it on purpose:

```powershell
git submodule update --init --checkout tests
git -C tests submodule update --init --recursive
```

On a branch that does not declare it yet:

```powershell
git submodule add https://github.com/adipose/mpc-hc-tests.git tests
git submodule update --init --recursive tests
.\tests\hooks\Apply-TestHooks.ps1 -Check # current develop has them all; on an older branch, drop -Check to apply
```

```
Invoke-MpcTests.ps1   the orchestrator: probes every suite, claims a test
                      rig once (only if a runnable suite needs one), runs what
                      is runnable, aggregates results
unit/                 native unit tests: a console exe linking the player's
                      DSUtil/Subtitles/SubPic static libraries and exercising
                      pure logic (parsers, path/text/language helpers) with
                      fixture input -- no player, no rig, runs in seconds.
                      GoogleTest (submodule unit/googletest) plus MpcGtest.h
                      for expected failures and isolated tests, a fixture
                      corpus, and Invoke-UnitTests.ps1 to build and run it
emulator/             bda-vtuner (submodule): virtual DVB/ATSC BDA tuner
                      driver, generated transport streams, encoding matrix,
                      and the host-to-target transport every suite uses
cast-mock/            castv2-mock-device (submodule): mock Google Cast
                      receiver -- mDNS, TLS, CastV2 protobuf, adversarial
                      failure switches
vaudio/               vaudio-endpoint (submodule): virtual sound card that
                      records what is played to it -- stereo to 7.1, shared
                      and exclusive mode
vdisplay/             idd-vdisplay (submodule): virtual monitor that can be
                      plugged, unplugged and read back -- chosen modes, HDR on
                      Windows 11
vcamera/              avs-vcamera (submodule): virtual camera with its own
                      audio pin; each frame carries its frame number
amd-driver/           amd-driver-emulator (submodule): plays the Direct3D
                      runtime's side of the user-mode display driver
                      interface, so a real graphics driver can be loaded,
                      called and bounds-checked inside a chosen process --
                      including the player's own -- on a machine without its
                      hardware
testbed/              build a Hyper-V test guest from a Windows ISO unattended,
                      and prepare any guest (test signing, settings, the
                      virtual devices, a verified checkpoint)
suites/
  unit/               the unit tier as a suite: builds and runs unit/, needs
                      no rig (its probe reports NeedsRig = $false)
  dvb/                Digital TV: headless tuner scans (/dvbscan) against
                      the virtual tuner, channel records asserted against
                      the emulator's encoding matrix; deeper standalone
                      scripts for dialog-driven scans and rendered-frame
                      probes
  chromecast/         Cast sender behaviour against the mock receiver
                      (scaffold; see its README)
  dvb-playback/       Tunes channels on the virtual tuner; asserts each
                      channel's tone reaches the virtual sound card
  playback/           Plays generated clips; asserts on the audio and the
                      frames that reached a virtual sound card and a
                      virtual monitor on the target
  translations/       The checkout's .po files through the Translation
                      Studio's ruleset (potool, loaded from that sibling
                      repository); no rig
  mouse/              Real mouse input in the target's console session;
                      asserts on what the screen showed. Hover-driven
                      behaviour, which posted messages cannot test
  osd/                The fullscreen OSD message with the docked panels up
                      and without them must be the same size; EVR-CP as the
                      control, MPC Video Renderer as the case (#4277)
  capture/            Analog capture through the capture bar against the
                      virtual camera; asserts on the AVI it records and on
                      the player staying responsive
  lifecycle/          How the frame comes down while a modal it owns is up:
                      exit or close with Options open, and a settings reset
                      that relaunches the player
  language/           Switching the interface language at runtime: after
                      leaving Hebrew for English, new windows must be laid
                      out left to right
  web/                The web interface's JSON answers polled in tight loops
                      while files open and close under them: no fault, every
                      body parses, the sizes seen are real ones
  ytdl/               yt-dlp JSON to playlist entries through a fake yt-dlp:
                      each entry keeps only its own title, source and
                      subtitles; runs the player on the host, no rig
  display/            Windows on monitors at different scaling: a themed
                      popup menu must scale with the dialog that tracks it;
                      host only, no rig, skips without two monitors at
                      different DPIs
  gpu-heap/           What a graphics user-mode driver does to the heap it
                      shares with the player: the measured stride of a size
                      class, and the legacy AMD D3D9 driver hosted inside a
                      running player with guard zones on its allocations
                      (#4257), and the drdump 710465 teardown crash
                      reproduced standalone; host only, no rig, skips the driver cases
                      without the driver binaries
  win7-d3d9/          The player through Windows 7's own d3d9.dll on a faked
                      kernel, EVR-CP and MPCVR, on the null driver and on
                      NVIDIA's real 301.42 driver, every heap guarded
                      (#4257); host only, no rig, skips what it lacks the
                      binaries for
```

## Unit tests

The unit tier stands apart from the rest of the framework: it runs no player
and needs no rig, so it is the one tier that works on a bare bench.

```powershell
.\tests\unit\Invoke-UnitTests.ps1 -InitSubmodules   # first run: fetch libs, build, run
.\tests\unit\Invoke-UnitTests.ps1                   # thereafter: incremental build + run
.\tests\unit\Invoke-UnitTests.ps1 -NoBuild WebVTT,TextFile   # a subset, no rebuild
.\tests\unit\Invoke-UnitTests.ps1 -NoBuild -List
.\tests\Invoke-MpcTests.ps1 -Suite unit             # or through the orchestrator
```

It needs a Visual Studio with the C++ toolset and `nasm.exe` on `PATH` (libass
assembles its kernels with it), the same as the player's own build. The build
step fetches the submodules the linked libraries need, and GoogleTest, which is
compiled into the executable. Tests, fixtures and `MpcGtest.h` live in
`tests\unit`; the orchestrator wrapper is `suites\unit`. The executable is a
GoogleTest binary, so Visual Studio's Test Explorer finds the tests in
`MpcUnitTests.vcxproj` as they are, and every `--gtest_*` option works.

A suite is `suites/<name>/` with a README and an `Invoke-Suite.ps1`
implementing the contract documented in `Invoke-MpcTests.ps1`: `-Probe`
reports readiness cheaply, a run takes `-VMName`/`-OutDir`/`-PlayerBinary`
and returns pass/fail counts. Suites assert declared expectations rather
than golden images, and add a submodule where they need an external
dependency the way `dvb` uses the emulator and `chromecast` the cast mock.

## The feedback loop

No suite reads the player's internals. Each runs the build under test the
way a user would and judges what came out of it:

- **What reached the devices.** The virtual sound card records every stream
  played to it, the virtual monitor and `PrintWindow` give back frames, and
  the virtual camera's frames carry their own numbers. Audio is asserted by
  tone, level and length, pictures by colour and geometry (playback, capture,
  osd, dvb-playback).
- **What the windows show.** Window state is read cross-process: list views,
  toolbars, status bar labels, dialog controls by id, DPI after a live scale
  change. Real pointer input goes through `SendInput` in the guest's console
  session (playback, mouse).
- **What the player wrote.** Its portable ini and history files after it
  exits, and the AVI a capture recorded (playback, capture, lifecycle).
- **What it answers.** The `/slave` API and the web interface, both
  driven from outside (playback).
- **The headless DVB scan.** `mpc-hc64.exe /dvbscan <start>-<stop>
  /dvbscanout <file>` scans without the dialog and writes the channel
  records as JSON, which the dvb suite asserts against the emulator's
  encoding matrix. The dialog-driven harness and `/dvb/channels.json` remain
  as second ways into the same records.

A case is proven when it fails on a build without the fix (a release from
before it, or the fix reverted) and passes with it; the case's comment and
its suite README row name both.

`PLAN.md` sets out where this goes: the test contract (verbs, the `/slave`
control API, recorded observation) the framework asserts through, the
coverage map, and the smallest steps that complete the `dvb` and
`chromecast` suites.

## Hooks: what the player has to have

The suites reach the player through its command line and its `/slave`
API. The verbs added for testing went upstream one at a time (`/dvbscan` in
#4138, the two below in #4143), so a branch cut from current develop needs
nothing applied. The patches stay under `hooks\` for branches cut before
those merges:

| Hook | Adds | Upstream |
|---|---|---|
| `0001-add-dvbscansave-…` | `/dvbscansave`: the headless scan stores the channels it found | merged, clsid2/mpc-hc#4143 |
| `0002-make-a-headless-scan-…` | exit code 1 and no modal box when a headless scan cannot run | merged, clsid2/mpc-hc#4143 |

`hooks\Apply-TestHooks.ps1 -Check` says which the checkout already has;
without `-Check` it applies the missing ones with `git am`. A branch without
them still runs: every suite probes the built binary for the verb it needs
and reports itself not ready rather than failing.

## Setup

```powershell
git submodule update --init --checkout tests   # mounted above; skip if already fetched
git -C tests submodule update --init --recursive
.\tests\emulator\tools\Install-TestBed.ps1    # WDK ISO, TSDuck, ffmpeg, config
```

The `gpu-heap` suite takes its probe from the `amd-driver` submodule, or from
`$env:MPC_TEST_AMDPROBE` or `AmdProbeRoot` in `testbed.config.psd1` to work
against a checkout of your own instead. It builds the probe on first use, and
needs the driver binaries under test put in place by hand (that submodule's
`drivers\README.md`); without them its driver cases report Skipped. The
`win7-d3d9` suite uses the same submodule's `src\win7rt`, which needs
Windows 7's `d3d9.dll` and the WDK headers put in place the same way
(`$env:MPC_TEST_W7RT` or `W7RtRoot` for a checkout of your own; its README).

The installer creates `tests\testbed.config.psd1` (gitignored); edit it to
point at your target machine (emulator README, *Where it runs*). For a target
with the virtual audio, display and camera devices, `testbed\` builds and
prepares a Hyper-V guest (its README); the DVB suites additionally need the
emulator README's Getting started through driver install and stream
provisioning. Build MPC-HC per this repository's own docs, and:

```powershell
.\tests\Invoke-MpcTests.ps1 -List    # what is runnable, and why not
.\tests\Invoke-MpcTests.ps1          # run everything runnable
```

## Versioning

The player under test is the checkout this repository is mounted in --
there is no player pin. The branch's submodule commit pins the tests, and
this repository's own submodules pin the devices: `emulator` tracks
`master` of bda-vtuner, `cast-mock`, `vaudio`, `vdisplay`, `vcamera` and
`amd-driver` track `main` of castv2-mock-device, vaudio-endpoint,
idd-vdisplay, avs-vcamera and amd-driver-emulator. A bump commit is
the record of the tested pairing.
`suites/dvb/BdaRenderMap.ps1` documents which channel-record spellings the
player emits; revisit it when the JSON format changes.
