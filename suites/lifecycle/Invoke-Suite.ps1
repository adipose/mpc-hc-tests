<#
.SYNOPSIS
    The lifecycle suite: how the player's frame comes down while a modal it owns is up.

.DESCRIPTION
    An exit requested while the Options dialog was open ran inside the dialog's modal pump. OnClose
    deleted the frame with ShowOptions still on the stack, and ShowOptions returned into freed memory
    (#4257, DrDump 1000443). Whether that crashes depends on the freed memory being reused, about one
    run in twenty here, so the crash is not what is asserted. What is asserted is the order Windows
    reports the windows coming down in, which is the same every run: before the fix the frame is hidden
    while the sheet is still up; after it the sheet is gone before the frame is even hidden.

    Cases (Run-LifecycleCase.guest.ps1 on the target, in the console session, one launch each):

      options-exit-deferred      ID_FILE_EXIT posted with Options up, as the web interface, "exit
                                 after playback" and /close do
      options-sysclose-deferred  WM_SYSCOMMAND SC_CLOSE posted with Options up, as the taskbar does
      options-reentry-single-sheet  ID_VIEW_OPTIONS posted again with Options up, as a global
                                 hotkey, a remote or the web interface can: still one sheet, and
                                 the same one (#4257, DrDump 147417607)
      options-reset-relaunches   Reset settings from Options > Miscellaneous: the player exits, one
                                 new instance comes up, and the settings are gone. A guard, passing
                                 on builds before and after the fix alike
      update-dialog-exit         Help > Check for updates, then ID_FILE_EXIT with the dialog up: the
                                 dialog is on the frame's thread, the frame stays usable, exit is 0
                                 (#4257, DrDump 1082769)
      update-dialog-centered     Help > Check for updates: the dialog opens centred on the frame
                                 (#4400)
      firstrun-prompt-*          the frame closed (SC_CLOSE or ID_FILE_EXIT) with the first-run update
                                 prompt up, classic and themed: exit is 0. Runs under page heap so the
                                 unfixed write into the deleted frame faults every time (#4257,
                                 DrDump 147447113)
      libass-keeps-subpic-queue-size  libass on and SPCSize2=10 in the ini, Options opened at
                                 Subtitles and cancelled, then WM_CLOSE: the ini still says 10
      unopened-dialogs-keep-placement  stored placements for Organize Favorites and Download
                                 Subtitles, the player started and closed without opening them:
                                 both are unchanged in the ini (#4488)
      favorites-opens-at-saved-placement  the same ini, Organize Favorites opened: it is at the
                                 stored position
      reparent-host-destroyed    a clip with subtitles playing, the frame made a child of a window
                                 another process owns, and that window destroyed: the frame gets
                                 WM_DESTROY without WM_CLOSE. The media must be closed before exit and
                                 the exit code 0 (#4257, DrDump 148007015)
      destroy-messages-posted    the same clip playing, WM_DESTROY and WM_NCDESTROY posted to the frame:
                                 as above

    The two destroy cases play a generated clip, so they need ffmpeg on the host, and they deploy the
    build's LAVFilters64 and MPCVR folders with the player.

    Nothing here needs real input: these are posted commands and the evidence is a WinEvent hook, so
    the scheduled task is only there to put the player in the console session.
#>
[CmdletBinding()]
param(
    [switch] $Probe,
    [string] $VMName = '',
    [string] $OutDir = (Join-Path $PSScriptRoot 'results'),
    [string] $PlayerBinary,
    [string[]] $Case          # wildcards against case names; empty runs everything
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$description = 'Frame teardown with a modal up: an exit with Options open must close the sheet before the frame (#4257); a settings reset still relaunches; a frame destroyed without WM_CLOSE closes its media and exits 0'
$testsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$repoRoot = Split-Path $testsRoot -Parent
$transport = Join-Path $testsRoot 'emulator\tools\GuestTransport.ps1'

if ($Probe) {
    $ready = $true; $reason = ''
    if (-not (Test-Path $transport)) { $ready = $false; $reason = 'emulator submodule not initialised (git submodule update --init tests/emulator)' }
    return [pscustomobject]@{ Suite = 'lifecycle'; Description = $description; Ready = $ready; Reason = $reason }
}

New-Item -ItemType Directory -Force $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
$passed = 0; $failed = 0; $skipped = 0
$notes = [System.Collections.Generic.List[string]]::new()
function Note { param([string] $Colour, [string] $Text) $notes.Add($Text); Write-Host "  $Text" -ForegroundColor $Colour }
function Finish { [pscustomobject]@{ Suite = 'lifecycle'; Passed = $passed; Failed = $failed; Skipped = $skipped; Notes = $notes } }
function Complete-Case {
    param([string] $Name, [string[]] $Problems)
    $Problems = @($Problems | Where-Object { $_ })
    if ($Problems.Count -eq 0) { $script:passed++; Note Green "PASS $Name" }
    else { $script:failed++; Note Red "FAIL ${Name}: $($Problems -join ' | ')" }
}
function Wanted {
    param([string] $Name)
    if (-not $Case) { return $true }
    foreach ($c in $Case) { if ($Name -like $c) { return $true } }
    $script:skipped++
    $false
}

# The player's numbers come from the checkout's resource.h when this repository is mounted in one. The
# defaults are develop's.
function Get-ResourceId {
    param([string] $Name, [int] $Default)
    $header = Join-Path $repoRoot 'src\mpc-hc\resource.h'
    if (Test-Path $header) {
        $hit = Select-String -Path $header -Pattern ("^#define\s+{0}\s+(\d+)" -f [regex]::Escape($Name)) | Select-Object -First 1
        if ($hit) { return [int]$hit.Matches[0].Groups[1].Value }
    }
    $Default
}
$ids = @{
    ViewOptions = Get-ResourceId 'ID_VIEW_OPTIONS' 815
    FileExit    = Get-ResourceId 'ID_FILE_EXIT' 816
    ResetButton = Get-ResourceId 'IDC_RESET_SETTINGS' 11133
    CheckForUpdate = Get-ResourceId 'ID_HELP_CHECKFORUPDATE' 41321
    UpdateText  = Get-ResourceId 'IDC_UPDATE_DLG_TEXT' 22051
    FavoritesOrganize = Get-ResourceId 'ID_FAVORITES_ORGANIZE' 937
}
$idMiscPage = Get-ResourceId 'IDD_PPAGEMISC' 10052
$idSubtitlesPage = Get-ResourceId 'IDD_PPAGESUBTITLES' 10026

$playerDir = if ($PlayerBinary) { Split-Path (Resolve-Path $PlayerBinary).Path -Parent }
             elseif (Test-Path (Join-Path $repoRoot 'bin\mpc-hc_x64\mpc-hc64.exe')) { Join-Path $repoRoot 'bin\mpc-hc_x64' }
             else { $null }
if (-not $playerDir) { throw 'No player build: pass -PlayerBinary or build this repository (bin\mpc-hc_x64\mpc-hc64.exe).' }

# The destroy cases play a clip with a text subtitle track, so the subtitle renderer's queue is running
# when the frame comes down; in the field the graph outlived the frame and the exit crashed in it.
$destroyCases = @(
    @{ Name = 'reparent-host-destroyed'; How = 'reparent' },
    @{ Name = 'destroy-messages-posted'; How = 'post' }
) | Where-Object { Wanted $_.Name }
$clip = $null
if ($destroyCases) {
    $media = Join-Path $PSScriptRoot 'media'
    $clip = Join-Path $media 'lifecycle.mkv'
    if (-not (Test-Path $clip)) {
        New-Item -ItemType Directory -Force $media | Out-Null
        $srt = Join-Path $media 'lifecycle.srt'
        $cues = foreach ($i in 0..59) { "$($i + 1)`r`n00:00:{0:D2},000 --> 00:00:{0:D2},900`r`nsubtitle line $($i + 1)`r`n" -f $i }
        [IO.File]::WriteAllText($srt, ($cues -join "`r`n"))
        & ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'testsrc2=size=640x360:rate=25' -i $srt -t 60 -map 0:v -map 1:s -c:v libx264 -preset veryfast -pix_fmt yuv420p -c:s srt $clip
        if ($LASTEXITCODE -ne 0) { throw "ffmpeg failed producing $clip" }
    }
}

. $transport
$cfg = Get-TestBedConfig -Guest $VMName
$session = Connect-TestGuest -Guest $VMName
try {
    $console = Invoke-Command -Session $session { (Get-CimInstance Win32_ComputerSystem).UserName }
    $consoleUser = if ($cfg.GuestConsoleUser) { $cfg.GuestConsoleUser } else { ("$console" -split '\\')[-1] }
    if (-not $consoleUser) { throw 'Nobody is logged on at the guest console; the player needs a desktop.' }

    # Deploy: the exe and its icon library, and for the destroy cases, which play a clip, the LAV Filters
    # and MPC Video Renderer folders the player loads from beside itself.
    $stage = Join-Path $OutDir 'player-stage'
    if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
    New-Item -ItemType Directory -Force $stage | Out-Null
    Copy-Item (Join-Path $playerDir 'mpc-hc64.exe') $stage
    if (Test-Path (Join-Path $playerDir 'mpciconlib.dll')) { Copy-Item (Join-Path $playerDir 'mpciconlib.dll') $stage }
    if ($destroyCases) {
        foreach ($d in 'LAVFilters64', 'MPCVR') {
            if (Test-Path (Join-Path $playerDir $d)) { Copy-Item (Join-Path $playerDir $d) $stage -Recurse }
        }
        Get-ChildItem $stage -Recurse -Filter '*.pdb' | Remove-Item
    }
    $hasMpcvr = Test-Path (Join-Path $stage 'MPCVR\MpcVideoRenderer64.ax')
    $zip = Join-Path $OutDir 'player.zip'
    if (Test-Path $zip) { [IO.File]::Delete($zip) }
    Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip

    Invoke-Command -Session $session {
        Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
        foreach ($d in 'C:\mpc-test', 'C:\mpc-test\lifecycle', 'C:\mpc-test\lifecycle\out') { if (-not (Test-Path $d)) { New-Item -ItemType Directory $d | Out-Null } }
    }
    Copy-Item -ToSession $session $zip 'C:\mpc-test\lifecycle\player.zip' -Force
    Copy-Item -ToSession $session (Join-Path $PSScriptRoot 'Run-LifecycleCase.guest.ps1') 'C:\mpc-test\lifecycle\' -Force
    if ($clip) { Copy-Item -ToSession $session $clip 'C:\mpc-test\lifecycle\lifecycle.mkv' -Force }
    Invoke-Command -Session $session {
        if (Test-Path 'C:\mpc-test\lifecycle\player') { Remove-Item 'C:\mpc-test\lifecycle\player' -Recurse -Force }
        Expand-Archive 'C:\mpc-test\lifecycle\player.zip' 'C:\mpc-test\lifecycle\player' -Force
        # the case runs as the console user, who writes its results and the player's ini here
        & icacls 'C:\mpc-test\lifecycle' /grant 'Users:(OI)(CI)M' /T | Out-Null
    }
    $version = Invoke-Command -Session $session { (Get-Item 'C:\mpc-test\lifecycle\player\mpc-hc64.exe').VersionInfo.ProductVersion }
    Note Gray "player under test: $version from $playerDir"

    # One launch per job, from a fresh portable ini, in the console session through a scheduled task.
    function Invoke-LifecycleJob {
        param([string] $Name, [string] $JobCase, [string] $How, [string] $IniText, [string] $Media = '')
        $guestOut = "C:\mpc-test\lifecycle\out\$Name"
        $job = @{ Exe = 'C:\mpc-test\lifecycle\player\mpc-hc64.exe'; OutDir = $guestOut; Case = $JobCase; How = $How; Ids = $ids; Media = $Media } | ConvertTo-Json -Depth 4
        $json = Invoke-Command -Session $session -ArgumentList $job, $guestOut, $IniText, $consoleUser {
            param($job, $out, $iniText, $user)
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $out) { Remove-Item $out -Recurse -Force }
            New-Item -ItemType Directory $out | Out-Null
            & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
            Get-ChildItem 'C:\mpc-test\lifecycle\player' -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
            Remove-Item 'C:\mpc-test\lifecycle\player\default.mpcpl', 'C:\mpc-test\lifecycle\player\player.log' -Force -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText('C:\mpc-test\lifecycle\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)
            [IO.File]::WriteAllText('C:\mpc-test\lifecycle\job.json', $job)

            $taskArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\lifecycle\Run-LifecycleCase.guest.ps1 -Job C:\mpc-test\lifecycle\job.json'
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcLifecycleCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcLifecycleCase'
            $deadline = (Get-Date).AddSeconds(180)
            while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
            Unregister-ScheduledTask -TaskName 'MpcLifecycleCase' -Confirm:$false
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
        }
        if (-not $json) { throw "job $Name produced no result on the guest" }
        $local = Join-Path $OutDir $Name
        New-Item -ItemType Directory -Force $local | Out-Null
        Set-Content (Join-Path $local 'result.json') $json
        $run = $json | ConvertFrom-Json
        if ($run.error) { throw "job $Name failed on the guest: $($run.error)" }
        $run
    }

    $plainIni = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`n"

    # The exit cases. Each of the four events must be there, so a run that saw nothing cannot pass.
    function Test-ExitDeferred {
        param($Run)
        $p = @()
        if (-not $Run.exited) { $p += 'the player did not exit within 20 s' }
        elseif ($Run.exitCode -ne 0) { $p += ('exit code 0x{0:X8}' -f [uint32]$Run.exitCode) }
        $ev = @($Run.events)
        foreach ($e in 'sheet destroy', 'frame hide', 'frame destroy') { if ($e -notin $ev) { $p += "no '$e' event (saw: $($ev -join ', '))" } }
        if ('sheet destroy' -in $ev -and 'frame hide' -in $ev -and [array]::IndexOf($ev, 'frame hide') -lt [array]::IndexOf($ev, 'sheet destroy')) {
            $p += "the frame was hidden with Options still up, so OnClose ran inside the sheet's pump ($($ev -join ', '))"
        }
        $p
    }
    foreach ($x in @(@{ Name = 'options-exit-deferred'; How = 'exit' }, @{ Name = 'options-sysclose-deferred'; How = 'sysclose' })) {
        if (Wanted $x.Name) {
            $run = Invoke-LifecycleJob -Name $x.Name -JobCase 'exit' -How $x.How -IniText $plainIni
            Complete-Case $x.Name (Test-ExitDeferred $run)
        }
    }

    # A second Options command with the sheet up brings the open sheet forward instead of stacking
    # another one inside its pump (#4257, DrDump 147417607).
    if (Wanted 'options-reentry-single-sheet') {
        $run = Invoke-LifecycleJob -Name 'options-reentry-single-sheet' -JobCase 'reentry' -How '' -IniText $plainIni
        $p = @()
        if ($run.crashed) { $p += ('the player died after the second Options command, exit code 0x{0:X8}' -f [uint32]$run.exitCode) }
        elseif ($run.sheets -ne 1) { $p += "$($run.sheets) Options sheets up after the second command, not 1" }
        elseif (-not $run.sameSheet) { $p += 'the sheet up is not the one first opened' }
        if (-not $run.crashed) {
            if (-not $run.exited) { $p += 'the player did not exit within 20 s' }
            elseif ($run.exitCode -ne 0) { $p += ('exit code 0x{0:X8}' -f [uint32]$run.exitCode) }
        }
        Complete-Case 'options-reentry-single-sheet' $p
    }

    # The update dialog belongs to the frame's thread, so nothing the check thread does can outlive the
    # settings, and an exit with it open closes cleanly. Before the fix it ran modal on the check
    # thread with the frame disabled.
    if (Wanted 'update-dialog-exit') {
        $run = Invoke-LifecycleJob -Name 'update-dialog-exit' -JobCase 'update' -How '' -IniText $plainIni
        $p = @()
        if (-not $run.sameThread) { $p += 'the update dialog runs on another thread than the frame' }
        if (-not $run.frameEnabled) { $p += 'the frame was disabled while the update dialog was up' }
        if (-not $run.exited) { $p += 'the player did not exit within 20 s' }
        elseif ($run.exitCode -ne 0) { $p += ('exit code 0x{0:X8}' -f [uint32]$run.exitCode) }
        Complete-Case 'update-dialog-exit' $p
    }

    # MFC only centres a dialog that is unowned or whose owner is disabled, so the modeless update
    # dialog opened at the frame's top left corner until it centred itself (#4400). The two centres
    # may differ by a pixel of rounding, or more only where the frame runs off the work area.
    if (Wanted 'update-dialog-centered') {
        $run = Invoke-LifecycleJob -Name 'update-dialog-centered' -JobCase 'update' -How '' -IniText $plainIni
        $f = @($run.frameRect); $d = @($run.dialogRect)
        $dx = [math]::Abs(($f[0] + $f[2]) - ($d[0] + $d[2])) / 2
        $dy = [math]::Abs(($f[1] + $f[3]) - ($d[1] + $d[3])) / 2
        $p = @()
        if ($dx -gt 2 -or $dy -gt 2) { $p += "the dialog ($($d -join ',')) is not centred on the frame ($($f -join ',')): off by $dx, $dy" }
        Complete-Case 'update-dialog-centered' $p
    }

    # The first-run update prompt is up when the frame is closed. On the classic path MFC's
    # ShowAppMessageBox wrote the frame's help prompt context back through a pointer into the deleted
    # CMainFrame once the prompt returned (#4257, DrDump 147447113). That write only faults when the
    # heap has decommitted the page, so full page heap is on for the exe while these run: every freed
    # block is then inaccessible, and an unfixed build dies with 0xC0000005 every time.
    $firstRun = @(
        @{ Name = 'firstrun-prompt-sysclose-classic'; How = 'sysclose'; Theme = "MPCTheme=0`r`n" },
        @{ Name = 'firstrun-prompt-exit-classic';     How = 'exit';     Theme = "MPCTheme=0`r`n" },
        @{ Name = 'firstrun-prompt-sysclose-themed';  How = 'sysclose'; Theme = "MPCTheme=1`r`nModernThemeMode=0`r`n" },
        @{ Name = 'firstrun-prompt-exit-themed';      How = 'exit';     Theme = "MPCTheme=1`r`nModernThemeMode=0`r`n" }
    ) | Where-Object { Wanted $_.Name }
    if ($firstRun) {
        $ifeo = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Image File Execution Options\mpc-hc64.exe'
        $hadIfeo = Invoke-Command -Session $session -ArgumentList $ifeo {
            param($k)
            $had = Test-Path $k
            if (-not $had) { New-Item $k | Out-Null }
            Set-ItemProperty $k GlobalFlag 0x02000000 -Type DWord    # FLG_HEAP_PAGE_ALLOCS
            Set-ItemProperty $k PageHeapFlags 0x3 -Type DWord        # full page heap
            $had
        }
        try {
            foreach ($x in $firstRun) {
                # no UpdaterAutoCheck: that is what raises the prompt
                $ini = "[Settings]`r`nKeepHistory=0`r`n$($x.Theme)"
                $run = Invoke-LifecycleJob -Name $x.Name -JobCase 'firstrun' -How $x.How -IniText $ini
                $p = @()
                if (-not $run.promptUp) { $p += 'the first-run prompt did not come up' }
                if (-not $run.exited) { $p += 'the player did not exit within 20 s' }
                elseif ($run.exitCode -ne 0) { $p += ('exit code 0x{0:X8}' -f [int]$run.exitCode) } # an NTSTATUS arrives negative
                Complete-Case $x.Name $p
            }
        } finally {
            Invoke-Command -Session $session -ArgumentList $ifeo, $hadIfeo {
                param($k, $had)
                if ($had) { Remove-ItemProperty $k GlobalFlag, PageHeapFlags -ErrorAction SilentlyContinue }
                else { Remove-Item $k -Recurse -ErrorAction SilentlyContinue }
            }
        }
    }

    # With libass on, GetRenderersSettings() turned the subtitle queue off by writing 0 into the same
    # field SaveSettings stores as SPCSize2, so one launch lost the user's buffer size for good. libass
    # still means no queue; the stored size must survive it. Nothing calls GetRenderersSettings() on
    # an idle player, so Options is opened at the Subtitles page, which does, and cancelled.
    if (Wanted 'libass-keeps-subpic-queue-size') {
        $libassIni = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nLastUsedPage=$idSubtitlesPage`r`nRenderSSAUsingLibass=1`r`nSPCSize2=10`r`n"
        $run = Invoke-LifecycleJob -Name 'libass-keeps-subpic-queue-size' -JobCase 'close' -How '' -IniText $libassIni
        $p = @()
        if (-not $run.exited) { $p += 'the player did not exit within 20 s' }
        elseif ($run.exitCode -ne 0) { $p += ('exit code 0x{0:X8}' -f [uint32]$run.exitCode) }
        $saved = [regex]::Match($run.iniAfter, '(?m)^SPCSize2=(\d+)')
        if (-not $saved.Success) { $p += 'no SPCSize2 in the ini after exit' }
        elseif ($saved.Groups[1].Value -ne '10') { $p += "SPCSize2 saved as $($saved.Groups[1].Value), not 10" }
        Complete-Case 'libass-keeps-subpic-queue-size' $p
    }

    # Organize Favorites and Download Subtitles are created hidden when the frame is. ResizableLib
    # restored a dialog's placement on its first show but saved it on every destroy, so a session that
    # never opened them wrote their default position over the stored one (#4488).
    $favPlacement = '200,150,800,600,1,0,-1,-1'
    $subPlacement = '240,180,900,640,1,0,-1,-1'
    $placementIni = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`n" +
        "[Dialogs\OrganizeFavorites]`r`nWindowPlacement=$favPlacement`r`n" +
        "[Dialogs\SubtitleDl]`r`nWindowPlacement=$subPlacement`r`n"
    function Get-IniValue {
        param([string] $Text, [string] $Section, [string] $Key)
        $m = [regex]::Match($Text, '(?ms)^\[' + [regex]::Escape($Section) + '\]\r?\n(.*?)(?=^\[|\z)')
        if (-not $m.Success) { return $null }
        $v = [regex]::Match($m.Groups[1].Value, '(?m)^' + [regex]::Escape($Key) + '=(.*?)\r?$')
        if ($v.Success) { $v.Groups[1].Value } else { $null }
    }
    if (Wanted 'unopened-dialogs-keep-placement') {
        $run = Invoke-LifecycleJob -Name 'unopened-dialogs-keep-placement' -JobCase 'idle' -How '' -IniText $placementIni
        $p = @()
        if (-not $run.exited) { $p += 'the player did not exit within 20 s' }
        elseif ($run.exitCode -ne 0) { $p += ('exit code 0x{0:X8}' -f [uint32]$run.exitCode) }
        foreach ($x in @(@{ S = 'Dialogs\OrganizeFavorites'; V = $favPlacement }, @{ S = 'Dialogs\SubtitleDl'; V = $subPlacement })) {
            $saved = Get-IniValue $run.iniAfter $x.S 'WindowPlacement'
            if ($saved -ne $x.V) { $p += "$($x.S) WindowPlacement saved as '$saved', not '$($x.V)'" }
        }
        Complete-Case 'unopened-dialogs-keep-placement' $p
    }
    # The guard: a stored placement is still applied when the dialog is first shown. Organize is
    # disabled with no favorites, and MFC drops a posted command its update handler disables, so one
    # file favorite is stored.
    if (Wanted 'favorites-opens-at-saved-placement') {
        $favIni = $placementIni + "[Favorites\Files]`r`nName0=placement test;0;0;C:\nothing.mkv`r`n"
        $run = Invoke-LifecycleJob -Name 'favorites-opens-at-saved-placement' -JobCase 'favorites' -How '' -IniText $favIni
        $p = @()
        $d = @($run.dialogRect)
        if ($d.Count -ne 4) { $p += 'no dialog rect recorded' }
        elseif ($d[0] -ne 200 -or $d[1] -ne 150) { $p += "the dialog opened at $($d[0]),$($d[1]), not at the stored 200,150" }
        if (-not $run.exited) { $p += 'the player did not exit within 20 s' }
        elseif ($run.exitCode -ne 0) { $p += ('exit code 0x{0:X8}' -f [uint32]$run.exitCode) }
        Complete-Case 'favorites-opens-at-saved-placement' $p
    }

    # The reset guard. Options opens at Miscellaneous; ResetMarker is a key only a reset removes.
    if (Wanted 'options-reset-relaunches') {
        $resetIni = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nLastUsedPage=$idMiscPage`r`nResetMarker=1`r`n"
        $run = Invoke-LifecycleJob -Name 'options-reset-relaunches' -JobCase 'reset' -How '' -IniText $resetIni
        $p = @()
        if (-not $run.exited) { $p += 'the first instance did not exit within 20 s' }
        elseif ($run.exitCode -ne 0) { $p += ('first instance exit code 0x{0:X8}' -f [uint32]$run.exitCode) }
        if (-not $run.relaunched) { $p += 'no new instance started' }
        if ($run.instancesLeft -ne 1) { $p += "$($run.instancesLeft) instances running afterwards, not 1" }
        if ($run.iniAfter -match 'ResetMarker') { $p += 'the settings survived the reset' }
        Complete-Case 'options-reset-relaunches' $p
    }

    # The frame destroyed without WM_CLOSE while a file plays (#4257, DrDump 148007015). A launcher that
    # embeds the player makes the frame a child of its own window and destroys that window, or a tool
    # posts the destroy messages. Before the fix the frame either threw on the destroy message (0xDEADBEEF
    # without the crash reporter) or, in 2.8.7, exited with the graph still running and crashed in the
    # subtitle queue. The player log must show the media closed, which only OnClose's teardown does.
    if ($destroyCases) {
        $renderer = if ($hasMpcvr) { "DSVidRen=14`r`n" } else { '' }
        $destroyIni = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nDebugLogMask=1`r`nMute=1`r`n$renderer"
        foreach ($x in $destroyCases) {
            $run = Invoke-LifecycleJob -Name $x.Name -JobCase 'destroy' -How $x.How -IniText $destroyIni -Media 'C:\mpc-test\lifecycle\lifecycle.mkv'
            $p = @()
            if (-not $run.playing) { $p += 'the clip did not open' }
            if (-not $run.exited) { $p += 'the player did not exit within 30 s' }
            elseif ($run.exitCode -ne 0) { $p += ('exit code 0x{0:X8}' -f [int]$run.exitCode) } # an NTSTATUS arrives negative
            if ($run.log -notmatch 'CloseMedia - completed') { $p += 'the player log does not show the media closed' }
            if ($run.log -match 'ThrowAndForceClose') { $p += 'the player log shows ThrowAndForceClose' }
            Complete-Case $x.Name $p
        }
    }
}
finally {
    Remove-PSSession $session -ErrorAction SilentlyContinue
}

Finish
