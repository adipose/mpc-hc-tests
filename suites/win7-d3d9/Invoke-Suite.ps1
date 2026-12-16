<#
.SYNOPSIS
    The win7-d3d9 suite: the player's D3D9 lifecycle through Windows 7's own d3d9.dll, on a faked kernel, with
    every heap that takes part on guarded pages.

.DESCRIPTION
    The machines in clsid2/mpc-hc#4257 run Windows 7, whose D3D9 runtime differs from this host's. The amd-driver
    submodule's src\win7rt runs that exact runtime (6.1.7601.17514) inside a Windows 10 process: a fake kernel
    answers its D3DKMT calls, and the user-mode driver under it is either the emulator's null driver or a real
    vendor driver, NVIDIA's nvd3dumx.dll 301.42 from the DrDump 147803366 machine, described to it as a GT 240.

    Two ways in. w7host runs a renderer-shaped lifecycle on its own (create, lock, draw, PresentEx, release while
    bound, reset, teardown). The player cases put the runtime under a built player through a proxy d3d9.dll
    beside a copy of the exe, play a clip with EVR-CP or MPC Video Renderer in D3D9 mode, pause and close it
    (the themed menus are destroyed on that close).

    Six variations. The -dwm cases run beside w7host --dwm, a stand-in for Windows 7's DWM, so presents take
    the composited path a desktop with Aero on takes. The -dxva cases decode H.264 in the driver through
    DXVA2: w7host --decode creates a decoder, and the player plays a 720p H.264 clip with LAV Video on DXVA2
    native, so decode surfaces made by the driver go to the renderer. The -modechange cases change the display
    mode under a windowed device, and the -fullscreen cases run in exclusive fullscreen on a desktop of their own
    (w7desk), taking the display away and giving it back in another mode on NVIDIA's driver. The -modefail
    cases also make putting the fullscreen mode back fail, and the -removed cases remove the device under the
    player as a driver reset (TDR) does.

    The guard puts the runtime's and the driver's heap blocks on their own pages and decommits them on free,
    so a write through a stale pointer faults where it happens; in the player cases it also covers the exe,
    MPCVR, EVR and DXVA2. Its self-test (one write after free, one past the end) must fault in every run, or
    a quiet run means nothing.

    Each case fails on: a nonzero exit, a touch of a freed guarded block, a double free, any other access
    violation, no frame presented, or any present that does not return S_OK. That last one is a regression
    check as well: until e842110 every windowed PresentEx under the Win7 runtime failed with E_FAIL, and the
    runs still looked clean.

    What it needs, all on the host, no rig:
      - The win7rt build (build\w7host.exe and build\w7shim\), or what builds it: Windows 7's d3d9.dll as
        drivers\d3d9w7.dll and the WDK headers in third_party\wdk-include (src\win7rt\README.md, Setup).
        Where: $env:MPC_TEST_W7RT, W7RtRoot in testbed.config.psd1, the amd-driver submodule,
        C:\dev\amd-driver-emulator--win7d3d9, C:\dev\amd-driver-emulator; the first with a build or what
        builds it.
      - For the nvidia301 cases, nvd3dumx.dll 301.42: $env:MPC_TEST_NVUMD, <root>\drivers\nvd3dumx.dll or
        C:\dev\mpc-hc-issue4257\drivers\nvidia-301.42\nvd3dumx.dll. Skipped without it.
      - For the player cases, a built player and ffmpeg (for the clips; the -dxva ones need libx264). The MPCVR cases need
        MpcVideoRenderer64.ax: $env:MPC_TEST_MPCVR (folder or file), an MPCVR folder beside the player, or
        C:\dev\mpc-hc-issue4257\w7rt-run\player\MPCVR.

    The player is copied into the results folder and runs from there with /new and a portable ini, so nothing
    in HKCU is written and the build folder is untouched.

.EXAMPLE
    .\Invoke-MpcTests.ps1 -Suite win7-d3d9
    pwsh -Command "& .\suites\win7-d3d9\Invoke-Suite.ps1 -Case 'host-null','player-evrcp-null'"
