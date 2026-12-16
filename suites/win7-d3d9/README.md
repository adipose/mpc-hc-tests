# win7-d3d9

The player's D3D9 lifecycle through Windows 7's own `d3d9.dll`, on this host, with every heap that takes
part on guarded pages.

The machines in clsid2/mpc-hc#4257 run Windows 7, and its D3D9 runtime is not this host's. The
[amd-driver](../../amd-driver) submodule's `src\win7rt` runs that exact runtime (6.1.7601.17514) inside a
Windows 10 process. A fake kernel answers its `D3DKMT*` calls, and the user-mode driver under it is either
the emulator's null driver or a real vendor driver: NVIDIA's `nvd3dumx.dll` 301.42 from the DrDump
147803366 machine, told it is a GT 240. That README explains how, and what each invented field is.

## Cases

| Case | What runs | Driver |
|---|---|---|
| `host-null` | `w7host --evrcp --guard`: create, lock, draw, `PresentEx`, release while bound, reset, teardown | null |
| `host-nvidia301` | the same | NVIDIA 301.42 |
| `player-evrcp-null` | a copy of the built player with the proxy `d3d9.dll` beside it, EVR-CP, play 15 s, pause, close | null |
| `player-mpcvr-null` | the same with MPC Video Renderer in D3D9 mode | null |
| `player-evrcp-nvidia301` | as `player-evrcp-null` | NVIDIA 301.42 |
| `player-mpcvr-nvidia301` | as `player-mpcvr-null` | NVIDIA 301.42 |
| `host-null-dwm` | as `host-null`, on a composited desktop | null |
| `player-evrcp-null-dwm` | as `player-evrcp-null`, on a composited desktop | null |
| `player-mpcvr-null-dwm` | as `player-mpcvr-null`, on a composited desktop | null |
| `host-nvidia301-dxva` | as `host-nvidia301`, after creating an H.264 decoder through `dxva2.dll` (`w7host --decode`) | NVIDIA 301.42 |
| `player-evrcp-nvidia301-dxva` | as `player-evrcp-nvidia301`, on a 720p H.264 clip with LAV Video on DXVA2 native | NVIDIA 301.42 |
| `player-mpcvr-nvidia301-dxva` | as `player-mpcvr-nvidia301`, the same way | NVIDIA 301.42 |
| `player-evrcp-null-modechange` | as `player-evrcp-null`, with display mode changes staged at driver presents 40 and 100 | null |
| `player-mpcvr-null-modechange` | as `player-mpcvr-null`, the same way | null |
| `player-evrcp-nvidia301-modechange` | as `player-evrcp-nvidia301`, the same way | NVIDIA 301.42 |
| `player-mpcvr-nvidia301-modechange` | as `player-mpcvr-nvidia301`, the same way | NVIDIA 301.42 |
| `host-null-fullscreen` | as `host-null`, with an exclusive fullscreen device (`w7host --fullscreen`) | null |
| `host-nvidia301-fullscreen` | as `host-nvidia301`, the same way, and the display taken away for 0.4 s at driver present 2 | NVIDIA 301.42 |
| `player-evrcp-null-fullscreen` | as `player-evrcp-null`, started in D3D fullscreen (`/d3dfs /fullscreen`) | null |
| `player-mpcvr-null-fullscreen` | as `player-mpcvr-null`, in fullscreen with MPCVR's exclusive mode on | null |
| `player-evrcp-nvidia301-fullscreen` | as `player-evrcp-null-fullscreen`, and the display taken away for 2 s at driver present 60 | NVIDIA 301.42 |
| `player-mpcvr-nvidia301-fullscreen` | as `player-mpcvr-null-fullscreen`, the same way | NVIDIA 301.42 |
| `player-evrcp-nvidia301-fullscreen-modefail` | as `player-evrcp-nvidia301-fullscreen`, and putting the mode back fails when the display returns | NVIDIA 301.42 |
| `player-mpcvr-nvidia301-fullscreen-modefail` | as `player-mpcvr-nvidia301-fullscreen`, the same way | NVIDIA 301.42 |
| `player-evrcp-nvidia301-removed` | as `player-evrcp-nvidia301`, with the device removed at driver present 60, as a driver reset (TDR) does | NVIDIA 301.42 |
| `player-mpcvr-nvidia301-removed` | as `player-mpcvr-nvidia301`, the same way | NVIDIA 301.42 |
| `player-evrcp-nvidia301-fullscreen-removed` | as `player-evrcp-nvidia301-removed`, in D3D fullscreen | NVIDIA 301.42 |
| `player-mpcvr-nvidia301-fullscreen-removed` | as `player-mpcvr-nvidia301-removed`, in exclusive fullscreen | NVIDIA 301.42 |

