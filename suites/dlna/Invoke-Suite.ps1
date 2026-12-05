<#
.SYNOPSIS
    The dlna suite: MPC-HC's DLNA cast sender against the dlna-mock renderer,
    one renderer failure at a time, asserted from the renderer's own log.

.DESCRIPTION
    Each case starts tests\dlna-mock\mock_dlna.py with one failure switch,
    starts a private copy of the player with a portable ini (DebugLogMask=32
    for casting.log) and `/castto <mock name>`, waits for the session to end,
    and judges two records the cases do not share with the player's belief:
    the mock's JSON-lines log of every SSDP search, HTTP request, SOAP action,
    state change and media fetch, and casting.log. The cast window's status
    line is read as well, since that is what the user is told.

    Cases:

      device-vanishes        --vanish-after 10 (refuse): the renderer's port
                             closes 10 s into playback. The session must end
                             as Lost within 25 s ("the device is gone"),
                             with "The cast device is no longer reachable",
                             one SetAVTransportURI and no transcode. Before
                             the fix for clsid2/mpc-hc#4133 a failure of any
                             kind was retried once re-encoded.

      device-vanishes-blackhole  The same with --vanish-mode blackhole:
                             connections are accepted and never answered, a
                             TV whose network dropped.

      standby                --standby-after 15: the renderer keeps answering
                             PLAYING with a frozen clock and stops fetching,
                             as a Sony Bravia in network standby does (#4133).
                             The session must end as Lost ("so the device is
                             taken for gone") on the 30 s no-fetch rule; the
                             clip is large enough that the mock has not
                             fetched all of it.

      standby-reports-stopped  --standby-state STOPPED: the same standby, but
                             the renderer says STOPPED. That is the end of
                             the media to a sender, so the session must end
                             as Ended, not Lost, and not be retried.

      end-hold               --hold-at-end: at the end of a short clip the
                             renderer holds the last frame and goes on
                             saying PLAYING. The session must end as Ended
                             ("so the media is taken to have ended"), not as
                             a lost device. The mock has fetched the whole
                             file by then, so the 60 s rule decides.

      refuse-uri             --refuse-uri (714): the renderer refuses the
                             file. That is a refusal, not a lost device: the
                             sender must retry once with the audio
                             re-encoded (a second SetAVTransportURI after a
                             transcode) and then give up with "Casting
                             failed", not retry again.

      normal-playback        No switch: a 30 s clip plays to the end. Pause,
                             play, a seek to 20 s and volume 30 are driven
                             from the cast window with window messages and
                             must reach the mock; the session must end as
                             Ended with the mock having fetched the media.

    No rig: NeedsRig = $false. Runs on the machine it is started on. The mock
    has to be on an address the player's discovery uses, which skips loopback,
    so it binds to this machine's own LAN address (-Address, or DlnaMockAddress
    in testbed.config.psd1, or the address of the interface with the default
    route). It answers only searches and requests from this machine, so other
    hosts on the LAN never see it.

    Casting needs MediaInfo.dll beside the player: -MediaInfo, MPC_TEST_MEDIAINFO
    or DlnaMediaInfo in testbed.config.psd1 point at one when the build has none.
#>
[CmdletBinding()]
param(
    [switch] $Probe,
    [string] $VMName = '',
    [string] $OutDir = (Join-Path $PSScriptRoot 'results'),
    [string] $PlayerBinary,
    [string[]] $Case,
    [string] $Address,
    [int] $MockPort = 49377,
    [string] $MockName = 'MpcTestRenderer',
    [string] $MediaInfo
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$description = 'DLNA cast sender against the dlna-mock renderer: lost device, standby, end hold, refusal, normal play; no rig'
$testsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$repoRoot = Split-Path $testsRoot -Parent
$mockScript = Join-Path $testsRoot 'dlna-mock\mock_dlna.py'

if (-not $PlayerBinary) {
    $cand = Join-Path $repoRoot 'bin\mpc-hc_x64\mpc-hc64.exe'
    if (Test-Path $cand) { $PlayerBinary = $cand }
}

function Find-Config {
    $dir = $testsRoot
    while ($dir) {
        $cand = Join-Path $dir 'testbed.config.psd1'
        if (Test-Path $cand) { return Import-PowerShellDataFile $cand }
        $dir = Split-Path $dir -Parent
    }
    @{}
}
$cfg = Find-Config

function Find-Python {
    # The launcher first, since a bare python may be an old one; the mock wants 3.8 or later.
    if (Get-Command py -ErrorAction SilentlyContinue) {
        & py -3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' 2>$null
        if ($LASTEXITCODE -eq 0) { return @('py', '-3') }
    }
    if (Get-Command python -ErrorAction SilentlyContinue) {
        & python -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' 2>$null
        if ($LASTEXITCODE -eq 0) { return @('python') }
    }
    $null
}

function Find-MediaInfo {
    $cands = @()
    if ($MediaInfo) { $cands += $MediaInfo }
    if ($PlayerBinary) { $cands += (Join-Path (Split-Path $PlayerBinary -Parent) 'MediaInfo.dll') }
    if ($env:MPC_TEST_MEDIAINFO) { $cands += $env:MPC_TEST_MEDIAINFO }
    if ($cfg.ContainsKey('DlnaMediaInfo')) { $cands += $cfg.DlnaMediaInfo }
    $cands | Where-Object { $_ -and (Test-Path $_) } | Select-Object -First 1
}

function Find-MockAddress {
    if ($Address) { return $Address }
    if ($cfg.ContainsKey('DlnaMockAddress')) { return $cfg.DlnaMockAddress }
    # The interface with the default route: discovery multicasts on every interface, and this is the one a
    # real renderer would be on. Loopback and link-local are never searched.
    $conf = Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.IPv4DefaultGateway -and $_.IPv4Address } | Select-Object -First 1
    if ($conf) { return @($conf.IPv4Address)[0].IPAddress }
    $any = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.AddressState -eq 'Preferred' -and $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
        Select-Object -First 1
    if ($any) { return $any.IPAddress }
    $null
}

$python = Find-Python
$mediaInfoDll = Find-MediaInfo
$mockAddress = Find-MockAddress

if ($Probe) {
    $ready = $true; $reason = ''
    if (-not $PlayerBinary -or -not (Test-Path $PlayerBinary)) { $ready = $false; $reason = 'no player binary (bin\mpc-hc_x64\mpc-hc64.exe or -PlayerBinary)' }
    elseif (-not $python) { $ready = $false; $reason = 'no Python 3.8 or later (py -3 or python) for the mock' }
    elseif (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) { $ready = $false; $reason = 'ffmpeg not on PATH (the clips are generated)' }
    elseif (-not $mediaInfoDll) { $ready = $false; $reason = 'no MediaInfo.dll beside the player (-MediaInfo, MPC_TEST_MEDIAINFO or DlnaMediaInfo); casting needs it' }
    elseif (-not $mockAddress) { $ready = $false; $reason = 'no non-loopback IPv4 address to put the mock on (-Address)' }
    return [pscustomobject]@{ Suite = 'dlna'; Description = $description; Ready = $ready; Reason = $reason; NeedsRig = $false }
}

if (-not $PlayerBinary -or -not (Test-Path $PlayerBinary)) { throw 'no player binary' }
if (-not $python) { throw 'no Python 3.8 or later for the mock' }
if (-not $mediaInfoDll) { throw 'no MediaInfo.dll (-MediaInfo)' }
if (-not $mockAddress) { throw 'no address for the mock (-Address)' }

New-Item -ItemType Directory -Force $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
$passed = 0; $failed = 0; $skipped = 0
$notes = [System.Collections.Generic.List[string]]::new()
function Note { param([string] $Colour, [string] $Text) $notes.Add($Text); Write-Host "  $Text" -ForegroundColor $Colour }
function Report {
    param([string] $Name, [string[]] $Problems)
    if ($Problems.Count) { $script:failed++; Note Red "FAIL $Name`: $($Problems -join '; ')" }
    else { $script:passed++; Note Green "PASS $Name" }
}

# --- media ---------------------------------------------------------------------------
#
# H.264 + AAC in MP4 (moov first), about 0.95 Mbit/s: long120 is 14 MB, so 15 s into it a renderer that reads
# ten seconds ahead has fetched a fifth of it, and the standby case is judged on the no-fetch rule.

#
# Each clip is alone in its own folder: the cast window's auto-next (on by default) steps to the next file in
# the folder when one ends, and a case that ends must end there.

$media = Join-Path $PSScriptRoot 'media'
$clips = @{ long120 = 120; normal30 = 30; short20 = 20 }
foreach ($clip in $clips.Keys) {
    New-Item -ItemType Directory -Force (Join-Path $media $clip) | Out-Null
    $path = Join-Path $media "$clip\$clip.mp4"
    if (Test-Path $path) { continue }
    & ffmpeg -y -v error -f lavfi -i "testsrc2=size=640x360:rate=25" -f lavfi -i "sine=frequency=1000:sample_rate=48000" `
        -t $clips[$clip] -c:v libx264 -preset veryfast -b:v 800k -maxrate 800k -bufsize 1600k -pix_fmt yuv420p `
        -c:a aac -b:a 128k -ac 2 -movflags +faststart $path
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $path)) { throw "ffmpeg could not make $path" }
}