#>
[CmdletBinding()]
param(
    [switch]   $Probe,
    [string]   $VMName = '',
    [string]   $OutDir = (Join-Path $PSScriptRoot 'results'),
    [Alias('Exe')]
    [string]   $PlayerBinary,
    [string[]] $Case,
    [int]      $Rounds = 3,
    [int]      $PlaySeconds = 15,
    [int]      $PauseSeconds = 3
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$description = "The player's D3D9 lifecycle through Windows 7's own d3d9.dll on a faked kernel, null driver and NVIDIA's real 301.42 driver, every heap guarded (#4257); host only, no rig"
$testsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$repoRoot  = Split-Path $testsRoot -Parent

$allCases = 'host-null', 'host-nvidia301',
            'player-evrcp-null', 'player-mpcvr-null', 'player-evrcp-nvidia301', 'player-mpcvr-nvidia301',
            'host-null-dwm', 'player-evrcp-null-dwm', 'player-mpcvr-null-dwm',
            'host-nvidia301-dxva', 'player-evrcp-nvidia301-dxva', 'player-mpcvr-nvidia301-dxva',
            'player-evrcp-null-modechange', 'player-mpcvr-null-modechange',
            'player-evrcp-nvidia301-modechange', 'player-mpcvr-nvidia301-modechange',
            'host-null-fullscreen', 'host-nvidia301-fullscreen',
            'player-evrcp-null-fullscreen', 'player-mpcvr-null-fullscreen',
            'player-evrcp-nvidia301-fullscreen', 'player-mpcvr-nvidia301-fullscreen',
            'player-evrcp-nvidia301-fullscreen-modefail', 'player-mpcvr-nvidia301-fullscreen-modefail',
            'player-evrcp-nvidia301-removed', 'player-mpcvr-nvidia301-removed',
            'player-evrcp-nvidia301-fullscreen-removed', 'player-mpcvr-nvidia301-fullscreen-removed'
# The -removed cases remove the device at this driver present, as a driver reset (TDR) does (W7RT_REMOVE). Neither
# renderer recovers from it: on a D3D9Ex device TestCooperativeLevel answers S_OK, which EVR-CP waits on for
# D3DERR_DEVICENOTRESET, and MPCVR presents on into D3DERR_DEVICELOST. So these check only that the device goes
# away cleanly. NVIDIA only, like -modefail: the null driver never calls the kernel.
$removeAt = '60'
# The -modefail cases are -fullscreen with restoring the mode failing when the display comes back
# (W7RT_MODEFAIL): this many of the kernel's SetDisplayMode calls fail. EVR-CP must then make a new device.
$modeFailCount = '3'
# The -modechange cases stage a display mode change at these driver presents (W7RT_MODECHANGE).
$modeChangeAt = '40,100'
# The -fullscreen cases run in exclusive fullscreen on a desktop of their own (w7desk) and take the display away
# at this driver present for this long, giving it back in another mode (W7RT_OCCLUDE). Only a driver that calls the
# kernel's Present sees it, so NVIDIA's; with the null driver these cases check exclusive mode alone.
$occludePlayer = '60:2000:m'
$occludeHost = '2:400:m'
# Composited (-dwm) cases on NVIDIA's driver are left out: its Blt into a shared surface fails on the fake kernel
# (the emulator's src\win7rt\README.md, "A composited desktop"). DXVA2 decoding (-dxva) is NVIDIA only: the null
# driver offers no decoder.

# What NVIDIA's driver has to be told about a GT 240 that is not there: fields of its private adapter record and
# the reply to the escape that lists the GPU's engines. src\win7rt\README.md, "A real vendor driver", says what
# each one is. +0x4c is the engine class mask; 0x400000 is one of the bits that give the device its 2D engine,
# which an exclusive fullscreen Blt uses unconditionally (without it, a null write at nvd3dumx+0x9db0ed).
$nvPriv = '4c=400000,54=40,74=2000,78=2000,84=800,4b4=1002,ee4=s:\REGISTRY\MACHINE\SYSTEM\CurrentControlSet\Control\Video\{4257w7rt-0000-0000-0000-000000000000}\0000'
$nvEsc  = '30=1,34=d,70=2'
# For DXVA2 decoding, also the video engine's codec classes in the record (+0x50) and the three video engines,
# types 7, 8 and 9, in the engine list. The README's "DXVA2 decoding" section says how these were found.
$nvPrivDxva = '50=44100,' + $nvPriv
$nvEscDxva  = '30=1,34=d,38=7,3c=8,40=9,70=5'

# --- where things are --------------------------------------------------------

function Test-W7Root([string] $r) {
    if (-not $r -or -not (Test-Path (Join-Path $r 'src\win7rt\w7host.cpp'))) { return $false }
    $built = (Test-Path (Join-Path $r 'build\w7host.exe')) -and (Test-Path (Join-Path $r 'build\w7shim\d3d9.dll')) -and
             (Test-Path (Join-Path $r 'build\w7shim\d3d9w7.dll'))
    $buildable = (Test-Path (Join-Path $r 'drivers\d3d9w7.dll')) -and
                 (Test-Path (Join-Path $r 'third_party\wdk-include\d3dumddi.h'))
    $built -or $buildable
}

function Find-W7Root {
    if ($env:MPC_TEST_W7RT) { return $env:MPC_TEST_W7RT }
    $dir = $testsRoot
    while ($dir) {
        $cand = Join-Path $dir 'testbed.config.psd1'
        if (Test-Path $cand) {
            $cfg = Import-PowerShellDataFile $cand
            if ($cfg.ContainsKey('W7RtRoot') -and $cfg.W7RtRoot) { return $cfg.W7RtRoot }
            break
        }
        $dir = Split-Path $dir -Parent
    }
    foreach ($cand in (Join-Path $testsRoot 'amd-driver'), 'C:\dev\amd-driver-emulator--win7d3d9', 'C:\dev\amd-driver-emulator') {
        if (Test-W7Root $cand) { return $cand }
    }
    $null
}

function Find-NvidiaUmd {
    foreach ($cand in $env:MPC_TEST_NVUMD, (Join-Path $root 'drivers\nvd3dumx.dll'),
                      'C:\dev\mpc-hc-issue4257\drivers\nvidia-301.42\nvd3dumx.dll') {
        if ($cand -and (Test-Path $cand)) { return (Resolve-Path $cand).Path }
    }
    $null
}

function Find-Mpcvr {
    $cands = @()
    if ($env:MPC_TEST_MPCVR) {
        $cands += if ($env:MPC_TEST_MPCVR -like '*.ax') { Split-Path $env:MPC_TEST_MPCVR -Parent } else { $env:MPC_TEST_MPCVR }
    }
    if ($PlayerBinary) { $cands += Join-Path (Split-Path $PlayerBinary -Parent) 'MPCVR' }
    $cands += 'C:\dev\mpc-hc-issue4257\w7rt-run\player\MPCVR'
    foreach ($c in $cands) { if ($c -and (Test-Path (Join-Path $c 'MpcVideoRenderer64.ax'))) { return (Resolve-Path $c).Path } }
    $null
}

$root = Find-W7Root

if ($Probe) {
    $ready = $true; $reason = ''
    if (-not $root -or -not (Test-W7Root $root)) {
        $ready = $false
        $reason = 'no win7rt build, and nothing to build it from (Windows 7 d3d9.dll as drivers\d3d9w7.dll and the WDK headers; see the amd-driver submodule''s src\win7rt\README.md)'
    }
    return [pscustomobject]@{ Suite = 'win7-d3d9'; Description = $description; Ready = $ready; Reason = $reason; NeedsRig = $false }
}

if (-not $root) { throw 'no win7rt build found; see the suite README' }
if ($Case) {
    $unknown = $Case | Where-Object { $_ -notin $allCases }
    if ($unknown) { throw "Unknown case(s): $($unknown -join ', '). Available: $($allCases -join ', ')" }
} else {
    $Case = $allCases
}

New-Item -ItemType Directory -Force $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
$passed = 0; $failed = 0; $skipped = 0
$notes = [System.Collections.Generic.List[string]]::new()
function Note { param([string] $Colour, [string] $Text) $notes.Add($Text); Write-Host "  $Text" -ForegroundColor $Colour }
function Pass { param([string] $Case, [string] $Text) $script:passed++; Note Green  "PASS $Case -- $Text" }
function Fail { param([string] $Case, [string] $Text) $script:failed++; Note Red    "FAIL $Case -- $Text" }
function Skip { param([string] $Case, [string] $Text) $script:skipped++; Note Yellow "SKIP $Case -- $Text" }

# --- build if missing or older than the sources ------------------------------

$hostExe = Join-Path $root 'build\w7host.exe'
$shimDir = Join-Path $root 'build\w7shim'
$deskExe = Join-Path $root 'build\w7desk.exe'
$outputs = @($hostExe, (Join-Path $shimDir 'd3d9.dll'), (Join-Path $root 'build\nullumd.dll'), $deskExe)
$oldest = $outputs | Where-Object { Test-Path $_ } | ForEach-Object { (Get-Item $_).LastWriteTime } | Sort-Object | Select-Object -First 1
$newestSource = Get-ChildItem (Join-Path $root 'src\win7rt') -File -Include *.cpp, *.h -Recurse |
                ForEach-Object { $_.LastWriteTime } | Sort-Object -Descending | Select-Object -First 1
if (@($outputs | Where-Object { -not (Test-Path $_) }).Count -or ($oldest -and $newestSource -gt $oldest)) {
    Note Cyan "building win7rt in $root"
    $buildLog = Join-Path $OutDir 'win7rt-build.log'
    & (Join-Path $root 'build.ps1') -Target win7rt *>&1 | Tee-Object -FilePath $buildLog | Out-Null
    if (@($outputs | Where-Object { -not (Test-Path $_) }).Count) { throw "win7rt did not build; see $buildLog" }
}
$runtime = Join-Path $shimDir 'd3d9w7.dll'
$nullUmd = Join-Path $root 'build\nullumd.dll'
$nvUmd = Find-NvidiaUmd
Note Cyan "win7rt: $root ($(git -C $root log -1 --format=%h 2>$null))"

# --- reading a run's log -----------------------------------------------------

# The guard's self-test writes once after free and once past the end of a block of its own, so a healthy run
# has exactly two access violations and one "FREED block" line. Anything beyond that is the finding.
function Read-W7Log([string] $Path) {
    $lines = if (Test-Path $Path) { @(Get-Content $Path) } else { @() }
    $selfTests = @($lines -match 'self-test passed').Count
    $selfTestBad = @($lines -match 'guardheap: installed on .* self-test (?!passed)').Count
    $freed = @($lines -match 'of a FREED block')
    $avs = @($lines -match 'EXCEPTION c0000005')
    $otherExc = @($lines -match 'EXCEPTION (?!c0000005|e06d7363)')
    $totals = @($lines | ForEach-Object { if ($_ -match "a real driver's totals so far: (\d+) presents, (\d+) draws, (\d+) blts") { [pscustomobject]@{ P = [int]$Matches[1]; D = [int]$Matches[2]; B = [int]$Matches[3] } } })
    $appPresents = 0
    foreach ($l in $lines) { if ($l -match 'w7shim: .* #(\d+) -> ') { $appPresents = [Math]::Max($appPresents, [int]$Matches[1]) } }
    $badPresents = @($lines -match 'w7shim: .* #\d+ -> (?!00000000)[0-9a-f]{8}')
    $notOk = 0; $modeChanged = 0; $occluded = 0
    foreach ($l in $lines) {
        if ($l -match '\((\d+) not S_OK so far(, (\d+) of them S_PRESENT_MODE_CHANGED)?|w7shim: \d+ application presents, (\d+) not S_OK, (\d+) of them') {
            $notOk = [Math]::Max($notOk, [int]("$($Matches[1])$($Matches[4])"))
            if ($Matches[3] -or $Matches[5]) { $modeChanged = [Math]::Max($modeChanged, [int]("$($Matches[3])$($Matches[5])")) }
        }
        if ($l -match 'w7shim: .*, (\d+) S_PRESENT_OCCLUDED') { $occluded = [Math]::Max($occluded, [int]$Matches[1]) }
    }
    # Devices made after the first staged mode change: the application's reset.
    $staged = 0; $devicesAfter = 0
    foreach ($l in $lines) {
        if ($l -match 'kmt: display mode change #\d+ staged') { $staged++ }
        elseif ($staged -and $l -match 'kmt: CreateDevice -> ') { $devicesAfter++ }
    }
    # Devices made after the device was removed or restoring the mode failed: the application's rebuild.
    $lost = $false; $devicesAfterLoss = 0
    foreach ($l in $lines) {
        if ($l -match 'kmt: device removal #|D3DKMTSetDisplayMode #\d+ on device \w+ answered') { $lost = $true }
        elseif ($lost -and $l -match 'kmt: CreateDevice -> ') { $devicesAfterLoss++ }
    }
    $blocks = 0
    foreach ($l in $lines) { if ($l -match 'guardheap: (\d+) allocations \(') { $blocks = [int]$Matches[1] } }
    [pscustomobject]@{
        SelfTests     = $selfTests
        SelfTestBad   = $selfTestBad
        StaleTouches  = [Math]::Max(0, $freed.Count - [Math]::Min(1, $selfTests)) + @($lines -match 'DOUBLE FREE|HeapReAlloc of a freed block').Count
        FirstStale    = if ($freed.Count -gt 1) { ($freed[1] -replace '^.*guardheap: ', '') } else { $null }
        ExtraAVs      = [Math]::Max(0, $avs.Count - 2 * [Math]::Min(1, $selfTests))
        OtherExc      = $otherExc
        DriverPresents = if ($totals) { ($totals | Measure-Object P -Maximum).Maximum } else { 0 }
        DriverDraws   = if ($totals) { ($totals | Measure-Object D -Maximum).Maximum } else { 0 }
        DriverBlts    = if ($totals) { ($totals | Measure-Object B -Maximum).Maximum } else { 0 }
        DwmSurfaces   = @($lines -match 'kmt: OpenResource 7f[0-9a-f]+ -> ').Count
        DwmUpdates    = @($lines -match 'kmt: dwmapi #101 #').Count
        DriverFails   = @($lines -match 'kmt: driver \w+ -> [89a-f][0-9a-f]{7} \(').Count
        Decoders      = @($lines -match 'kmt: driver CreateDecodeDevice .* -> 00000000').Count
        DecoderFails  = @($lines -match 'kmt: driver CreateDecodeDevice .* -> (?!00000000)').Count
        DecodeFrames  = ($lines | ForEach-Object {
                            if ($_ -match 'DecodeBeginFrame #(\d+)|DestroyDecodeDevice, (\d+) frames') { [int]("$($Matches[1])$($Matches[2])") }
                        } | Measure-Object -Maximum).Maximum
        AppPresents   = $appPresents
        BadPresents   = $badPresents.Count + $notOk
        # The same, not counting S_PRESENT_MODE_CHANGED, for the -modechange cases.
        BadPresentsNotModeChange = @($badPresents | Where-Object { $_ -notmatch ' -> 08760877' }).Count + ($notOk - $modeChanged)
        # And not counting S_PRESENT_OCCLUDED either, for the -fullscreen cases, whose display is taken away.
        BadPresentsNotLoss = @($badPresents | Where-Object { $_ -notmatch ' -> 0876087[78]' }).Count + ($notOk - $modeChanged - $occluded)
        ModeChangedPresents = $modeChanged
        OccludedPresents = $occluded
        Occlusions    = @($lines -match 'kmt: display taken away #').Count
        KernelOccluded = @($lines -match 'D3DKMTPresent #\d+ answered STATUS_GRAPHICS_PRESENT_OCCLUDED').Count
        KernelModeBack = @($lines -match 'answered STATUS_GRAPHICS_PRESENT_MODE_CHANGED').Count
        # The runtime takes the display (exclusive mode) through SetVidPnSourceOwner, a stub logged on first use.
        Exclusive     = @($lines -match 'D3DKMTSetVidPnSourceOwner').Count -gt 0
        NotOk         = $notOk
        Removals      = @($lines -match 'kmt: device removal #').Count
        KernelRemoved = @($lines -match 'answered STATUS_DEVICE_REMOVED').Count
        ModeFails     = @($lines -match 'D3DKMTSetDisplayMode #\d+ on device \w+ answered').Count
        DevicesAfterLoss = $devicesAfterLoss
        ModeChangesStaged = $staged
        DevicesAfterChange = $devicesAfter
        Blocks        = $blocks
    }
}

# Turns a read log into a verdict. $NeedApp: the run went through the proxy, so the application's own present
# results are in the log as well as the driver's. $Dwm: composited, so a frame reaches the driver as a Blt into the
# stand-in DWM's surface rather than as a Present, and the surface must have been opened.
function Judge([string] $C, [string] $Log, $ExitCode, [bool] $NeedApp, [string] $Extra = '', [bool] $Dwm = $false,
               [bool] $Dxva = $false, [bool] $ModeChange = $false, [bool] $NeedReset = $false,
               [bool] $Fullscreen = $false, [bool] $NeedOcclusion = $false, [bool] $Removed = $false,
               [bool] $ModeFail = $false, [bool] $NeedRebuild = $false) {
    $r = Read-W7Log $Log
    if ($Fullscreen) {
        # $Fullscreen: the runtime must have taken the display. S_PRESENT_OCCLUDED and S_PRESENT_MODE_CHANGED are
        # what the application may see while it is away and as it comes back. $NeedOcclusion: the driver goes through
        # the kernel's Present, so the staged loss must have happened.
        if (-not $r.Exclusive) { Fail $C "the runtime never took the display (no SetVidPnSourceOwner); see $Log"; return }
        if ($NeedOcclusion -and ($r.Occlusions -lt 1 -or $r.KernelOccluded -lt 1)) { Fail $C "the display was never taken away (too few driver presents?); see $Log"; return }
        $r.BadPresents = $r.BadPresentsNotLoss
        $Extra = ", exclusive fullscreen" + $(if ($NeedOcclusion) { ", display taken away: $($r.OccludedPresents) presents answered S_PRESENT_OCCLUDED, $($r.ModeChangedPresents) S_PRESENT_MODE_CHANGED on its return" } else { '' }) + $Extra
    }
    if ($ModeFail) {
        # $ModeFail: restoring the mode must have failed. $NeedRebuild: the renderer must have made a new device.
        if ($r.ModeFails -lt 1) { Fail $C "restoring the mode never failed (the display never came back?); see $Log"; return }
        if ($NeedRebuild -and $r.DevicesAfterLoss -lt 1) { Fail $C "the renderer made no new device after restoring the mode failed; see $Log"; return }
        $Extra = ", restoring the mode failed $($r.ModeFails) times, $($r.DevicesAfterLoss) devices made after$Extra"
    }
    if ($Removed) {
        # $Removed: the device must have been removed under the application. What it presents after is expected to
        # fail, so presents are not judged; that the device goes away cleanly is.
        if ($r.Removals -lt 1 -or $r.KernelRemoved -lt 1) { Fail $C "the device was never removed (too few driver presents?); see $Log"; return }
        $r.BadPresents = 0
        $Extra = ", device removed: $($r.NotOk) application presents failed after, $($r.DevicesAfterLoss) devices made after$Extra"
    }
    if ($ModeChange) {
        # $ModeChange: S_PRESENT_MODE_CHANGED is the expected answer once a change is staged, until the application
        # resets; anything else that is not S_OK still fails. $NeedReset: the renderer must have made a new device.
        if ($r.ModeChangesStaged -lt 1) { Fail $C "no mode change was staged (too few driver presents?); see $Log"; return }
        if ($NeedReset -and $r.DevicesAfterChange -lt 1) { Fail $C "the renderer made no new device after the mode change; see $Log"; return }
        $r.BadPresents = $r.BadPresentsNotModeChange
        $Extra = ", $($r.ModeChangesStaged) mode changes staged, $($r.ModeChangedPresents) presents answered S_PRESENT_MODE_CHANGED, $($r.DevicesAfterChange) devices made after$Extra"
    }
    if ($Dxva) {
        # $Dxva: the driver must have made an H.264 decoder, and with the player, decoded frames on it.
        if ($r.Decoders -lt 1) { Fail $C "the driver made no decoder ($($r.DecoderFails) CreateDecodeDevice failed); see $Log"; return }
        if ($NeedApp -and $r.DecodeFrames -lt 1) { Fail $C "a decoder was made but no frame was decoded on it; see $Log"; return }
        if ($r.DriverFails -gt 0) { Fail $C "$($r.DriverFails) driver calls failed (logged as 'kmt: driver ... ->'); see $Log"; return }
        $Extra = ", DXVA2: $($r.Decoders) decoders, $([int]$r.DecodeFrames) frames decoded by the driver$Extra"
    }
    if ($Dwm) {
        if ($r.DwmSurfaces -lt 1) { Fail $C "the stand-in DWM's surface was never opened; see $Log"; return }
        if ($r.DriverFails -gt 0) { Fail $C "$($r.DriverFails) driver calls failed (logged as 'kmt: driver ... ->'); see $Log"; return }
        # Counted as presents from here on: each composited frame is one driver Blt.
        $r.DriverPresents = $r.DriverBlts
        $Extra = ", composited: $($r.DwmUpdates)+ surface updates$Extra"
    }
    if ($r.SelfTests -lt 1 -or $r.SelfTestBad -gt 0) {
        Fail $C "the guard's self-test did not pass, so a quiet run would mean nothing; see $Log"
    } elseif ($ExitCode -ne 0) {
        Fail $C ("exit code {0}; see {1}" -f $ExitCode, $Log)
    } elseif ($r.StaleTouches -gt 0) {
        Fail $C "$($r.StaleTouches) touches of freed guarded memory, first: $($r.FirstStale); see $Log"
    } elseif ($r.ExtraAVs -gt 0 -or $r.OtherExc.Count) {
        Fail $C "$($r.ExtraAVs) access violations beyond the self-test's, $($r.OtherExc.Count) other exceptions; see $Log"
    } elseif ($r.DriverPresents -lt 1) {
        Fail $C "no frame reached the driver ($(if ($Dwm) { 'Blt' } else { 'Present' })); see $Log"
    } elseif ($r.BadPresents -gt 0) {
        Fail $C "$($r.BadPresents) presents did not return S_OK; see $Log"
    } elseif ($NeedApp -and $r.AppPresents -lt 1) {
        Fail $C "the proxy saw no Present from the application; see $Log"
    } else {
        $what = if ($Dwm) { 'blts' } else { 'presents' }
        Pass $C ("exit 0, {0} {4} and {1} draws reached the driver, {2} guarded blocks, none touched after free{3}" -f $r.DriverPresents, $r.DriverDraws, $r.Blocks, $Extra, $what)
    }
}

$envNames = 'W7RT_LOG', 'W7RT_GUARD', 'W7RT_GUARD_MODULES', 'W7RT_UMD', 'W7RT_UMDPRIV', 'W7RT_ESC_0100000F', 'W7RT_REG_DWORD', 'W7RT_STACKS', 'W7RT_DWM', 'W7RT_MODECHANGE', 'W7RT_OCCLUDE', 'W7RT_REMOVE', 'W7RT_MODEFAIL'
function Set-W7Env([hashtable] $Values) {
    foreach ($n in $envNames) { Remove-Item "Env:$n" -ErrorAction SilentlyContinue }
    foreach ($k in $Values.Keys) { Set-Item "Env:$k" $Values[$k] }
}

# The stand-in for the Windows 7 DWM (w7host --dwm), on the case's runtime and driver, unguarded, with its own log.
# Returns the process and the name to put in W7RT_DWM, or $null if it did not come up in 30 s.
function Start-StandInDwm([string] $C, [string] $Umd, [hashtable] $DriverVars) {
    $name = "suite$PID-$(Get-Random)"
    $log = Join-Path $OutDir "$C-dwm.log"
    Remove-Item $log -ErrorAction SilentlyContinue
    Set-W7Env ($DriverVars + @{ W7RT_LOG = $log })
    $p = Start-Process $hostExe -ArgumentList '--dwm', $name, "`"$runtime`"", "`"$Umd`"" -WorkingDirectory $root -NoNewWindow -PassThru
    Set-W7Env @{}
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline -and -not $p.HasExited) {
        if ((Test-Path $log) -and (Select-String -Path $log -Pattern 'stand-in DWM .* serving' -Quiet)) {
            return [pscustomobject]@{ Process = $p; Name = $name }
        }
        Start-Sleep -Milliseconds 300
    }
    if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force }
    $null
}
function Stop-StandInDwm($Dwm) { if ($Dwm -and -not $Dwm.Process.HasExited) { Stop-Process -Id $Dwm.Process.Id -Force } }