The `-dwm` cases start the emulator's stand-in for the Windows 7 DWM (`w7host --dwm`) as a second process. That
covers what most Windows 7 users ran, Aero on. Each frame is then blitted into the stand-in's shared redirection
surface and reported to it, instead of going to the driver's `Present`. Those cases also fail when the surface is
never opened or any driver call fails. There are no NVIDIA `-dwm` cases yet. NVIDIA's driver refuses to blt into a
shared surface on the fake kernel, which the emulator README's "A composited desktop" describes.

The `-dxva` cases decode in the driver, as a user with hardware decoding on does: LAV Video makes its decode
surfaces on the renderer's device and the driver decodes into them. They also fail when the driver makes no
decoder, when the player decodes no frame on it, or when any driver call fails. They need two more fields
described to the driver, the video engine's codec classes and the video engines themselves, which the emulator
README's "DXVA2 decoding" covers. The null driver offers no decoder, so these are NVIDIA only.

The `-modechange` cases change the display mode under a windowed device, the way the runtime would see a user
changing resolution (`W7RT_MODECHANGE`). An Ex device's `PresentEx` then answers `S_PRESENT_MODE_CHANGED` until
the application resets, so those presents are allowed. The EVR-CP cases also fail when no new device is made
after the change. EVR-CP resets once per change. MPC Video Renderer 0.11.2 in D3D9 mode never resets: every
present after the first change answers `S_PRESENT_MODE_CHANGED` and it carries on. Its cases check only that
nothing else goes wrong.

