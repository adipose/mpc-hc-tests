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

MPCVR draws nothing through NVIDIA's draw entry points, with or without DXVA2. The NVIDIA runs also present fewer
frames than the null driver. Neither has been looked into, and neither is asserted.

## What it does not cover

1. NVIDIA's kernel-mode driver, and real GPU timing. Submitted work is accepted and never executed.
2. NVIDIA's driver on a composited desktop (see above).
3. Escapes other than the engine list. These are answered with plain success.
4. Blocks the driver's CRT allocated while it loaded. Those stay on the process heap.
5. The AMD legacy driver. That driver is in the `gpu-heap` suite, on the modern runtime.
6. Exclusive fullscreen, and a lost device followed by `Reset`. Every case here is windowed.
7. What the decoder writes. The surfaces are made and handed round, but the decode is never executed, so they
   hold nothing.