# --- w7host ------------------------------------------------------------------

foreach ($c in @($Case | Where-Object { $_ -like 'host-*' })) {
    $nv = $c -like 'host-nvidia301*'
    $composited = $c -like '*-dwm'
    $dxva = $c -like '*-dxva'
    if ($nv -and -not $nvUmd) { Skip $c 'nvd3dumx.dll 301.42 not found (set MPC_TEST_NVUMD)'; continue }
    $log = Join-Path $OutDir "$c.log"
    Remove-Item $log -ErrorAction SilentlyContinue
    $umd = if ($nv) { $nvUmd } else { $nullUmd }
    $driverVars = @{}
    if ($nv) {
        $driverVars.W7RT_UMDPRIV = if ($dxva) { $nvPrivDxva } else { $nvPriv }
        $driverVars.W7RT_ESC_0100000F = if ($dxva) { $nvEscDxva } else { $nvEsc }
    }
    $dwm = $null
    if ($composited) {
        $dwm = Start-StandInDwm $c $umd $driverVars
        if (-not $dwm) { Fail $c "the stand-in DWM did not start; see $OutDir\$c-dwm.log"; continue }
    }
    $fullscreen = $c -like '*-fullscreen'
    $vars = $driverVars + @{ W7RT_LOG = $log }
    if ($dwm) { $vars.W7RT_DWM = $dwm.Name }
    if ($fullscreen) { $vars.W7RT_OCCLUDE = $occludeHost }
    Set-W7Env $vars
    $hostArgs = @('--evrcp', '--guard', '--rounds', $Rounds)
    if ($dxva) { $hostArgs += '--decode' }
    if ($fullscreen) { $hostArgs += '--fullscreen' }
    $hostArgs += "`"$runtime`"", "`"$umd`""
    # Exclusive fullscreen covers the monitor, so it runs on a desktop of its own; w7desk returns the exit code.
    $p = if ($fullscreen) {
        Start-Process $deskExe -ArgumentList (@('--timeout', '110', '--') + "`"$hostExe`"" + $hostArgs) -WorkingDirectory $root -NoNewWindow -PassThru
    } else {
        Start-Process $hostExe -ArgumentList $hostArgs -WorkingDirectory $root -NoNewWindow -PassThru
    }
    $code = if ($p.WaitForExit(120000)) { $p.ExitCode } else { Stop-Process -Id $p.Id -Force; 'hung after 120 s' }
    Set-W7Env @{}
    Stop-StandInDwm $dwm
    Judge $c $log $code $false '' $composited $dxva $false $false $fullscreen ($fullscreen -and $nv)
}

# --- the player --------------------------------------------------------------

$playerCases = @($Case | Where-Object { $_ -like 'player-*' })
if ($playerCases) {
    if (-not $PlayerBinary) {
        $cand = Join-Path $repoRoot 'bin\mpc-hc_x64\mpc-hc64.exe'
        if (Test-Path $cand) { $PlayerBinary = $cand }
    }
    $mpcvr = Find-Mpcvr
    $ffmpeg = Get-Command ffmpeg -ErrorAction SilentlyContinue
    if (-not $PlayerBinary -or -not (Test-Path $PlayerBinary)) {
        foreach ($c in $playerCases) { Skip $c 'no built player (pass -PlayerBinary)' }
        $playerCases = @()
    } elseif (-not $ffmpeg) {
        foreach ($c in $playerCases) { Skip $c 'ffmpeg not on PATH, needed for the clip' }
        $playerCases = @()
    }
}

if ($playerCases) {
    Note Cyan "player: $PlayerBinary"
    # A copy of the player, so the proxy d3d9.dll and the portable ini never land in the build folder.
    $pdir = Join-Path $OutDir 'player'
    if (Test-Path $pdir) { Remove-Item $pdir -Recurse -Force }
    New-Item -ItemType Directory $pdir | Out-Null
    $src = Split-Path $PlayerBinary -Parent
    Copy-Item $PlayerBinary $pdir
    foreach ($f in 'mpciconlib.dll', 'D3DX9_43.dll', 'MediaInfo.dll') { if (Test-Path (Join-Path $src $f)) { Copy-Item (Join-Path $src $f) $pdir } }
    if (Test-Path (Join-Path $src 'LAVFilters64')) { Copy-Item (Join-Path $src 'LAVFilters64') $pdir -Recurse }
    if ($mpcvr) { Copy-Item $mpcvr (Join-Path $pdir 'MPCVR') -Recurse }
    foreach ($f in 'd3d9.dll', 'd3d9w7.dll', 'nullumd.dll') { Copy-Item (Join-Path $shimDir $f) $pdir -Force }
    $exe = Join-Path $pdir (Split-Path $PlayerBinary -Leaf)

    # MPEG-4 part 2 has no DXVA2 profile, so LAV decodes in software and the only D3D9 user is the renderer.
    $clip = Join-Path $OutDir 'clip.mkv'
    if (-not (Test-Path $clip)) {
        & $ffmpeg.Source -hide_banner -loglevel error -y -f lavfi -i 'testsrc2=size=640x360:rate=25' -f lavfi -i 'sine=frequency=440' `
            -t 30 -c:v mpeg4 -q:v 5 -c:a mp2 $clip
        if (-not (Test-Path $clip)) { throw 'ffmpeg did not write the clip' }
    }
    # The -dxva cases need H.264, which the driver decodes (DXVA2 H.264 VLD); 720p, as a typical user file is.
    $h264Clip = Join-Path $OutDir 'clip-h264.mkv'
    if (($playerCases -like '*-dxva') -and -not (Test-Path $h264Clip)) {
        & $ffmpeg.Source -hide_banner -loglevel error -y -f lavfi -i 'testsrc2=size=1280x720:rate=25' -f lavfi -i 'sine=frequency=440' `
            -t 30 -c:v libx264 -profile:v high -pix_fmt yuv420p -preset veryfast -c:a aac $h264Clip
        if (-not (Test-Path $h264Clip)) { throw 'ffmpeg did not write the H.264 clip (it needs libx264)' }
    }

    Add-Type -Namespace W7Suite -Name U -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
public delegate bool EnumProc(IntPtr h, IntPtr l);
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
[DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, System.Text.StringBuilder s, int n);
[DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, System.Text.StringBuilder s, int n);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
[DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
[DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr OpenDesktop(string name, uint flags, bool inherit, uint access);
[DllImport("user32.dll")] public static extern bool EnumDesktopWindows(IntPtr desk, EnumProc cb, IntPtr l);
[DllImport("user32.dll")] public static extern bool CloseDesktop(IntPtr desk);
'@ -ErrorAction SilentlyContinue

    # The visible top-level windows of one process, as (handle, class, title), on $script:desk when a -fullscreen
    # case has put the player on a desktop of its own (EnumWindows sees only this one).
    $script:desk = [IntPtr]::Zero
    function Get-ProcWindows([int] $procId) {
        $script:wins = [System.Collections.Generic.List[object]]::new()
        $script:want = $procId
        $cb = [W7Suite.U+EnumProc] {
            param($h, $l)
            $wpid = 0; [void][W7Suite.U]::GetWindowThreadProcessId($h, [ref]$wpid)
            if ($wpid -eq $script:want -and [W7Suite.U]::IsWindowVisible($h)) {
                $sb = New-Object System.Text.StringBuilder 256
                [void][W7Suite.U]::GetClassName($h, $sb, 256); $cls = $sb.ToString()
                [void]$sb.Clear(); [void][W7Suite.U]::GetWindowText($h, $sb, 256)
                $script:wins.Add([pscustomobject]@{ H = $h; Class = $cls; Title = $sb.ToString() })
            }
            $true
        }
        if ($script:desk -ne [IntPtr]::Zero) { [void][W7Suite.U]::EnumDesktopWindows($script:desk, $cb, [IntPtr]::Zero) }
        else { [void][W7Suite.U]::EnumWindows($cb, [IntPtr]::Zero) }
        $script:wins
    }

    foreach ($c in $playerCases) {
        $nv = $c -like '*-nvidia301*'
        $composited = $c -like '*-dwm'
        $dxva = $c -like '*-dxva'
        $vr = if ($c -like 'player-mpcvr-*') { 14 } else { 11 }
        if ($nv -and -not $nvUmd) { Skip $c 'nvd3dumx.dll 301.42 not found (set MPC_TEST_NVUMD)'; continue }
        if ($vr -eq 14 -and -not $mpcvr) { Skip $c 'MpcVideoRenderer64.ax not found (set MPC_TEST_MPCVR)'; continue }

        # A current LastGPUCheck stops CAppSettings replacing DSVidRen with its own pick on a fresh ini. The -dxva
        # cases set the internal LAV Video to DXVA2 native (HWAccel 4), decoding into the renderer's D3D9 device.
        $hours = [int]([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalHours
        $ini = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nDSVidRen=$vr`r`nLastGPUCheck=$hours`r`nSettingsVersion=10`r`nLoopNum=1`r`nLoop=0`r`n"
        if ($dxva) { $ini += "[Internal Filters\LAVVideo\HWAccel]`r`nHWAccel=4`r`nh264=1`r`n" }
        [IO.File]::WriteAllText(([IO.Path]::ChangeExtension($exe, '.ini')), $ini, [Text.Encoding]::Unicode)
        $caseClip = if ($dxva) { $h264Clip } else { $clip }

        $log = Join-Path $OutDir "$c.log"
        Remove-Item $log -ErrorAction SilentlyContinue
        $driverVars = @{}
        if ($nv) {
            $driverVars.W7RT_UMDPRIV = if ($dxva) { $nvPrivDxva } else { $nvPriv }
            $driverVars.W7RT_ESC_0100000F = if ($dxva) { $nvEscDxva } else { $nvEsc }
        }
        $dwm = $null
        if ($composited) {
            $dwm = Start-StandInDwm $c $(if ($nv) { $nvUmd } else { $nullUmd }) $driverVars
            if (-not $dwm) { Fail $c "the stand-in DWM did not start; see $OutDir\$c-dwm.log"; continue }
        }
        $guarded = 'exe;MpcVideoRenderer;evr;dxva2'
        if ($dxva) { $guarded += ';LAVVideo' }   # its DXVA2 decoder holds the surfaces and buffers the driver uses
        $vars = $driverVars + @{ W7RT_LOG = $log; W7RT_GUARD = '1'; W7RT_GUARD_MODULES = $guarded }
        if ($nv) { $vars.W7RT_UMD = $nvUmd }
        if ($dwm) { $vars.W7RT_DWM = $dwm.Name }
        # MPCVR keeps UseD3D11 in HKCU, which other players on this desktop share; the proxy answers MPCVR's read
        # of it inside the process instead.
        if ($vr -eq 14) { $vars.W7RT_REG_DWORD = 'UseD3D11=0' }
        $modeChange = $c -like '*-modechange'
        if ($modeChange) { $vars.W7RT_MODECHANGE = $modeChangeAt }
        $fullscreen = $c -like '*-fullscreen*'
        $removed = $c -like '*-removed'
        $modeFail = $c -like '*-modefail'
        if ($fullscreen) {
            if (-not $removed) { $vars.W7RT_OCCLUDE = $occludePlayer }
            # MPCVR takes exclusive mode itself once the player is fullscreen, when its own setting says so.
            if ($vr -eq 14) { $vars.W7RT_REG_DWORD += ';ExclusiveFullscreen=1' }
        }
        if ($removed) { $vars.W7RT_REMOVE = $removeAt }
        if ($modeFail) { $vars.W7RT_MODEFAIL = $modeFailCount }
        Set-W7Env $vars
        $playerArgs = @('/new', '/nocrashreporter', "`"$caseClip`"")
        $deskProc = $null
        if ($fullscreen) {
            # Started in D3D fullscreen, on a desktop of its own so the exclusive window covers nothing anyone sees.
            # w7desk waits for the player, returns its exit code and names its pid on stderr.
            $deskName = "w7suite-$PID-$(Get-Random)"
            $deskErr = Join-Path $OutDir "$c-w7desk.txt"
            Remove-Item $deskErr -ErrorAction SilentlyContinue
            $deskProc = Start-Process $deskExe -PassThru -NoNewWindow -RedirectStandardError $deskErr `
                -ArgumentList (@('--desktop', $deskName, '--timeout', '200', '--', "`"$exe`"", '/d3dfs', '/fullscreen') + $playerArgs)
            $p = $null
            $ready = (Get-Date).AddSeconds(30)
            while (-not $p -and (Get-Date) -lt $ready -and -not $deskProc.HasExited) {
                Start-Sleep -Milliseconds 200
                $m = if (Test-Path $deskErr) { Select-String -Path $deskErr -Pattern 'pid (\d+) on desktop' } else { $null }
                if ($m) { $p = Get-Process -Id ([int]$m.Matches[0].Groups[1].Value) -ErrorAction SilentlyContinue }
            }
            Set-W7Env @{}
            if (-not $p) { Fail $c "w7desk did not start the player; see $deskErr"; continue }
            $script:desk = [W7Suite.U]::OpenDesktop($deskName, 0, $false, 0x0040)   # DESKTOP_ENUMERATE
        } else {
            $p = Start-Process $exe -ArgumentList $playerArgs -PassThru
            Set-W7Env @{}
        }

        $frame = [IntPtr]::Zero
        $deadline = (Get-Date).AddSeconds(60)
        while ($frame -eq [IntPtr]::Zero -and (Get-Date) -lt $deadline -and -not $p.HasExited) {
            Start-Sleep -Milliseconds 500
            $main = Get-ProcWindows $p.Id | Where-Object Class -eq 'MediaPlayerClassicW' | Select-Object -First 1
            if ($main) { $frame = $main.H }
        }
        $dialogs = @()
        if ($frame -ne [IntPtr]::Zero) {
            Start-Sleep -Seconds $PlaySeconds
            if (-not $p.HasExited) {
                $dialogs = @(Get-ProcWindows $p.Id | Where-Object Class -ne 'MediaPlayerClassicW' |
                             Where-Object { $_.Title -and $_.Title -ne 'MPC-HC D3D Fullscreen' })
                [void][W7Suite.U]::PostMessage($frame, 0x0111, [IntPtr]888, [IntPtr]::Zero)   # ID_PLAY_PAUSE
                Start-Sleep -Seconds $PauseSeconds
            }
            if (-not $p.HasExited) { [void][W7Suite.U]::PostMessage($frame, 0x0112, [IntPtr]0xF060, [IntPtr]::Zero) }   # SC_CLOSE
        }
        if ($deskProc) {
            # Not this process's child, so its exit code comes from w7desk.
            $code = if ($deskProc.WaitForExit(60000)) { $deskProc.ExitCode } else { Stop-Process -Id $p.Id -Force; [void]$deskProc.WaitForExit(15000); 'hung after close' }
            [void][W7Suite.U]::CloseDesktop($script:desk); $script:desk = [IntPtr]::Zero
        } else {
            $code = if ($p.WaitForExit(60000)) { $p.ExitCode } else { Stop-Process -Id $p.Id -Force; 'hung after close' }
        }
        Stop-StandInDwm $dwm

        if ($frame -eq [IntPtr]::Zero) {
            Fail $c ("the player window never appeared (exit {0}); see {1}" -f $code, $log)
        } elseif ($dialogs) {
            Fail $c ("a window other than the player's was up during playback: {0}" -f (($dialogs | ForEach-Object { "$($_.Class) '$($_.Title)'" }) -join '; '))
        } else {
            # The proxy logs present #1 and every 100th, so this is a lower bound.
            $app = (Read-W7Log $log).AppPresents
            # EVR-CP resets on S_PRESENT_MODE_CHANGED (DX9AllocatorPresenter.cpp, Paint); MPCVR 0.11.2 in D3D9 mode
            # does not, and goes on presenting, so for it the case checks only that nothing else goes wrong.
            $what = if ($removed) { '' } elseif ($modeChange -or $fullscreen) { ", every other application present S_OK" } else { ", every application present S_OK (at least $app)" }
            Judge $c $log $code $true $what $composited $dxva $modeChange ($modeChange -and $vr -eq 11) $fullscreen ($fullscreen -and $nv -and -not $removed) `
                $removed $modeFail ($modeFail -and $vr -eq 11)
        }
    }
}

[pscustomobject]@{ Suite = 'win7-d3d9'; Passed = $passed; Failed = $failed; Skipped = $skipped; Notes = $notes }