# --- the player ----------------------------------------------------------------------
#
# A private copy with a portable ini beside it, so the machine's own settings and saved cast devices are
# untouched and casting.log is written beside the exe. LAVFilters64 goes along for the refusal case's
# re-encode, MediaInfo.dll because casting refuses to start without it.

$playerDir = Join-Path $OutDir 'player'
$srcDir = Split-Path (Resolve-Path $PlayerBinary).Path -Parent
New-Item -ItemType Directory -Force $playerDir | Out-Null
Copy-Item (Resolve-Path $PlayerBinary).Path (Join-Path $playerDir 'mpc-hc64.exe') -Force
foreach ($f in 'mpciconlib.dll', 'D3DX9_43.dll') { if (Test-Path (Join-Path $srcDir $f)) { Copy-Item (Join-Path $srcDir $f) $playerDir -Force } }
if (Test-Path (Join-Path $srcDir 'LAVFilters64')) { Copy-Item (Join-Path $srcDir 'LAVFilters64') $playerDir -Recurse -Force }
Copy-Item $mediaInfoDll (Join-Path $playerDir 'MediaInfo.dll') -Force
$exe = Join-Path $playerDir 'mpc-hc64.exe'
$castingLog = Join-Path $playerDir 'casting.log'
$version = (Get-Item $exe).VersionInfo.ProductVersion
Note Gray "player: $version from $PlayerBinary; mock: $MockName at ${mockAddress}:$MockPort"