The `-fullscreen` cases run in exclusive fullscreen. An exclusive window covers the monitor, so they run on a
desktop of their own (the emulator's `w7desk`), where nobody sees it. They also fail when the runtime never takes
the display (`D3DKMTSetVidPnSourceOwner`). On NVIDIA they take the display away for a while and give it back in
another mode (`W7RT_OCCLUDE`), as Alt+Tab or another program going fullscreen does. `S_PRESENT_OCCLUDED` and
`S_PRESENT_MODE_CHANGED` are allowed then, and the case fails if the kernel never answered a present occluded.
The runtime puts the fullscreen mode back itself when the display returns, so no application reset is expected.
The null driver never calls the kernel's `Present`, so with it these cases check exclusive mode alone. The
emulator README's "Losing the device" has the detail.

The `-modefail` cases make the runtime's own repair fail: when the display comes back, the kernel refuses the
first three `D3DKMTSetDisplayMode` calls (`W7RT_MODEFAIL`), as when another program still holds it. The
application then gets `S_PRESENT_MODE_CHANGED` in fullscreen. The EVR-CP case also fails when no new device is
made after; EVR-CP makes a new exclusive device and plays on. MPCVR gets the one `S_PRESENT_MODE_CHANGED` and
carries on with S_OK.

The `-removed` cases remove the device under the player at driver present 60 (`W7RT_REMOVE`): every device that
exists then gets `STATUS_DEVICE_REMOVED` from the kernel and reports itself reset, and a new device would work.
They fail when the removal never happened, and otherwise judge only the close, because neither renderer
recovers. The runtime gives `D3DERR_DEVICELOST` from `PresentEx`, and `TestCooperativeLevel` answers S_OK on an Ex
device. EVR-CP resets only on `D3DERR_DEVICENOTRESET` from it (`DX9AllocatorPresenter.cpp`, Paint), so it stops
presenting and the picture freezes. MPCVR presents on into `D3DERR_DEVICELOST` and never resets. That is a
playback bug of its own, not #4257, and it is reported in the results rather than asserted. NVIDIA only: the
null driver never calls the kernel.

NVIDIA's driver needs one more field in its adapter record for exclusive fullscreen, the engine class mask at
+0x4c. Without it the device has no 2D engine object, which a fullscreen `Blt` uses anyway, and the player crashes
writing through null in the driver on its first frames. That was the emulator's incomplete GT 240, not a fault in
the driver. The field is set for every NVIDIA case now.

The guard puts the runtime's and the driver's blocks on their own pages and decommits them on free, so a
write through a stale pointer faults where it happens. In the player cases it also covers the exe, MPCVR,
EVR and DXVA2. The themed menus are destroyed on the close, which is where #4257 crashes.

A case fails on any of:

1. a nonzero exit, or a player that hangs on close
2. the guard's self-test not passing (it writes once after free and once past the end, and both must fault)
3. a touch of a freed guarded block, a double free, or any access violation beyond the self-test's two
4. no frame reaching the driver's `Present`, or any present that does not return `S_OK`
5. a dialog up during playback

Point 4 matters on its own. Until amd-driver e842110, every windowed `PresentEx` under the Win7 runtime
failed with `E_FAIL`. The runtime was trying to present into this host's real DWM redirection surface. The
draws still reached the driver and every run looked clean.

## What it needs

Host only, no rig, nothing installed.

1. **The win7rt build**, or what builds it. The suite rebuilds it when the sources are newer. Windows 7's
   `d3d9.dll` goes in `drivers\d3d9w7.dll`, and the WDK headers in `third_party\wdk-include`. Neither is
   redistributed (`src\win7rt\README.md`, Setup). Where it looks, in order: `$env:MPC_TEST_W7RT`, `W7RtRoot` in
   `testbed.config.psd1`, the `amd-driver` submodule, `C:\dev\amd-driver-emulator--win7d3d9`, and
   `C:\dev\amd-driver-emulator`. The first one with a build, or with what builds one, wins.
2. **The NVIDIA driver**, for the `nvidia301` cases: `nvd3dumx.dll` 301.42, from `$env:MPC_TEST_NVUMD`,
   `<root>\drivers\nvd3dumx.dll`, or `C:\dev\mpc-hc-issue4257\drivers\nvidia-301.42\nvd3dumx.dll`. Not
   redistributed. Without it those cases are skipped.
3. **A built player and ffmpeg**, for the player cases. ffmpeg writes a 30 s MPEG-4 part 2 clip, which has no
   DXVA2 profile, so LAV decodes it in software and the renderer is the only D3D9 user. For the `-dxva` cases
   it also writes a 720p H.264 clip, which needs an ffmpeg with libx264.
4. **`MpcVideoRenderer64.ax`**, for the MPCVR cases: `$env:MPC_TEST_MPCVR` (folder or file), an `MPCVR`
   folder beside the player, or `C:\dev\mpc-hc-issue4257\w7rt-run\player\MPCVR`. The NVIDIA report had
   0.11.2.2667.

The player is copied into the results folder and runs from there with `/new` and a portable ini, so the
build folder and HKCU are untouched. MPCVR's `UseD3D11` lives in HKCU, so the proxy answers that read inside
the process.

## Results on the host (2026-12-14)

The player is patch893 (PR #4521), and the emulator is e842110.

| Case | Driver presents | Driver draws | Guarded blocks | Result |
|---|---|---|---|---|
| `host-null` | 4 | 4 | 327 | pass |
| `host-nvidia301` | 4 | 4 | 1622 | pass |
| `player-evrcp-null` | 362 | 361 | 36906 | pass |
| `player-mpcvr-null` | 369 | 736 | 31825 | pass |
| `player-evrcp-nvidia301` | 97 | 96 | 41198 | pass |
| `player-mpcvr-nvidia301` | 156 | 0 | 35205 | pass |

Composited, emulator 1cdc696. In these runs, presents means the driver blts into the stand-in DWM's surface:

| Case | Driver blts | Driver draws | Guarded blocks | Result |
|---|---|---|---|---|
| `host-null-dwm` | 4 | 4 | 336 | pass |
| `player-evrcp-null-dwm` | 727 | 361 | 36843 | pass |
| `player-mpcvr-null-dwm` | 367 | 732 | 31831 | pass |

DXVA2 decoding, emulator f2cdf8d:

| Case | Driver presents | Driver draws | Decoders | Frames decoded | Guarded blocks | Result |
|---|---|---|---|---|---|---|
| `host-nvidia301-dxva` | 4 | 4 | 1 | 0 | 2295 | pass |
| `player-evrcp-nvidia301-dxva` | 169 | 168 | 3 | 352 | 45952 | pass |
| `player-mpcvr-nvidia301-dxva` | 158 | 0 | 3 | 356 | 38476 | pass |

Each player case shows three decoders because two are created and destroyed before any frame is decoded, and
the third is kept.

Display loss, with the engine class mask set for every NVIDIA case (all the cases above passed again with it):

| Case | Driver presents | Driver draws | Guarded blocks | What the application saw | Result |
|---|---|---|---|---|---|
| `player-evrcp-null-modechange` | 369 | 368 | 39726 | 2 `S_PRESENT_MODE_CHANGED`, 2 new devices | pass |
| `player-mpcvr-null-modechange` | 368 | 734 | 31935 | 329 `S_PRESENT_MODE_CHANGED`, no new device | pass |
| `player-evrcp-nvidia301-modechange` | 145 | 144 | 46462 | 2 `S_PRESENT_MODE_CHANGED`, 2 new devices | pass |
| `player-mpcvr-nvidia301-modechange` | 116 | 0 | 34855 | 77 `S_PRESENT_MODE_CHANGED`, no new device | pass |
| `host-null-fullscreen` | 4 | 4 | 356 | exclusive, all S_OK | pass |
| `host-nvidia301-fullscreen` | 4 | 4 | 1664 | exclusive, all S_OK | pass |
| `player-evrcp-null-fullscreen` | 372 | 444 | 37262 | exclusive, all S_OK | pass |
| `player-mpcvr-null-fullscreen` | 379 | 1134 | 29213 | exclusive, all S_OK | pass |
| `player-evrcp-nvidia301-fullscreen` | 178 | 220 | 42378 | 26 `S_PRESENT_OCCLUDED`, then S_OK | pass |
| `player-mpcvr-nvidia301-fullscreen` | 251 | 4 | 34035 | all S_OK, though the kernel answered its flips occluded | pass |

Losses the runtime does not repair itself (2026-12-15; all 22 cases above passed again on the same build):

| Case | Driver presents | Driver draws | Guarded blocks | What the application saw | Result |
|---|---|---|---|---|---|
| `player-evrcp-nvidia301-fullscreen-modefail` | 220 | 401 | 45915 | 50 `S_PRESENT_OCCLUDED`, 1 `S_PRESENT_MODE_CHANGED`, 1 new device | pass |
| `player-mpcvr-nvidia301-fullscreen-modefail` | 247 | 2 | 33984 | 1 `S_PRESENT_MODE_CHANGED`, no new device | pass |
| `player-evrcp-nvidia301-removed` | 60 | 59 | 36858 | `D3DERR_DEVICELOST`, then no more presents, no new device | pass |
| `player-mpcvr-nvidia301-removed` | 60 | 0 | 34191 | 232 `D3DERR_DEVICELOST`, no new device | pass |
| `player-evrcp-nvidia301-fullscreen-removed` | 60 | 99 | 37850 | `D3DERR_DEVICELOST`, then no more presents, no new device | pass |
| `player-mpcvr-nvidia301-fullscreen-removed` | 60 | 1 | 31706 | 306 `D3DERR_DEVICELOST`, no new device | pass |

MPCVR draws nothing through NVIDIA's draw entry points, with or without DXVA2. The NVIDIA runs also present fewer
frames than the null driver. Neither has been looked into, and neither is asserted.

## What it does not cover

1. NVIDIA's kernel-mode driver, and real GPU timing. Submitted work is accepted and never executed.
2. NVIDIA's driver on a composited desktop (see above).
3. Escapes other than the engine list. These are answered with plain success.
4. Blocks the driver's CRT allocated while it loaded. Those stay on the process heap.
5. The AMD legacy driver. That driver is in the `gpu-heap` suite, on the modern runtime.
6. Real focus changes in fullscreen. A window can never be the foreground window on the `-fullscreen` cases' own
   desktop, so a loss is staged in the kernel rather than caused by Alt+Tab.
7. What the decoder writes. The surfaces are made and handed round, but the decode is never executed, so they
   hold nothing.
