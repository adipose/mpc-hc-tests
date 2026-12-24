# win7-wmv: Windows 7's WMV decoder writes past its heap blocks

Notes and tools from clsid2/mpc-hc#4257, DrDump problem 721609 (2026-12-24). The player change is
clsid2/mpc-hc#4532 (LAV Video for WMV before Windows 8). This is not a suite that `Invoke-Suite` can run.

## The finding

`WMVDECOD.DLL` 6.1.7601.25653 (Windows 7, July 2021) writes past the end of two heap blocks when a WMV is opened,
at `wmvdecod+0x1aa32`, called from `+0x154b8`, from qasf.

| block | write | value |
|---|---|---|
| 124 bytes | block + 0xA4 | 00 -> 03 |
| 100 bytes | block + 0xA4 | 00 -> 03 |

The 100 byte block shares the Windows 7 LFH bin (0x70 stride) with the player's 104 byte theme menu vectors. When
a vector is the next block, the 3 lands in the upper half of the pointer at index 6, and the player crashes at exit
in `CMPCThemeMenu::~CMPCThemeMenu`.

| WMVDECOD | from | bad write |
|---|---|---|
| Windows 7, timestamp 56f58c44 (2016) | a guest that was not updated further | no |
| 6.1.7601.24576 | KB5001392, April 2021 | yes |
| 6.1.7601.25653 | KB5004307, July 2021 | yes |
| 6.2.9200.23324, .23403 (Windows 8) | KB5001383, KB5004302 | no |
| 6.3.9600.19988, .20063 (Windows 8.1) | KB5001393, KB5004285 | no |
| Windows 10 19041 | | no |

25653 is the last one regular Windows 7 got: the January 2023 rollup (KB5022338) has the same x64 file. The May and
June 2021 security-only updates have no wmvdecod.dll. Builds between 2016 and April 2021 were not looked at.

## Evidence from the crash reports

- The DrDump problem has 18 groups that look like Windows 7 (no win32u in the stack), back to 1.9.15.
- 10 dumps have "3 in the upper half of a pointer" at index 6, from 2.0.0.51 to 2.8.7, with EVR, madVR or MPCVR.
  All 10 have WMVDECOD 25653 and qasf loaded. None of 8 other dumps has either.
- So MPCVR, the GPU vendor and the player version are not part of it.
- The AMD crashes in the same problem (8 zero bytes, Windows 8.1 and later) are a different pattern and are still
  unexplained.

## Not shown

- The write landing in a menu vector on a test machine: 0 of 13 runs without page heap. It depends on which block
  Windows puts next.
- Why Windows 8 is not affected. Only the behavior was compared.
- 32-bit.

## Player behavior

- LAV Video is off for WMV by default (since 2013, commit 2266c13eef), and the saved setting overrides a changed
  default. #4532 therefore ignores the setting before Windows 8.
- With LAV Video doing the decoding, the decoder DLL still loads but does not do the bad write.
- Without LAV Video (Lite build, or LAV removed) the Microsoft decoder is still used.
- Copying a wmvdecod.dll into the player folder does nothing: it is loaded from its registered path. Windows 8's
  does not load on Windows 7 (error 127).
- Test only: 128 spare bytes on `CoTaskMemAlloc` requests of 88-167 bytes also stops the fault. The two blocks are
  allocated through msdmo.dll, not through the decoder's own imports.

## Tools

| file | what it does |
|---|---|
| `build.cmd` | builds `dllswap.dll`, `htrun.exe`, `mkwmv3.exe` (needs the player's minhook sources) |
| `mkwmv3.cpp` | makes a WMV3 + WMA clip with Media Foundation: `mkwmv3 clip-wmv3.wmv 800 600 5 40 528549` |
| `Get-Wmvdecod.ps1` | downloads the update that has a given build (default: the one in the crash dumps), checks it, extracts wmvdecod.dll |
| `htrun.cpp` | starts the player with a DLL injected, optionally under full page heap, plays, pauses, closes |
| `dllswap.cpp` | loads DLLs from a folder instead of System32 (this process only), logs faults and overrun block sizes |
| `Run-Swap.ps1` | one page-heap session for each decoder folder given |

Do not commit the Microsoft DLLs.

    .\build.cmd
    .\mkwmv3.exe clip-wmv3.wmv 800 600 5 40 528549
    .\Get-Wmvdecod.ps1
    .\Run-Swap.ps1 -PlayerDir C:\temp\player -Builds .\dlls\6.1.7601.25653

`-PlayerDir` is a portable copy of the player **without** LAVFilters64, so that the Microsoft decoder is used. Its
`mpc-hc64.ini` is overwritten.

A bad write shows as `FAULT ... at wmvdecod.dll+1aa32` in `out\*.swap.log`, followed by the block size and, with the
write let through, `LANDED ... 00 -> 03`. The Windows 7 decoder reproduces it on a Windows 10 host, so no guest is
needed. A Windows 8 decoder only loads there after its `api-ms-win-ntuser-dc-access-l1-1-0.dll` import name is
changed to `user32.dll`. A build that fails to load (`SWAP FAILED`) is no result, not a pass.

On Windows 7 itself the same was run in a guest (`win7pro-test`), with the player going through the `win7-d3d9`
runtime.

## What made this findable

- Look for more dumps in the DrDump groups before theorizing from two of them.
- Compare the loaded modules of the dumps that match against the ones that do not.
- Check that the test machine has the same DLL builds as the dumps. Every earlier clean run used the 2016 decoder.
- Run a control: the same harness with a decoder that should be clean.