# --- window plumbing -----------------------------------------------------------------

if (-not ('MpcDlna.W' -as [type])) {
    Add-Type -TypeDefinition @'
using System; using System.Text; using System.Collections.Generic; using System.Runtime.InteropServices;
namespace MpcDlna {
public static class W {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc p, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr h, EnumProc p, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetParent(IntPtr h);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, IntPtr l, uint f, uint t, out IntPtr r);
  [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "SendMessageTimeoutW")] static extern IntPtr SendMessageTimeoutText(IntPtr h, uint m, IntPtr w, StringBuilder l, uint f, uint t, out IntPtr r);
  public static List<IntPtr> TopWindows(uint pid) { var r = new List<IntPtr>(); EnumWindows((h,l)=>{ uint p; GetWindowThreadProcessId(h, out p); if (p==pid) r.Add(h); return true; }, IntPtr.Zero); return r; }
  public static List<IntPtr> Children(IntPtr h) { var r = new List<IntPtr>(); EnumChildWindows(h, (c,l)=>{ r.Add(c); return true; }, IntPtr.Zero); return r; }
  public static string Cls(IntPtr h) { var s = new StringBuilder(256); GetClassName(h, s, 256); return s.ToString(); }
  // WM_GETTEXT is marshalled across processes; GetWindowText reads a cache that is often empty for another's controls.
  public static string TextWithin(IntPtr h, uint ms) { var s = new StringBuilder(1024); IntPtr r; return SendMessageTimeoutText(h, 0x000D, (IntPtr)1024, s, 2, ms, out r) == IntPtr.Zero ? null : s.ToString(); }
  public static bool Send(IntPtr h, uint m, IntPtr w, IntPtr l, uint ms) { IntPtr r; return SendMessageTimeout(h, m, w, l, 2, ms, out r) != IntPtr.Zero; }
}
}
'@
}
$W = [MpcDlna.W]

# Cast window (IDD_CAST_SESSION) control ids, src\mpc-hc\resource.h.
$IDC_CASTSESS_SEEK = 22123; $IDC_CASTSESS_STATUS = 22125; $IDC_CASTSESS_PLAYPAUSE = 22126; $IDC_CASTSESS_VOLUME = 22129
$WM_CLOSE = 0x10; $WM_COMMAND = 0x111; $WM_HSCROLL = 0x114; $TBM_SETPOS = 0x405; $TB_THUMBPOSITION = 4

function Find-CastControl {
    # The control with this id in any window of the player's process: the cast window is the parent of it.
    param([uint32] $ProcessId, [int] $Id)
    foreach ($top in $W::TopWindows($ProcessId)) {
        foreach ($c in $W::Children($top)) { if ($W::GetDlgCtrlID($c) -eq $Id) { return $c } }
    }
    [IntPtr]::Zero
}

function Invoke-CastAction {
    # One step on the cast window the way the user's click lands: a BN_CLICKED from the button, or a trackbar
    # position followed by the WM_HSCROLL it sends its parent when the thumb is let go.
    param([uint32] $ProcessId, [hashtable] $Step)
    switch ($Step.Do) {
        'playpause' {
            $b = Find-CastControl $ProcessId $IDC_CASTSESS_PLAYPAUSE
            if ($b -eq [IntPtr]::Zero) { return 'no cast window' }
            [void] $W::PostMessage($W::GetParent($b), $WM_COMMAND, [IntPtr]$IDC_CASTSESS_PLAYPAUSE, $b)
        }
        { $_ -in 'seek', 'volume' } {
            $id = if ($Step.Do -eq 'seek') { $IDC_CASTSESS_SEEK } else { $IDC_CASTSESS_VOLUME }
            $t = Find-CastControl $ProcessId $id
            if ($t -eq [IntPtr]::Zero) { return 'no cast window' }
            [void] $W::Send($t, $TBM_SETPOS, [IntPtr]1, [IntPtr][int]$Step.Value, 3000)
            [void] $W::Send($W::GetParent($t), $WM_HSCROLL, [IntPtr]($TB_THUMBPOSITION -bor ([int]$Step.Value -shl 16)), $t, 3000)
        }
    }
    $null
}

# --- the records ---------------------------------------------------------------------

function Read-Shared {
    # The player holds casting.log open for writing; read it without disturbing that.
    param([string] $Path)
    if (-not (Test-Path $Path)) { return '' }
    $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
    try { (New-Object IO.StreamReader($fs, [Text.Encoding]::UTF8)).ReadToEnd() } finally { $fs.Dispose() }
}

function Read-CastingLog {
    # casting.log lines as { Time; Text }, the time taken as today's.
    param([string] $Text)
    $day = (Get-Date).Date
    foreach ($line in ($Text -split "`r?`n")) {
        if ($line -match '^(\d\d):(\d\d):(\d\d)\.(\d{3}): (.*)$') {
            [pscustomobject]@{ Time = $day.AddHours([int]$Matches[1]).AddMinutes([int]$Matches[2]).AddSeconds([int]$Matches[3]).AddMilliseconds([int]$Matches[4]); Text = $Matches[5] }
        }
    }
}

function Read-MockLog {
    param([string] $Path)
    if (-not (Test-Path $Path)) { return }
    (Read-Shared $Path) -split "`r?`n" | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json }
}

# Callers wrap these in @(): strict mode has no .Count on a lone result or on none.
function Get-Soap { param($Events, [string] $Action) @($Events | Where-Object { $_.ev -eq 'soap' -and $_.action -eq $Action }) }
function Get-Lines { param($Lines, [string] $Pattern) @($Lines | Where-Object { $_.Text -match $Pattern }) }

# --- one case ------------------------------------------------------------------------

function Invoke-DlnaCase {
    param(
        [string] $Name,
        [string] $Clip,
        [string[]] $MockArgs = @(),
        [string] $DonePattern,         # casting.log regex that says the session is over
        [int] $DoneCount = 1,          # ... seen this many times
        [int] $GraceSec = 5,           # kept running after that, for anything that should not follow
        [int] $MaxSec = 120,           # from the player's start
        [hashtable[]] $Actions = @()   # @{ At = <s after the mock first reports PLAYING>; Do = playpause|seek|volume; Value }
    )
    $dir = Join-Path $OutDir $Name
    if (Test-Path $dir) { Get-ChildItem $dir -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
    New-Item -ItemType Directory -Force $dir | Out-Null
    $mockLog = Join-Path $dir 'mock.jsonl'

    # A fresh portable profile: nothing saved from the last case, the device found by discovery only.
    Remove-Item $castingLog -ErrorAction SilentlyContinue
    Get-ChildItem $playerDir -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
    [IO.File]::WriteAllText((Join-Path $playerDir 'mpc-hc64.ini'),
        "[Settings]`r`nUpdaterAutoCheck=0`r`nDebugLogMask=32`r`nEnableCasting=1`r`nKeepHistory=0`r`nRememberFilePos=0`r`nAllowMultipleInstances=1`r`nShowOSD=0`r`n",
        [Text.Encoding]::Unicode)

    $runSecs = $MaxSec + $GraceSec + 30
    $mockArgList = @($python | Select-Object -Skip 1) + @('-u', "`"$mockScript`"", '--bind', $mockAddress, '--port', $MockPort,
        '--name', $MockName, '--run-secs', $runSecs, '--log', "`"$mockLog`"") + $MockArgs
    $mock = Start-Process -FilePath $python[0] -ArgumentList $mockArgList -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput (Join-Path $dir 'mock.out.txt') -RedirectStandardError (Join-Path $dir 'mock.err.txt')
    $player = $null
    $status = $null
    $actionErrors = @()
    $timedOut = $false
    try {
        $deadline = (Get-Date).AddSeconds(10)
        while (-not @(Read-MockLog $mockLog | Where-Object ev -eq 'up').Count) {
            if ($mock.HasExited -or (Get-Date) -gt $deadline) {
                throw "the mock did not come up: $((Get-Content (Join-Path $dir 'mock.out.txt'), (Join-Path $dir 'mock.err.txt') -ErrorAction SilentlyContinue) -join ' | ')"
            }
            Start-Sleep -Milliseconds 200
        }

        $clipPath = Join-Path $media "$Clip\$Clip.mp4"
        $player = Start-Process -FilePath $exe -ArgumentList '/new', "`"$clipPath`"", '/castto', $MockName -PassThru
        $started = Get-Date
        $pending = [System.Collections.Generic.List[hashtable]]::new()
        foreach ($a in $Actions) { $pending.Add($a) }
        $doneAt = $null
        while ($true) {
            Start-Sleep -Milliseconds 500
            if ($player.HasExited) { break }
            $now = Get-Date
            if ($pending.Count) {
                $firstPlay = Read-MockLog $mockLog | Where-Object { $_.ev -eq 'state' -and $_.new -eq 'PLAYING' } | Select-Object -First 1
                if ($firstPlay) {
                    $t0 = [datetime]$firstPlay.t
                    foreach ($a in @($pending)) {
                        if ($now -ge $t0.AddSeconds($a.At)) {
                            $err = Invoke-CastAction ([uint32]$player.Id) $a
                            if ($err) { $actionErrors += "$($a.Do) at $($a.At) s: $err" }
                            [void] $pending.Remove($a)
                        }
                    }
                }
            }
            if (-not $doneAt) {
                $hits = ([regex]::Matches((Read-Shared $castingLog), $DonePattern)).Count
                if ($hits -ge $DoneCount) { $doneAt = $now }
            }
            if ($doneAt -and $now -ge $doneAt.AddSeconds($GraceSec)) { break }
            if ($now -ge $started.AddSeconds($MaxSec)) { $timedOut = -not $doneAt; break }
        }

        if (-not $player.HasExited) {
            $s = Find-CastControl ([uint32]$player.Id) $IDC_CASTSESS_STATUS
            if ($s -ne [IntPtr]::Zero) { $status = $W::TextWithin($s, 3000) }
            # WM_CLOSE to the main frame and a wait: a forced kill loses the end of the log.
            $main = $W::TopWindows([uint32]$player.Id) | Where-Object { $W::Cls($_) -eq 'MediaPlayerClassicW' } | Select-Object -First 1
            if ($main) { [void] $W::PostMessage($main, $WM_CLOSE, [IntPtr]::Zero, [IntPtr]::Zero) }
            if (-not $player.WaitForExit(20000)) { Stop-Process -Id $player.Id -Force; $actionErrors += 'the player did not close on WM_CLOSE within 20 s' }
        }
    } finally {
        if ($player -and -not $player.HasExited) { Stop-Process -Id $player.Id -Force -ErrorAction SilentlyContinue }
        if (-not $mock.HasExited) { Stop-Process -Id $mock.Id -Force -ErrorAction SilentlyContinue }
    }
    if (Test-Path $castingLog) { Copy-Item $castingLog (Join-Path $dir 'casting.log') -Force }

    $events = @(Read-MockLog $mockLog)
    $lines = @(Read-CastingLog (Read-Shared (Join-Path $dir 'casting.log')))
    [pscustomobject]@{
        Events   = $events
        Lines    = $lines
        Status   = $status
        TimedOut = $timedOut
        Problems = $actionErrors
        Uris     = @(Get-Soap $events 'SetAVTransportURI')
    }
}

function Test-Common {
    # What every case needs before its own question means anything: the mock was found and handed the file.
    param($Run)
    $p = @()
    if (-not @($Run.Events | Where-Object { $_.ev -eq 'ssdp-search' -and $_.answered }).Count) { $p += 'the player never searched for the mock (no answered M-SEARCH)' }
    if (-not $Run.Uris.Count) { $p += 'no SetAVTransportURI reached the mock' }
    $p + @($Run.Problems)
}

$cases = @('device-vanishes', 'device-vanishes-blackhole', 'standby', 'standby-reports-stopped', 'end-hold', 'refuse-uri', 'normal-playback')
if ($Case) { $cases = $cases | Where-Object { $n = $_; $Case | Where-Object { $n -like $_ } } }

# --- device-vanishes, device-vanishes-blackhole -------------------------------------
#
# The renderer drops off the network 10 s into playback. Three missed polls make it Lost, and a Lost session
# ends where it got to: no second SetAVTransportURI and no transcode (the unfixed retry re-encoded the file for
# a device that was not there; with the device gone that retry never reaches the mock, so casting.log is the
# record of it), the status says the device is no longer reachable, and it happens within 25 s.

foreach ($mode in 'refuse', 'blackhole') {
    $name = if ($mode -eq 'refuse') { 'device-vanishes' } else { 'device-vanishes-blackhole' }
    if ($cases -notcontains $name) { continue }
    $run = Invoke-DlnaCase -Name $name -Clip 'long120' -MockArgs '--vanish-after', '10', '--vanish-mode', $mode `
        -DonePattern 'dlna: state -> Failed' -GraceSec 10 -MaxSec 90
    $p = @(Test-Common $run)
    $vanish = @($run.Events | Where-Object ev -eq 'vanish')
    $failLine = @(Get-Lines $run.Lines 'dlna: the session failed')
    if (-not $vanish.Count) { $p += 'the mock never vanished (no PLAYING?)' }
    elseif ($run.TimedOut -or -not $failLine.Count) { $p += 'the session never failed after the device vanished' }
    else {
        $after = ($failLine[0].Time - [datetime]$vanish[0].t).TotalSeconds
        Note Gray ("{0}: vanished, session failed {1:N1} s later: {2}" -f $name, $after, $failLine[0].Text)
        if ($after -gt 25) { $p += ('the session took {0:N1} s to fail after the device vanished, expected 25 s at most' -f $after) }
        if ($failLine[0].Text -notmatch 'the device is gone') { $p += "the failure was not taken for a lost device: $($failLine[0].Text)" }
        if (-not @(Get-Lines $run.Lines 'cast: the device is gone, so the session ends at').Count) { $p += 'no "the device is gone, so the session ends" line' }
        $xcode = @(Get-Lines $run.Lines 'transcod')
        if ($xcode.Count) { $p += "the lost device was retried with a transcode: $($xcode[0].Text)" }
        if ($run.Uris.Count -ne 1) { $p += "$($run.Uris.Count) SetAVTransportURI reached the mock, expected 1" }
        if (-not $run.Status -or $run.Status -notmatch 'no longer reachable') { $p += "cast window status is '$($run.Status)', expected 'The cast device is no longer reachable'" }
    }
    Report $name $p
}

# --- standby -------------------------------------------------------------------------
#
# Network standby: PLAYING, a frozen clock and no fetching. After 30 s of both the device is taken for gone.
# long120 has not been fetched whole 15 s in, so the rule that fires is the no-fetch one, and the line says
# "it has fetched nothing in that time"; the 60 s fully-fetched rule would say "it has nothing left to fetch".

if ($cases -contains 'standby') {
    $name = 'standby'
    $run = Invoke-DlnaCase -Name $name -Clip 'long120' -MockArgs '--standby-after', '15' `
        -DonePattern 'dlna: state -> (Failed|Ended)' -GraceSec 8 -MaxSec 110
    $p = @(Test-Common $run)
    $standby = @($run.Events | Where-Object ev -eq 'standby')
    $gone = @(Get-Lines $run.Lines 'so the device is taken for gone')
    if (-not $standby.Count) { $p += 'the mock never went into standby (no PLAYING?)' }
    elseif ($run.TimedOut -or -not $gone.Count) { $p += 'the session never took the standby device for gone' }
    else {
        $after = ($gone[0].Time - [datetime]$standby[0].t).TotalSeconds
        $fetchEnd = @($run.Events | Where-Object { $_.ev -eq 'fetch-end' }) | Select-Object -Last 1
        Note Gray ("{0}: standby at {1:N1} s of media, taken for gone {2:N1} s later: {3}" -f $name, $standby[0].pos, $after, $gone[0].Text)
        if ($fetchEnd) { Note Gray ("{0}: the mock had fetched to byte {1} of {2} when it stopped ({3})" -f $name, $fetchEnd.at, $fetchEnd.total, $fetchEnd.reason) }
        if ($gone[0].Text -notmatch 'it has fetched nothing in that time') { $p += "not the no-fetch rule: $($gone[0].Text)" }
        if ($after -lt 28 -or $after -gt 45) { $p += ('taken for gone {0:N1} s after standby, expected 30 s plus a poll or two' -f $after) }
        if (-not @(Get-Lines $run.Lines 'dlna: the session failed, the device is gone').Count) { $p += 'the failure was not a lost device' }
        if (@(Get-Lines $run.Lines 'transcod').Count) { $p += 'the standby device was retried with a transcode' }
        if ($run.Uris.Count -ne 1) { $p += "$($run.Uris.Count) SetAVTransportURI reached the mock, expected 1" }
        if (-not $run.Status -or $run.Status -notmatch 'no longer reachable') { $p += "cast window status is '$($run.Status)'" }
    }
    Report $name $p
}

# --- standby-reports-stopped ---------------------------------------------------------

if ($cases -contains 'standby-reports-stopped') {
    $name = 'standby-reports-stopped'
    $run = Invoke-DlnaCase -Name $name -Clip 'long120' -MockArgs '--standby-after', '15', '--standby-state', 'STOPPED' `
        -DonePattern 'dlna: state -> (Failed|Ended)' -GraceSec 6 -MaxSec 60
    $p = @(Test-Common $run)
    if (-not @($run.Events | Where-Object ev -eq 'standby').Count) { $p += 'the mock never went into standby' }
    elseif ($run.TimedOut) { $p += 'the session never ended' }
    else {
        if (-not @(Get-Lines $run.Lines 'dlna: state -> Ended').Count) { $p += 'the session did not end as Ended' }
        if (@(Get-Lines $run.Lines 'dlna: state -> Failed').Count) { $p += 'the session failed' }
        if ($run.Uris.Count -ne 1) { $p += "$($run.Uris.Count) SetAVTransportURI reached the mock, expected 1" }
    }
    Report $name $p
}

# --- end-hold ------------------------------------------------------------------------
#
# The renderer holds the last frame and keeps saying PLAYING. The clock stopping at the duration is the end of
# the media, not a lost device. The mock reads the whole short clip long before its end, so the 60 s rule for
# a fully fetched file decides.

if ($cases -contains 'end-hold') {
    $name = 'end-hold'
    $run = Invoke-DlnaCase -Name $name -Clip 'short20' -MockArgs '--hold-at-end' `
        -DonePattern 'dlna: state -> (Failed|Ended)' -GraceSec 5 -MaxSec 130
    $p = @(Test-Common $run)
    $hold = @($run.Events | Where-Object ev -eq 'end-hold')
    $ended = @(Get-Lines $run.Lines 'so the media is taken to have ended')
    if (-not $hold.Count) { $p += 'the mock never reached the end of the media' }
    elseif ($run.TimedOut -or -not $ended.Count) { $p += 'the session never took the held end for the end of the media' }
    else {
        $after = ($ended[0].Time - [datetime]$hold[0].t).TotalSeconds
        Note Gray ("{0}: end held, taken as ended {1:N1} s later: {2}" -f $name, $after, $ended[0].Text)
        if (@(Get-Lines $run.Lines 'taken for gone|the device is gone').Count) { $p += 'the held end was taken for a lost device' }
        if (-not @(Get-Lines $run.Lines 'dlna: state -> Ended').Count) { $p += 'no Ended state' }
        if ($run.Uris.Count -ne 1) { $p += "$($run.Uris.Count) SetAVTransportURI reached the mock, expected 1" }
    }
    Report $name $p
}

# --- refuse-uri ----------------------------------------------------------------------
#
# A refusal is not a lost device: the sender retries once with the audio re-encoded, which is a transcode and
# a second SetAVTransportURI, and gives up when that is refused too.

if ($cases -contains 'refuse-uri') {
    $name = 'refuse-uri'
    $run = Invoke-DlnaCase -Name $name -Clip 'short20' -MockArgs '--refuse-uri' `
        -DonePattern 'dlna: state -> Failed' -DoneCount 2 -GraceSec 8 -MaxSec 90
    $p = @()
    if (-not @($run.Events | Where-Object { $_.ev -eq 'ssdp-search' -and $_.answered }).Count) { $p += 'the player never searched for the mock' }
    $p += @($run.Problems)
    $refused = @($run.Uris | Where-Object { $_.PSObject.Properties['fault'] -and $_.fault -eq 714 })
    Note Gray ("{0}: {1} SetAVTransportURI, {2} refused with 714" -f $name, $run.Uris.Count, $refused.Count)
    if ($run.TimedOut) { $p += 'the session did not fail twice within 90 s' }
    if ($run.Uris.Count -ne 2) { $p += "$($run.Uris.Count) SetAVTransportURI reached the mock, expected 2 (the file, then the re-encoded file)" }
    if (-not @(Get-Lines $run.Lines 'dlna: transcoded the audio to').Count) { $p += 'no transcode before the retry' }
    if (@(Get-Lines $run.Lines 'the device is gone').Count) { $p += 'the refusal was taken for a lost device' }
    if (-not $run.Status -or $run.Status -notmatch '^Casting failed') { $p += "cast window status is '$($run.Status)', expected 'Casting failed (...)'" }
    Report $name $p
}

# --- normal-playback -----------------------------------------------------------------
#
# The control path: pause, play, seek and volume from the cast window must reach the device, and a file that
# plays out ends the session as Ended.

if ($cases -contains 'normal-playback') {
    $name = 'normal-playback'
    $run = Invoke-DlnaCase -Name $name -Clip 'normal30' -DonePattern 'dlna: state -> (Failed|Ended)' -GraceSec 4 -MaxSec 80 `
        -Actions @(@{ At = 4; Do = 'playpause' }, @{ At = 7; Do = 'playpause' }, @{ At = 9; Do = 'seek'; Value = 20 }, @{ At = 11; Do = 'volume'; Value = 30 })
    $p = @(Test-Common $run)
    $seeks = @(Get-Soap $run.Events 'Seek')
    $vol = @(Get-Soap $run.Events 'SetVolume' | Where-Object { $_.args.DesiredVolume -eq '30' })
    $fetched = @($run.Events | Where-Object { $_.ev -eq 'fetch-start' -and $_.status -match ' 20[06] ' })
    Note Gray ("{0}: Pause {1}, Play {2}, Seek {3} ({4}), SetVolume 30 {5}, fetches {6}" -f $name, @(Get-Soap $run.Events 'Pause').Count,
        @(Get-Soap $run.Events 'Play').Count, $seeks.Count, (($seeks | ForEach-Object { "$($_.args.Unit) $($_.args.Target)" }) -join ', '), $vol.Count, $fetched.Count)
    if ($run.TimedOut) { $p += 'the session never ended' }
    if (-not @(Get-Soap $run.Events 'Pause').Count) { $p += 'no Pause reached the mock' }
    if (@(Get-Soap $run.Events 'Play').Count -lt 2) { $p += 'the resume did not reach the mock as a second Play' }
    if (-not @($seeks | Where-Object { $_.status -eq 200 -and $_.args.Target -match '^0+:00:(19|20)$' }).Count) { $p += 'no Seek to 20 s was taken by the mock' }
    if (-not $vol.Count) { $p += 'no SetVolume 30 reached the mock' }
    if (-not $fetched.Count) { $p += 'the mock never fetched the media' }
    if (-not @($run.Events | Where-Object ev -eq 'media-end').Count) { $p += 'the mock never reached the end of the media' }
    if (-not @(Get-Lines $run.Lines 'dlna: state -> Ended').Count) { $p += 'the session did not end as Ended' }
    if (@(Get-Lines $run.Lines 'dlna: state -> Failed').Count) { $p += 'the session failed' }
    Report $name $p
}

[pscustomobject]@{ Suite = 'dlna'; Passed = $passed; Failed = $failed; Skipped = $skipped; Notes = $notes }
