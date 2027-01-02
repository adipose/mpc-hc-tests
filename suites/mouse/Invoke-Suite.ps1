<#
.SYNOPSIS
    The mouse suite: drives the player with real mouse input in the target's console session, and asserts on
    what the screen showed.

.DESCRIPTION
    Hover-driven behaviour cannot be tested by posting window messages. A posted WM_MOUSEMOVE goes to the
    window it is addressed to whatever holds the capture, and lands in the queue wherever the sender put it,
    so capture, leave tracking and the order of input and paint messages are all the test's own invention.
    This suite injects input with SendInput from an interactive scheduled task on the target, which is the
    one way those three are what Windows really does.

    The cases so far are about drop-down-list combo boxes (issue #4276): with the list just opened and the
    pointer already over an item, the closed part of the combo must still show the selected item; closing
    without a pick must leave the selection alone; clicking an item must select it.

    Two more cases drive the playlist (Run-PlaylistInputCase.guest.ps1): typing a name's first letters
    must move the selection to it without skipping the item the search starts from (#3844), and a click on
    the time column of the selected entry must not open an editor holding the time (#3885). A fourth case
    (Run-KeysEditCase.guest.ps1) double-clicks a key entry's hotkey cell in Options > Player > Keys, which
    must open the in-place hotkey editor (#3853). The same run types into the RemoteCmd and RepCnt cells
    and presses Esc, which must keep the old value and leave Apply off.

    Run-OptionsThemeCase.guest.ps1 sits in the Options dialog: the D3D9 render device selection must
    be hidden on a one-adapter guest (#4033), and the default style's "Rounded corners" must follow the
    Border Style radios and turn Apply on, in each theme (#4361), and the alpha sliders on that page must
    draw their thumbs at their positions when the page is reopened (#4384).

    Eight cases (Run-PlayerWindowCase.guest.ps1) drive the main window, its docked panels and the
    playlist's inline edit (#4279): the edit must survive auto-hide, a drag out of it and the mouse wheel;
    the window must not drift when sized below its minimum with a fixed aspect ratio; the playing row must
    be drawn while another row is renamed and when the web interface moves playback; and a docked zone
    must not hide part of itself while the playlist is being edited.

    Two cases (Run-MenuReloadCase.guest.ps1) rebuild the menus through a system metrics change, one with
    a menu open and one with it closed (#4257): the player must survive both and close normally.

    One case (Run-EditMenuLeakCase.guest.ps1) right-clicks a themed edit box thirty times and closes its
    menu each time: the player's USER object count must not climb with the clicks.

    Two control cases run first, against combocase.exe, a small program with no player code in it:

      control-plain-windows-combo    a plain comctl32 combo never shows the hovered item, which is what
                                     makes the player doing so a defect rather than Windows behaviour;
      control-harness-detects-echo   a combo that invalidates itself on mouse-leave does show it, which
                                     proves this harness can see the defect at all. If this one fails, a
                                     pass on the player cases means nothing.

    Evidence is the screen itself (CopyFromScreen in the console session), cut down to the combo's face and
    compared with the same face once everything has settled. See README.md for the traps.
#>
[CmdletBinding()]
param(
    [switch] $Probe,
    [string] $VMName = '',
    [string] $OutDir = (Join-Path $PSScriptRoot 'results'),
    [string] $PlayerBinary,
    [string[]] $Case,         # wildcards against case names; empty runs everything
    [switch] $AimOff          # drop cases: every drop lands on the desktop beside the player, so each must fail
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$description = 'Real mouse input in the console session; asserts on what the screen showed (combo box hover, #4276; playlist input, #3844 #3885; Keys page editing, #3853, and Esc in its text cells; D3D9 device selection on a one-adapter guest, #4033; rounded corners checkbox, #4361; alpha slider thumbs on reopen, #4384; controls injected into the dark file dialog, #4281; playlist inline edit, docked panels and window sizing, #4279; no basic frame across fullscreen toggles, #4330; files dragged onto the video and the playlist, ledger S9)'
$testsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$repoRoot = Split-Path $testsRoot -Parent
$transport = Join-Path $testsRoot 'emulator\tools\GuestTransport.ps1'

if ($Probe) {
    $ready = $true; $reason = ''
    if (-not (Test-Path $transport)) { $ready = $false; $reason = 'emulator submodule not initialised (git submodule update --init tests/emulator)' }
    return [pscustomobject]@{ Suite = 'mouse'; Description = $description; Ready = $ready; Reason = $reason }
}

New-Item -ItemType Directory -Force $OutDir | Out-Null
$OutDir = (Resolve-Path $OutDir).Path
$passed = 0; $failed = 0; $skipped = 0
$notes = [System.Collections.Generic.List[string]]::new()
function Note { param([string] $Colour, [string] $Text) $notes.Add($Text); Write-Host "  $Text" -ForegroundColor $Colour }
function Finish { [pscustomobject]@{ Suite = 'mouse'; Passed = $passed; Failed = $failed; Skipped = $skipped; Notes = $notes } }
function Complete-Case {
    param([string] $Name, [string[]] $Problems)
    $Problems = @($Problems | Where-Object { $_ })
    if ($Problems.Count -eq 0) { $script:passed++; Note Green "PASS $Name" }
    else { $script:failed++; Note Red "FAIL ${Name}: $($Problems -join ' | ')" }
}
# Whether -Case asks for any of the names a job produces. A job nobody asked for is counted as skipped.
function Wanted {
    param([string[]] $Names)
    if (-not $Case) { return $true }
    foreach ($n in $Names) { foreach ($c in $Case) { if ($n -like $c) { return $true } } }
    $script:skipped += $Names.Count
    $false
}

# --- what is driven -----------------------------------------------------------

# The player's numbers come from the checkout's resource.h when this repository is mounted in one, so a
# renumbering there does not silently point the suite at another control. The defaults are develop's.
function Get-ResourceId {
    param([string] $Name, [int] $Default)
    $header = Join-Path $repoRoot 'src\mpc-hc\resource.h'
    if (Test-Path $header) {
        $hit = Select-String -Path $header -Pattern ("^#define\s+{0}\s+(\d+)" -f [regex]::Escape($Name)) | Select-Object -First 1
        if ($hit) { return [int]$hit.Matches[0].Groups[1].Value }
    }
    $Default
}
$idOptions      = Get-ResourceId 'ID_VIEW_OPTIONS' 815
$idThemePage    = Get-ResourceId 'IDD_PPAGETHEME' 10038
$idKeysPage     = Get-ResourceId 'IDD_PPAGEACCELTBL' 10032
$idKeysList     = Get-ResourceId 'IDC_LIST1' 11160               # the keys list on the Keys page
$idWinHotkey    = Get-ResourceId 'IDC_WINHOTKEY1' 11070          # the in-place hotkey editor
$idKeysFilter   = Get-ResourceId 'IDC_EDIT3' 11061               # the filter box above the keys list
$idShadersPage  = Get-ResourceId 'IDD_PPAGESHADERS' 10031
$idPresetCombo  = Get-ResourceId 'IDC_COMBO1' 11000              # the Shaders page's presets combo (CBS_DROPDOWN)
$idPresetSave   = Get-ResourceId 'IDC_BUTTON4' 11123             # Save preset
$idPresetDelete = Get-ResourceId 'IDC_BUTTON5' 11124             # Delete preset
$idExtFiltPage  = Get-ResourceId 'IDD_PPAGEEXTERNALFILTERS' 10030
$idExtFiltList  = Get-ResourceId 'IDC_LIST1' 11160               # the External Filters page's filter list
$idAddMajorType = Get-ResourceId 'IDC_BUTTON5' 11124             # Add Media Type...
$idMediaTypeCb  = Get-ResourceId 'IDC_COMBO1' 11000              # Select Media Type's combo (CBS_DROPDOWN)
$idFontCombo    = Get-ResourceId 'IDC_COMBO5' 11004           # OSD font: over a hundred items
$idSeekbarCombo = Get-ResourceId 'IDC_TIMEONSEEKBAR' 22100    # three items

# The Options/theme case (theme 14b). IDC_BUTTON1 is reused across pages; only the shown page's is
# visible, which is how the guest knows where it is.
$idOutputPage   = Get-ResourceId 'IDD_PPAGEOUTPUT' 10039
$idD3D9Check    = Get-ResourceId 'IDC_D3D9DEVICE' 22041       # "Select D3D9 Render Device" checkbox
$idD3D9Combo    = Get-ResourceId 'IDC_D3D9DEVICE_COMBO' 22045
$idVidRndCombo  = Get-ResourceId 'IDC_VIDRND_COMBO' 22060     # renderer selection on the Output page
$idButton1      = Get-ResourceId 'IDC_BUTTON1' 11120          # Output page gear
$idResetButton  = Get-ResourceId 'IDC_RESET' 22004            # Reset in the renderer settings popup
$idOpenDir      = Get-ResourceId 'ID_FILE_OPENDIRECTORY' 33208   # the folder picker, which carries an injected check box
$idPlayerTime   = Get-ResourceId 'IDC_PLAYERTIME' 12027       # the status bar's time label, whose parent is the bar
$idPlayerStatus = Get-ResourceId 'IDC_PLAYERSTATUS' 12026     # the status bar's message label
$idInfoBar      = Get-ResourceId 'IDD_PLAYERINFOBAR' 10020    # the information bar (View > Information)
$idPlayPause    = Get-ResourceId 'ID_PLAY_PAUSE' 888
$idSubStylePage = Get-ResourceId 'IDD_PPAGESUBSTYLE' 10033
$idRadio1       = Get-ResourceId 'IDC_RADIO1' 11040           # Border Style: Outline
$idRadio2       = Get-ResourceId 'IDC_RADIO2' 11041           # Border Style: Opaque box
$idRoundedBox   = Get-ResourceId 'IDC_CHECK_ROUNDEDBOX' 22104

# The player window cases (#4279): the playlist's list control, and the commands that show the playlist,
# the Edit List editor and fullscreen. A docked bar's window id is its command's id.
$idPlaylistList = Get-ResourceId 'IDC_PLAYLIST' 12002
$idViewPlaylist = Get-ResourceId 'ID_VIEW_PLAYLIST' 824
$idViewEdl      = Get-ResourceId 'ID_VIEW_EDITLISTEDITOR' 846
$idFullscreen   = Get-ResourceId 'ID_VIEW_FULLSCREEN' 830

# The contrast theme cases (#4375): the two other lists that draw their own rows.
$idEditList     = Get-ResourceId 'IDC_EDITLIST' 12028
$idEdlNewClip   = Get-ResourceId 'ID_EDL_NEWCLIP' 849
$idFavOrganize  = Get-ResourceId 'ID_FAVORITES_ORGANIZE' 937
$idFavList      = Get-ResourceId 'IDC_LIST2' 11161
$idCloseMedia   = Get-ResourceId 'ID_FILE_CLOSEMEDIA' 803

# The hover lands this long after the click that opens the list. The defect shows up to about 100 ms; the
# last value is the settled reference the others are compared with.
$quickDelays = 0, 30, 60, 100
$referenceDelay = 800

$playerDir = if ($PlayerBinary) { Split-Path (Resolve-Path $PlayerBinary).Path -Parent }
             elseif (Test-Path (Join-Path $repoRoot 'bin\mpc-hc_x64\mpc-hc64.exe')) { Join-Path $repoRoot 'bin\mpc-hc_x64' }
             else { $null }
if (-not $playerDir) { throw 'No player build: pass -PlayerBinary or build this repository (bin\mpc-hc_x64\mpc-hc64.exe).' }

$combocase = & (Join-Path $PSScriptRoot 'combocase\Build-ComboCase.ps1')

# Six short clips for the playlist cases, named so type-to-find has something to find: alpha, bravo,
# charlie, delta, doge, echo. doge is the second d-name: the type-ahead assertion turns on the search
# reaching delta rather than skipping past it. One video-only 4 s clip is generated once (gitignored
# media\) and copied under each name on the guest; video-only because a guest need not have an audio
# device at all.
$plClip = Join-Path $PSScriptRoot 'media\pl-clip.mkv'
if (-not (Test-Path $plClip)) {
    $ffmpeg = (Get-Command ffmpeg -ErrorAction SilentlyContinue).Source
    if ($ffmpeg) {
        New-Item -ItemType Directory -Force (Join-Path $PSScriptRoot 'media') | Out-Null
        & $ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'color=c=red:s=320x180:r=30:d=4' -c:v libx264 -pix_fmt yuv420p -preset veryfast $plClip
        if ($LASTEXITCODE -ne 0) { Remove-Item $plClip -Force -ErrorAction SilentlyContinue }
    }
}
$havePlaylistMedia = Test-Path $plClip

# Three clips for the status bar audio icon cases, one per channel layout the icon is shown for: a mono
# and a stereo AAC track and a 5.1 AC3 one, each under a short video so the player shows a window.
# (Plain hashtables: an [ordered] one reads an int key as a position.)
$audioClips = @{ 1 = 'audio-1ch.mkv'; 2 = 'audio-2ch.mkv'; 6 = 'audio-6ch.mkv' }
foreach ($n in 1, 2, 6) {
    $clip = Join-Path $PSScriptRoot "media\$($audioClips[$n])"
    if (Test-Path $clip) { continue }
    $ffmpeg = (Get-Command ffmpeg -ErrorAction SilentlyContinue).Source
    if (-not $ffmpeg) { break }
    New-Item -ItemType Directory -Force (Join-Path $PSScriptRoot 'media') | Out-Null
    $acodec = if ($n -eq 6) { 'ac3' } else { 'aac' }
    & $ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'color=c=blue:s=640x360:r=30:d=8' -f lavfi -i 'sine=f=440:d=8' `
        -filter_complex "[1:a]pan=$(@{1 = 'mono|c0=c0'; 2 = 'stereo|c0=c0|c1=c0'; 6 = '5.1|c0=c0|c1=c0|c2=c0|c3=c0|c4=c0|c5=c0'}[$n])[a]" `
        -map 0:v -map '[a]' -c:v libx264 -pix_fmt yuv420p -preset veryfast -c:a $acodec $clip
    if ($LASTEXITCODE -ne 0) { Remove-Item $clip -Force -ErrorAction SilentlyContinue }
}
$haveAudioClips = -not ($audioClips.Values | Where-Object { -not (Test-Path (Join-Path $PSScriptRoot "media\$_")) })

# A 16 s clip with chapters one, two and three at 0, 5 and 10 s, for the information bar case (#4385).
$chapterClip = Join-Path $PSScriptRoot 'media\chapters.mkv'
if (-not (Test-Path $chapterClip)) {
    $ffmpeg = (Get-Command ffmpeg -ErrorAction SilentlyContinue).Source
    if ($ffmpeg) {
        New-Item -ItemType Directory -Force (Join-Path $PSScriptRoot 'media') | Out-Null
        $meta = Join-Path $PSScriptRoot 'media\chapters.ffmetadata'
        [IO.File]::WriteAllLines($meta, @(';FFMETADATA1',
            '[CHAPTER]', 'TIMEBASE=1/1000', 'START=0', 'END=5000', 'title=one',
            '[CHAPTER]', 'TIMEBASE=1/1000', 'START=5000', 'END=10000', 'title=two',
            '[CHAPTER]', 'TIMEBASE=1/1000', 'START=10000', 'END=16000', 'title=three'), [Text.UTF8Encoding]::new($false))
        & $ffmpeg -hide_banner -loglevel error -y -f lavfi -i 'color=c=blue:s=640x360:r=30:d=16' -f lavfi -i 'sine=f=440:d=16' `
            -f ffmetadata -i $meta -map 0:v -map 1:a -map_chapters 2 -c:v libx264 -pix_fmt yuv420p -preset veryfast -c:a aac $chapterClip
        if ($LASTEXITCODE -ne 0) { Remove-Item $chapterClip -Force -ErrorAction SilentlyContinue }
    }
}
$haveChapterClip = Test-Path $chapterClip

# Two clips for the player window cases: a 15 s one that ends while the playlist is being renamed, and a
# 60 s one that outlasts every case. Video-only, small and flat, so a guest's WARP renderer has little to do.
$pwClips = @{ 'pw-short.mkv' = 15; 'pw-long.mkv' = 60 }
foreach ($f in $pwClips.Keys) {
    $clip = Join-Path $PSScriptRoot "media\$f"
    if (Test-Path $clip) { continue }
    $ffmpeg = (Get-Command ffmpeg -ErrorAction SilentlyContinue).Source
    if (-not $ffmpeg) { break }
    New-Item -ItemType Directory -Force (Join-Path $PSScriptRoot 'media') | Out-Null
    & $ffmpeg -hide_banner -loglevel error -y -f lavfi -i "color=c=darkgreen:s=320x180:r=25:d=$($pwClips[$f])" -c:v libx264 -pix_fmt yuv420p -preset veryfast $clip
    if ($LASTEXITCODE -ne 0) { Remove-Item $clip -Force -ErrorAction SilentlyContinue }
}
$havePwMedia = -not ($pwClips.Keys | Where-Object { -not (Test-Path (Join-Path $PSScriptRoot "media\$_")) })

# --- target -------------------------------------------------------------------

. $transport
$cfg = Get-TestBedConfig -Guest $VMName
$session = Connect-TestGuest -Guest $VMName
try {
    $console = Invoke-Command -Session $session { (Get-CimInstance Win32_ComputerSystem).UserName }
    $consoleUser = if ($cfg.GuestConsoleUser) { $cfg.GuestConsoleUser } else { ("$console" -split '\\')[-1] }
    if (-not $consoleUser) { throw 'Nobody is logged on at the guest console; real mouse input needs a desktop.' }

    # Deploy: the guest scripts, the control program, and the player. The combo cases only open the
    # Options dialog (exe and icon library), but the playlist cases really play short clips, so the stage
    # gets what playback needs: LAV Filters to decode, and D3DX9_43.dll or EVR-CP stops on a modal
    # "missing d3dx9_43.dll" box on a clean guest (the installer ships it from distrib\x64, two levels
    # above bin\mpc-hc_x64).
    $stage = Join-Path $OutDir 'player-stage'
    if (Test-Path $stage) { Get-ChildItem $stage -Recurse -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
    New-Item -ItemType Directory -Force $stage | Out-Null
    Copy-Item (Join-Path $playerDir 'mpc-hc64.exe') $stage
    if (Test-Path (Join-Path $playerDir 'mpciconlib.dll')) { Copy-Item (Join-Path $playerDir 'mpciconlib.dll') $stage }
    $lavDir = Join-Path $playerDir 'LAVFilters64'
    $haveLav = Test-Path (Join-Path $lavDir 'LAVSplitter.ax')
    if ($haveLav) {
        New-Item -ItemType Directory -Force (Join-Path $stage 'LAVFilters64') | Out-Null
        Get-ChildItem $lavDir -File | Where-Object { $_.Extension -in '.ax', '.dll', '.manifest' } | Copy-Item -Destination (Join-Path $stage 'LAVFilters64')
    }
    $d3dx = @((Join-Path $playerDir 'D3DX9_43.dll'), (Join-Path $playerDir '..\..\distrib\x64\D3DX9_43.dll')) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($d3dx) { Copy-Item $d3dx (Join-Path $stage 'D3DX9_43.dll') }
    $zip = Join-Path $OutDir 'player.zip'
    if (Test-Path $zip) { [IO.File]::Delete($zip) }
    Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip

    Invoke-Command -Session $session {
        Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
        foreach ($d in 'C:\mpc-test', 'C:\mpc-test\mouse', 'C:\mpc-test\mouse\out') { if (-not (Test-Path $d)) { New-Item -ItemType Directory $d | Out-Null } }
    }
    Copy-Item -ToSession $session $zip 'C:\mpc-test\mouse\player.zip' -Force
    foreach ($f in 'MouseInput.guest.ps1', 'Run-ComboHoverCase.guest.ps1', 'Run-PlaylistInputCase.guest.ps1', 'Run-KeysEditCase.guest.ps1', 'Run-ShaderPresetCase.guest.ps1', 'Run-MediaTypeCase.guest.ps1', 'Run-OptionsThemeCase.guest.ps1', 'Run-FileDialogThemeCase.guest.ps1', 'Run-StatusTipCase.guest.ps1', 'Run-InfoBarHoverCase.guest.ps1', 'Run-PlayerWindowCase.guest.ps1', 'Run-FullscreenFrameCase.guest.ps1', 'Run-MenuReloadCase.guest.ps1', 'Run-EditMenuLeakCase.guest.ps1', 'Run-HighContrastCase.guest.ps1', 'Run-MenuContentCase.guest.ps1', 'Run-DropCase.guest.ps1') { Copy-Item -ToSession $session (Join-Path $PSScriptRoot $f) 'C:\mpc-test\mouse\' -Force }
    # The fullscreen frame cases record the screen on the guest with the host's ffmpeg.
    $ffmpegExe = (Get-Command ffmpeg -ErrorAction SilentlyContinue).Source
    if ($ffmpegExe) { Copy-Item -ToSession $session $ffmpegExe 'C:\mpc-test\mouse\ffmpeg.exe' -Force }
    if ($combocase) { Copy-Item -ToSession $session $combocase 'C:\mpc-test\mouse\combocase.exe' -Force }
    Invoke-Command -Session $session {
        if (Test-Path 'C:\mpc-test\mouse\player') { Remove-Item 'C:\mpc-test\mouse\player' -Recurse -Force }
        Expand-Archive 'C:\mpc-test\mouse\player.zip' 'C:\mpc-test\mouse\player' -Force
        # The case runs as the console user, who has to be able to write its results here. The grant is
        # inheritable, so the media copied in below picks it up too.
        & icacls 'C:\mpc-test\mouse' /grant 'Users:(OI)(CI)M' /T | Out-Null
    }
    if ($havePlaylistMedia) {
        Copy-Item -ToSession $session $plClip 'C:\mpc-test\mouse\pl-clip.mkv' -Force
        Invoke-Command -Session $session {
            $pl = 'C:\mpc-test\mouse\media\pl'
            if (Test-Path $pl) { Remove-Item $pl -Recurse -Force }
            New-Item -ItemType Directory $pl | Out-Null
            foreach ($n in 'alpha', 'bravo', 'charlie', 'delta', 'doge', 'echo') { Copy-Item 'C:\mpc-test\mouse\pl-clip.mkv' "$pl\$n.mkv" }
        }
    }
    if ($haveAudioClips) {
        Invoke-Command -Session $session { if (-not (Test-Path 'C:\mpc-test\mouse\media')) { New-Item -ItemType Directory 'C:\mpc-test\mouse\media' | Out-Null } }
        foreach ($f in $audioClips.Values) { Copy-Item -ToSession $session (Join-Path $PSScriptRoot "media\$f") "C:\mpc-test\mouse\media\$f" -Force }
    }
    if ($haveChapterClip) {
        Invoke-Command -Session $session { if (-not (Test-Path 'C:\mpc-test\mouse\media')) { New-Item -ItemType Directory 'C:\mpc-test\mouse\media' | Out-Null } }
        Copy-Item -ToSession $session $chapterClip 'C:\mpc-test\mouse\media\chapters.mkv' -Force
    }
    if ($havePwMedia) {
        # alpha is the short clip, bravo and charlie the long one: the names are what the cases wait for
        # in the title.
        foreach ($f in $pwClips.Keys) { Copy-Item -ToSession $session (Join-Path $PSScriptRoot "media\$f") "C:\mpc-test\mouse\$f" -Force }
        Invoke-Command -Session $session {
            $pw = 'C:\mpc-test\mouse\media\pw'
            if (Test-Path $pw) { Remove-Item $pw -Recurse -Force }
            New-Item -ItemType Directory -Force $pw | Out-Null
            Copy-Item 'C:\mpc-test\mouse\pw-short.mkv' "$pw\alpha.mkv"
            Copy-Item 'C:\mpc-test\mouse\pw-long.mkv' "$pw\bravo.mkv"
            Copy-Item 'C:\mpc-test\mouse\pw-long.mkv' "$pw\charlie.mkv"
            # The drop cases: five clips to drag, a folder of two more, and a subtitle whose name matches none
            # of them, so nothing loads it but the drop.
            $dr = 'C:\mpc-test\mouse\media\drop'
            if (Test-Path $dr) { Remove-Item $dr -Recurse -Force }
            New-Item -ItemType Directory -Force "$dr\folder" | Out-Null
            foreach ($n in 'one', 'two', 'three', 'four', 'five') { Copy-Item 'C:\mpc-test\mouse\pw-long.mkv' "$dr\$n.mkv" }
            foreach ($n in 'six', 'seven') { Copy-Item 'C:\mpc-test\mouse\pw-long.mkv' "$dr\folder\$n.mkv" }
            [IO.File]::WriteAllText("$dr\dropped.srt", "1`r`n00:00:00,500 --> 00:00:59,000`r`nDropped subtitle`r`n`r`n")
        }
    }
    $version = Invoke-Command -Session $session { (Get-Item 'C:\mpc-test\mouse\player\mpc-hc64.exe').VersionInfo.ProductVersion }
    Note Gray "player under test: $version from $playerDir"

    # --- one job ----------------------------------------------------------------

    function Invoke-ComboJob {
        param(
            [string] $Name,
            [string] $Exe,
            [string] $TopClass,
            [int[]] $ComboIds,
            [int[]] $DelaysMs,
            [int] $PostCommand = 0,
            [string] $DialogTitle = '',
            [string] $IniText = '',          # non-empty: a fresh portable profile for the player
            [switch] $Pick
        )
        $guestOut = "C:\mpc-test\mouse\out\$Name"
        $job = @{
            Exe = $Exe; ArgumentLine = ''; TopClass = $TopClass; PostCommand = $PostCommand; DialogTitle = $DialogTitle
            ComboIds = $ComboIds; DelaysMs = $DelaysMs; Pick = [bool]$Pick; OutDir = $guestOut
        } | ConvertTo-Json
        $json = Invoke-Command -Session $session -ArgumentList $job, $guestOut, $IniText, $consoleUser {
            param($job, $out, $iniText, $user)
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $out) { Remove-Item $out -Recurse -Force }
            New-Item -ItemType Directory $out | Out-Null
            & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
            if ($iniText) {
                # An ini beside the exe puts the player in portable mode: nothing of the last case, or of whoever
                # used this guest before, carries over, and no user hive is involved.
                Get-ChildItem 'C:\mpc-test\mouse\player' -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
                [IO.File]::WriteAllText('C:\mpc-test\mouse\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)
            }
            [IO.File]::WriteAllText('C:\mpc-test\mouse\job.json', $job)

            $taskArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\mouse\Run-ComboHoverCase.guest.ps1 -Job C:\mpc-test\mouse\job.json'
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcMouseCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcMouseCase'
            $deadline = (Get-Date).AddSeconds(240)
            while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
            Unregister-ScheduledTask -TaskName 'MpcMouseCase' -Confirm:$false
            Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
        }
        if (-not $json) { throw "job $Name produced no result on the guest" }
        $local = Join-Path $OutDir $Name
        if (Test-Path $local) { Get-ChildItem $local -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
        New-Item -ItemType Directory -Force $local | Out-Null
        Copy-Item -FromSession $session "$guestOut\*" -Destination $local -Force
        $run = $json | ConvertFrom-Json
        if ($run.error) { throw "job $Name failed on the guest: $($run.error)" }
        [pscustomobject]@{ Run = $run; Dir = $local }
    }

    # The playlist job: one launch of the player with the six clips playing, Run-PlaylistInputCase driving
    # real mouse and keyboard input at the playlist. Same scheduled-task shape as the combo job.
    function Invoke-PlaylistJob {
        param([string] $Name, [string] $ArgumentLine, [string] $IniText)
        $guestOut = "C:\mpc-test\mouse\out\$Name"
        $job = @{ Exe = 'C:\mpc-test\mouse\player\mpc-hc64.exe'; ArgumentLine = $ArgumentLine; OutDir = $guestOut } | ConvertTo-Json
        $json = Invoke-Command -Session $session -ArgumentList $job, $guestOut, $IniText, $consoleUser {
            param($job, $out, $iniText, $user)
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $out) { Remove-Item $out -Recurse -Force }
            New-Item -ItemType Directory $out | Out-Null
            & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
            Get-ChildItem 'C:\mpc-test\mouse\player' -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
            # A command-line open would replace a restored playlist, but do not leave one around either way.
            Remove-Item 'C:\mpc-test\mouse\player\default.mpcpl' -Force -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText('C:\mpc-test\mouse\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)
            [IO.File]::WriteAllText('C:\mpc-test\mouse\job.json', $job)

            $taskArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\mouse\Run-PlaylistInputCase.guest.ps1 -Job C:\mpc-test\mouse\job.json'
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcMouseCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcMouseCase'
            $deadline = (Get-Date).AddSeconds(240)
            while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
            Unregister-ScheduledTask -TaskName 'MpcMouseCase' -Confirm:$false
            Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
        }
        if (-not $json) { throw "job $Name produced no result on the guest" }
        $local = Join-Path $OutDir $Name
        if (Test-Path $local) { Get-ChildItem $local -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
        New-Item -ItemType Directory -Force $local | Out-Null
        Copy-Item -FromSession $session "$guestOut\*" -Destination $local -Force
        $run = $json | ConvertFrom-Json
        if ($run.error) { throw "job $Name failed on the guest: $($run.error)" }
        [pscustomobject]@{ Run = $run; Dir = $local }
    }

    # The Keys job: one launch of the player with no media, Options opened at the Keys page,
    # Run-KeysEditCase driving a real double-click at the keys list. Same scheduled-task shape as the
    # playlist job.
    # -Script and -Extra let another Options page case reuse it (the shader presets case).
    function Invoke-KeysJob {
        param([string] $Name, [string] $IniText, [string] $Script = 'Run-KeysEditCase.guest.ps1', [hashtable] $Extra = @{ ListId = $idKeysList })
        $guestOut = "C:\mpc-test\mouse\out\$Name"
        $jt = @{
            Exe = 'C:\mpc-test\mouse\player\mpc-hc64.exe'; ArgumentLine = ''; OutDir = $guestOut
            PostCommand = $idOptions; DialogTitle = 'Options'
        }
        foreach ($k in $Extra.Keys) { $jt[$k] = $Extra[$k] }
        $job = $jt | ConvertTo-Json
        $json = Invoke-Command -Session $session -ArgumentList $job, $guestOut, $IniText, $consoleUser, $Script {
            param($job, $out, $iniText, $user, $script)
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $out) { Remove-Item $out -Recurse -Force }
            New-Item -ItemType Directory $out | Out-Null
            & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
            Get-ChildItem 'C:\mpc-test\mouse\player' -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
            # A command-line open would replace a restored playlist, but do not leave one around either way.
            Remove-Item 'C:\mpc-test\mouse\player\default.mpcpl' -Force -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText('C:\mpc-test\mouse\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)
            [IO.File]::WriteAllText('C:\mpc-test\mouse\job.json', $job)

            $taskArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\mouse\$script -Job C:\mpc-test\mouse\job.json"
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcMouseCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcMouseCase'
            $deadline = (Get-Date).AddSeconds(240)
            while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
            Unregister-ScheduledTask -TaskName 'MpcMouseCase' -Confirm:$false
            Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
        }
        if (-not $json) { throw "job $Name produced no result on the guest" }
        $local = Join-Path $OutDir $Name
        if (Test-Path $local) { Get-ChildItem $local -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
        New-Item -ItemType Directory -Force $local | Out-Null
        Copy-Item -FromSession $session "$guestOut\*" -Destination $local -Force
        $run = $json | ConvertFrom-Json
        if ($run.error) { throw "job $Name failed on the guest: $($run.error)" }
        [pscustomobject]@{ Run = $run; Dir = $local }
    }

    # The shader presets case (ledger 129): alpha retyped over in the presets combo, then Save or
    # Delete. Each step is judged on the list the combo holds afterwards. Only deldrop fails on
    # develop; the guest script's header says why typing with the list closed does not.
    function Test-ShaderPresets {
        param($Job)
        $run = $Job.Run
        $start = @($run.presetsAtStart)
        if (($start -join ',') -ne 'alpha,bravo,delta') { return @("the presets combo started with '$($start -join ',')', expected alpha,bravo,delta from the ini") }
        $problems = @()
        $expect = @{ save = 'charlie'; delnew = 'zulu'; deldrop = 'b'; delexist = 'delta' }
        foreach ($name in 'save', 'delnew', 'deldrop', 'delexist') {
            $s = $run.$name
            if (-not $s.alphaAtStart) { $problems += "$name`: alpha was already gone before the step"; continue }
            if (-not $s.focusIsEdit) { $problems += "$name`: the click did not put the focus in the combo's edit"; continue }
            if ("$($s.typed)" -ne $expect[$name]) { $problems += "$name`: the edit held '$($s.typed)' after typing, expected '$($expect[$name])'"; continue }
            if (-not $s.dialogOpen) { $problems += "$name`: the Options dialog closed"; continue }
            $after = @($s.presetsAfter)
            switch ($name) {
                'save' {
                    if ($after -notcontains 'charlie') { $problems += "save: Save after retyping alpha as charlie did not add charlie to the list (now '$($after -join ',')')" }
                    if ($after -notcontains 'alpha') { $problems += "save: alpha left the list" }
                }
                'delexist' {
                    # An exact match selects delta on any build.
                    if ($after -contains 'delta') { $problems += "delexist: Delete with delta typed left delta in the list" }
                    if ($after -notcontains 'alpha') { $problems += "delexist: Delete with delta typed removed alpha" }
                }
                'deldrop' {
                    if (-not $s.dropped -or -not $s.droppedAfterTyping) { $problems += "deldrop: the list was not dropped while typing, so nothing was tested"; break }
                    if ($s.curSelAfterClose -ne 0 -or "$($s.textAfterClose)" -eq 'alpha') {
                        $problems += "deldrop: closing the list left selection $($s.curSelAfterClose) and text '$($s.textAfterClose)', not the old selection under a different name, so nothing was tested"; break
                    }
                    $shown = "$($s.textAfterClose)"
                    if ($after -notcontains 'alpha') { $problems += "deldrop: Delete with '$shown' showing removed alpha, the preset selected before the list dropped (now '$($after -join ',')')" }
                    if ($after -contains $shown) { $problems += "deldrop: Delete with '$shown' showing left '$shown' in the list" }
                }
                'delnew' {
                    if ($after -notcontains 'alpha') { $problems += "delnew: Delete with zulu typed removed alpha, the preset selected before retyping (now '$($after -join ',')')" }
                    if ($s.buttonEnabled) { $problems += "delnew: Delete was enabled with a name typed that matches no preset" }
                }
            }
        }
        $problems
    }

    # The Select Media Type case (ledger 132): three types added to the seeded filter, then read back
    # from the ini the player wrote on Options OK. Only the dropped step fails on develop; the guest
    # script's header says why typing with the list closed does not.
    $mtVideo = '{73646976-0000-0010-8000-00AA00389B71}'   # MEDIATYPE_Video, entry 1
    $mtText  = '{73747874-0000-0010-8000-00AA00389B71}'   # MEDIATYPE_Text, entry 3
    $mtClosedGuid  = '{e436eb7d-524f-11ce-9f53-0020af0ba770}'
    $mtDroppedGuid = '{e436eb7e-524f-11ce-9f53-0020af0ba770}'
    function Test-MediaTypes {
        param($Job)
        $run = $Job.Run
        if ($run.filterCount -lt 1) { return @('the seeded filter is not in the External Filters list') }
        if (-not $run.addEnabled) { return @('Add Media Type stayed disabled after a click on the seeded filter') }
        $problems = @()
        foreach ($name in 'pick', 'closed', 'dropped') {
            $s = $run.$name
            if (-not $s.dialogOpened) { $problems += "$name`: Add Media Type did not open Select Media Type"; continue }
            if ($s.PSObject.Properties['dialogStuck']) { $problems += "$name`: the dialog did not close on OK" }
            if ($s.PSObject.Properties['messageBox']) { $problems += "$name`: a message box '$($s.messageBox)' came up" }
        }
        $want = @{ closed = $mtClosedGuid; dropped = $mtDroppedGuid }
        foreach ($name in 'closed', 'dropped') {
            $s = $run.$name
            if (-not $s.dialogOpened) { continue }
            if (-not $s.focusIsEdit) { $problems += "$name`: the click did not put the focus in the combo's edit"; continue }
            if ("$($s.typed)" -ne $want[$name]) { $problems += "$name`: the edit held '$($s.typed)' after typing, expected $($want[$name])" }
        }
        $d = $run.dropped
        if ($d.dialogOpened) {
            if (-not $d.dropped -or -not $d.droppedAfterTyping) { $problems += 'dropped: the list was not dropped while typing, so nothing was tested' }
            elseif ($d.droppedAfterClose) { $problems += 'dropped: the click on the caption did not close the list, so nothing was tested' }
            elseif ($d.curSelAfterClose -ne 3 -or "$($d.textAfterClose)" -ne $mtDroppedGuid) {
                $problems += "dropped: closing the list left selection $($d.curSelAfterClose) and text '$($d.textAfterClose)', not the old selection under the typed GUID, so nothing was tested"
            }
        }
        $ini = Join-Path $Job.Dir 'mpc-hc64.ini'
        if (-not (Test-Path $ini)) { return $problems + 'the player left no ini to read the stored types from' }
        $section = $null; $mods = @{}
        foreach ($line in Get-Content $ini) {
            if ($line -match '^\[(.*)\]$') { $section = $Matches[1]; continue }
            if ($section -eq 'Filters\x64\0000' -and $line -match '^(mod\d{4})=(.*)$') { $mods[$Matches[1]] = $Matches[2] }
        }
        # Each major type is stored with a NULL subtype after it.
        $expect = [ordered]@{ pick = @('mod0000', $mtVideo); closed = @('mod0002', $mtClosedGuid); dropped = @('mod0004', $mtDroppedGuid) }
        foreach ($name in $expect.Keys) {
            $key, $guid = $expect[$name]
            $got = "$($mods[$key])"
            if ($got -ne $guid) {
                $what = if ($got -eq $mtText) { ' (MEDIATYPE_Text, the entry selected before the list dropped)' } elseif (-not $got) { ' (nothing)' } else { '' }
                $problems += "$name`: $key stored $got$what, expected $guid"
            }
        }
        $problems
    }

    # The Options/theme job: one launch of the player, Run-OptionsThemeCase driving the case the job
    # file names. Same scheduled-task shape as the other jobs.
    function Invoke-OptionsThemeJob {
        param([string] $Name, [string] $Case, [string] $ArgumentLine, [string] $IniText, [hashtable] $Ids)
        $guestOut = "C:\mpc-test\mouse\out\$Name"
        $job = @{
            Exe = 'C:\mpc-test\mouse\player\mpc-hc64.exe'; ArgumentLine = $ArgumentLine; OutDir = $guestOut
            Case = $Case; PostCommand = $idOptions; DialogTitle = 'Options'; Ids = $Ids
        } | ConvertTo-Json -Depth 4
        $json = Invoke-Command -Session $session -ArgumentList $job, $guestOut, $IniText, $consoleUser {
            param($job, $out, $iniText, $user)
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $out) { Remove-Item $out -Recurse -Force }
            New-Item -ItemType Directory $out | Out-Null
            & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
            Get-ChildItem 'C:\mpc-test\mouse\player' -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
            Remove-Item 'C:\mpc-test\mouse\player\default.mpcpl' -Force -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText('C:\mpc-test\mouse\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)
            [IO.File]::WriteAllText('C:\mpc-test\mouse\job.json', $job)

            $taskArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\mouse\Run-OptionsThemeCase.guest.ps1 -Job C:\mpc-test\mouse\job.json'
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcMouseCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcMouseCase'
            $deadline = (Get-Date).AddSeconds(300)
            while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
            Unregister-ScheduledTask -TaskName 'MpcMouseCase' -Confirm:$false
            Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
        }
        if (-not $json) { throw "job $Name produced no result on the guest" }
        $local = Join-Path $OutDir $Name
        if (Test-Path $local) { Get-ChildItem $local -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
        New-Item -ItemType Directory -Force $local | Out-Null
        Copy-Item -FromSession $session "$guestOut\*" -Destination $local -Force
        $run = $json | ConvertFrom-Json
        if ($run.error) { throw "job $Name failed on the guest: $($run.error)" }
        [pscustomobject]@{ Run = $run; Dir = $local }
    }

    # The file dialog job: Run-FileDialogThemeCase launches the player once per variant, each from its
    # own ini (written on the guest), and opens the folder picker. Same scheduled-task shape as the others.
    function Invoke-FileDialogThemeJob {
        param([string] $Name, [object[]] $Variants)
        $guestOut = "C:\mpc-test\mouse\out\$Name"
        $job = @{
            Exe = 'C:\mpc-test\mouse\player\mpc-hc64.exe'; OutDir = $guestOut
            OpenDirectoryCommand = $idOpenDir; CheckBoxLabel = 'Include subdirectories'; Variants = $Variants
        } | ConvertTo-Json -Depth 4
        $json = Invoke-Command -Session $session -ArgumentList $job, $guestOut, $consoleUser {
            param($job, $out, $user)
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64, combocase, notepad -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $out) { Remove-Item $out -Recurse -Force }
            New-Item -ItemType Directory $out | Out-Null
            & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
            Remove-Item 'C:\mpc-test\mouse\player\default.mpcpl' -Force -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText('C:\mpc-test\mouse\job.json', $job)

            $taskArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\mouse\Run-FileDialogThemeCase.guest.ps1 -Job C:\mpc-test\mouse\job.json'
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcMouseCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcMouseCase'
            $deadline = (Get-Date).AddSeconds(300)
            while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
            Unregister-ScheduledTask -TaskName 'MpcMouseCase' -Confirm:$false
            Get-Process mpc-hc64, combocase, notepad -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
        }
        if (-not $json) { throw "job $Name produced no result on the guest" }
        $local = Join-Path $OutDir $Name
        if (Test-Path $local) { Get-ChildItem $local -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
        New-Item -ItemType Directory -Force $local | Out-Null
        Copy-Item -FromSession $session "$guestOut\*" -Destination $local -Force
        $run = $json | ConvertFrom-Json
        if ($run.error) { throw "job $Name failed on the guest: $($run.error)" }
        [pscustomobject]@{ Run = $run; Dir = $local }
    }

    Add-Type -AssemblyName System.Drawing

    # How many pixels of a combo's face differ between two captures. The face is the part that shows the
    # selected item: inside the border, left of the drop-down button.
    function Get-FaceDifference {
        param([string] $PngA, [string] $PngB, $Combo, $Shot)
        $a = [System.Drawing.Bitmap]::FromFile($PngA); $b = [System.Drawing.Bitmap]::FromFile($PngB)
        try {
            $x0 = $Combo.rect.L + 3 - $Shot.L; $x1 = $Combo.button.L - 2 - $Shot.L
            $y0 = $Combo.rect.T + 3 - $Shot.T; $y1 = $Combo.rect.B - 3 - $Shot.T
            $count = 0
            for ($y = $y0; $y -lt $y1; $y++) {
                for ($x = $x0; $x -lt $x1; $x++) {
                    $p = $a.GetPixel($x, $y); $q = $b.GetPixel($x, $y)
                    if ([math]::Max([math]::Max([math]::Abs($p.R - $q.R), [math]::Abs($p.G - $q.G)), [math]::Abs($p.B - $q.B)) -gt 48) { $count++ }
                }
            }
            $count
        } finally { $a.Dispose(); $b.Dispose() }
    }

    function Get-Record {
        param($Job, [int] $ComboId, [string] $Run, [string] $State)
        @($Job.Run.records | Where-Object { $_.combo -eq $ComboId -and $_.run -eq $Run -and $_.state -eq $State })[0]
    }

    # With the list just opened and the pointer on an item, the face must be the same face as once everything
    # has settled. -ExpectEcho inverts it, for the control that proves the harness can see the defect.
    function Test-ComboHover {
        param($Job, [int[]] $ComboIds, [switch] $ExpectEcho)
        $problems = @()
        foreach ($id in $ComboIds) {
            $combo = @($Job.Run.combos | Where-Object { $_.id -eq $id })[0]
            if (-not $combo -or -not $combo.found) { $problems += "combo $id was not found in the window"; continue }
            $ref = Get-Record $Job $id "d$referenceDelay" 'hover'
            # A case only means something if the pointer really reached the list and moved its selection.
            if (-not $ref -or -not $ref.listOpen -or $ref.sel -eq $combo.selected) { $problems += "combo ${id}: the settled hover never reached the list"; continue }
            $echoes = @()
            foreach ($delay in $quickDelays) {
                $hover = Get-Record $Job $id "d$delay" 'hover'
                if (-not $hover -or -not $hover.listOpen -or $hover.sel -eq $combo.selected) { $problems += "combo $id at $delay ms: the hover did not move the list selection, so nothing was tested"; continue }
                $diff = Get-FaceDifference (Join-Path $Job.Dir $hover.png) (Join-Path $Job.Dir $ref.png) $combo $Job.Run.shot
                if ($diff -gt 8) { $echoes += "$delay ms ($diff px)" }
                $closed = Get-Record $Job $id "d$delay" 'closed'
                if ($closed.listOpen) { $problems += "combo $id at $delay ms: the list was still open after the closing click" }
                elseif ($closed.sel -ne $combo.selected) { $problems += "combo $id at $delay ms: closing without a pick left item $($closed.sel) selected, it was $($combo.selected)" }
            }
            if ($ExpectEcho) {
                if (-not $echoes) { $problems += "combo ${id}: no change of the face was seen at any delay" }
            } elseif ($echoes) {
                $problems += "combo $id ('$($combo.text)' selected): the face shows something else with the pointer on a list item, at $($echoes -join ', ')"
            }
        }
        $problems
    }

    function Test-ComboPick {
        param($Job, [int[]] $ComboIds)
        $problems = @()
        foreach ($id in $ComboIds) {
            $combo = @($Job.Run.combos | Where-Object { $_.id -eq $id })[0]
            if (-not $combo -or -not $combo.found) { $problems += "combo $id was not found in the window"; continue }
            $hover = Get-Record $Job $id 'pick' 'hover'; $closed = Get-Record $Job $id 'pick' 'closed'
            if (-not $hover -or -not $hover.listOpen -or $hover.sel -eq $combo.selected) { $problems += "combo ${id}: the pointer never reached a list item to click"; continue }
            if ($closed.listOpen) { $problems += "combo ${id}: the list stayed open after an item was clicked" }
            elseif ($closed.sel -ne $hover.sel) { $problems += "combo ${id}: clicking item $($hover.sel) left item $($closed.sel) selected" }
        }
        $problems
    }

    # Shared gate for the playlist cases: a run only means something if the list was found holding the
    # six clips, alpha really was playing (the title names it), and the list really had keyboard focus
    # when the driving started.
    function Test-PlaylistBase {
        param($Job)
        $run = $Job.Run
        if (-not $run.list -or -not $run.list.found) { return @('the playlist list control was not found') }
        $problems = @()
        if ($run.list.count -ne 6) { $problems += "the playlist holds $($run.list.count) entries, expected 6" }
        if (-not $run.list.visible) { $problems += 'the playlist was not shown at start' }
        if ($run.list.titleAtStart -notlike '*alpha*') { $problems += "alpha.mkv never played: the title is '$($run.list.titleAtStart)'" }
        if ($problems.Count) { return $problems }
        if (-not $run.setup.foregroundIsPlayer) { $problems += 'the player was not the foreground window when input started' }
        if (-not $run.setup.focusIsList) { $problems += 'the playlist list did not have keyboard focus after the setup clicks' }
        $problems
    }

    function Test-PlaylistTypeToFind {
        param($Job)
        $problems = @(Test-PlaylistBase $Job)
        if ($problems.Count) { return $problems }
        $b = $Job.Run.caseA
        if (-not $b) { return $problems + 'the guest run ended before the type-to-find steps' }
        if ($b.selAlpha -ne 0) { $problems += "the click on alpha left entry $($b.selAlpha) selected, expected 0" }
        if ($b.selAfterD1 -ne 3) { $problems += "typing 'd' with alpha selected left entry $($b.selAfterD1) selected, expected 3 (delta)" }
        if ($b.selCharlie -ne 2) { $problems += "the click on charlie left entry $($b.selCharlie) selected, expected 2" }
        # The keystroke that tells c215310313 from the unfixed `idx > startidx`: charlie selected (row 2),
        # so comctl starts the search at row 3, which is delta and itself matches. The fixed handler
        # returns it; the unfixed one skips past it and lands on doge (row 4).
        if ($b.selAfterD2 -ne 3) { $problems += "typing 'd' with charlie selected left entry $($b.selAfterD2) selected, expected 3 (delta): the search skipped the item it started from" }
        $problems
    }

    # Ledger 144: type-to-find with capitals. Each step must start on the row it clicked, or the keys
    # were typed from somewhere else and the answer means nothing.
    function Test-PlaylistTypeToFindUppercase {
        param($Job)
        $problems = @(Test-PlaylistBase $Job)
        if ($problems.Count) { return $problems }
        $c = $Job.Run.caseC
        if (-not $c) { return $problems + 'the guest run ended before the uppercase type-to-find steps' }
        foreach ($s in @(
                @{ Key = 'shiftC'; From = 0; Typed = "Shift+C with alpha selected" },
                @{ Key = 'lowerC'; From = 1; Typed = "'c' with bravo selected" },
                @{ Key = 'mixedHarl'; From = 0; Typed = "'hArL' with alpha selected" })) {
            $r = $c.($s.Key)
            if (-not $r) { $problems += "no record for $($s.Typed)"; continue }
            if ($r.before -ne $s.From) { $problems += "the click before $($s.Typed) left entry $($r.before) selected, expected $($s.From)"; continue }
            if ($r.after -ne 2) { $problems += "typing $($s.Typed) left entry $($r.after) selected, expected 2 (charlie)" }
        }
        $problems
    }

    function Test-PlaylistTimeColumn {
        param($Job)
        $problems = @(Test-PlaylistBase $Job)
        if ($problems.Count) { return $problems }
        $cc = $Job.Run.caseB
        if (-not $cc) { return $problems + 'the guest run ended before the time-column steps' }
        if (-not $cc.timeTextRow0) { $problems += "the time column never showed the played entry's duration" }
        if ($cc.selBravo -ne 1) { $problems += "the click on bravo left entry $($cc.selBravo) selected, expected 1" }
        # A click on the selected entry may start renaming it; what #3885 reported is the editor taking
        # the time cell's text ("it copies time there").
        # Measured on 2.7.1.16: the editor opens empty on an entry with no duration yet; develop opens it on
        # the name.
        if ($cc.editSeenTime -and "$($cc.editTextTime)" -ne "$($cc.nameRow1)") {
            $problems += "a click on the time column opened an editor holding '$($cc.editTextTime)', not the entry's name '$($cc.nameRow1)' (#3885 item 1)"
        }
        $problems
    }

    function Test-KeysEdit {
        param($Job)
        $run = $Job.Run
        if (-not $run.list -or -not $run.list.found) { return @('the Keys page list control was not found') }
        $problems = @()
        if ($run.list.count -lt 3) { $problems += "the Keys list holds $($run.list.count) entries, expected many" }
        if ($problems.Count) { return $problems }
        if (-not $run.setup.foregroundIsDialog) { $problems += 'the Options dialog was not the foreground window when input started' }
        if (-not $run.setup.focusIsList) { $problems += 'the Keys list did not have keyboard focus after the setup click' }
        if ($problems.Count) { return $problems }
        $k = $run.caseK
        if (-not $k) { return $problems + 'the guest run ended before the double-click step' }
        if ($k.selectedBeforeDbl -ne 1) { $problems += "the click on the key cell left row $($k.selectedBeforeDbl) selected, expected 1" }
        # The unfixed build arms a GetDoubleClickTime() edit timer on the first click and the second click
        # of the double-click (WM_LBUTTONDBLCLK) kills it before it fires; the fixed build's 1 ms timer
        # fires on that first click. So the editor is the fix, seen from outside.
        if (-not $k.editSeen) { $problems += 'no in-place editor (an Edit child of the list) appeared within 1 s of the double-click (#3853)' }
        elseif ($k.editId -ne $idWinHotkey) { $problems += "the in-place editor's control id is $($k.editId), expected $idWinHotkey (IDC_WINHOTKEY1)" }
        $problems
    }

    # Esc in the RemoteCmd and RepCnt editors cancels: the cell keeps its value and Apply stays off.
    # Unfixed, the page took Esc's null text as an empty entry, so RepCnt read back 0 and Apply lit.
    function Test-KeysEsc {
        param($Job)
        $run = $Job.Run
        if (-not $run.PSObject.Properties['caseEsc'] -or -not $run.caseEsc) { return @('the guest run ended before the Esc step') }
        $e = $run.caseEsc
        if (-not $e.applyFound) { return @('the Apply button was not found on the Options dialog') }
        if ($e.applyBefore) { return @('Apply was already enabled before the Esc step') }
        $problems = @()
        foreach ($name in 'rmcmd', 'rmrepcnt') {
            $s = $e.$name
            if (-not $s.editSeen) { $problems += "$name`: no in-place editor opened on the cell"; continue }
            if (-not $s.typed) { $problems += "$name`: the typed keys did not reach the editor"; continue }
            if (-not $s.dialogOpen) { $problems += "$name`: Esc closed the Options dialog instead of the editor"; continue }
            if (-not $s.editGone) { $problems += "$name`: the editor was still open after Esc" }
            if ("$($s.after)" -ne "$($s.before)") { $problems += "$name`: Esc changed the cell from '$($s.before)' to '$($s.after)' (typed '$($s.typed)')" }
            if ($s.applyEnabled) { $problems += "$name`: Esc marked the page modified (Apply enabled)" }
        }
        $problems
    }

    # The status bar job: one launch of the player per clip, Run-StatusTipCase hovering the audio channel
    # icon with real input. Same scheduled-task shape as the Keys job.
    # -Script and -Extra let another one-launch case reuse it (the information bar case).
    function Invoke-StatusTipJob {
        param([string] $Name, [string] $Clip, [string] $IniText, [string] $Script = 'Run-StatusTipCase.guest.ps1', [hashtable] $Extra = @{})
        $guestOut = "C:\mpc-test\mouse\out\$Name"
        $job = (@{
            Exe = 'C:\mpc-test\mouse\player\mpc-hc64.exe'; ArgumentLine = "`"C:\mpc-test\mouse\media\$Clip`" /play"; OutDir = $guestOut
            TimeId = $idPlayerTime; HoverFromRight = 20
        } + $Extra) | ConvertTo-Json
        $json = Invoke-Command -Session $session -ArgumentList $job, $guestOut, $IniText, $consoleUser, $Script {
            param($job, $out, $iniText, $user, $script)
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $out) { Remove-Item $out -Recurse -Force }
            New-Item -ItemType Directory $out | Out-Null
            & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
            Get-ChildItem 'C:\mpc-test\mouse\player' -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
            Remove-Item 'C:\mpc-test\mouse\player\default.mpcpl' -Force -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText('C:\mpc-test\mouse\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)
            [IO.File]::WriteAllText('C:\mpc-test\mouse\job.json', $job)

            $taskArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\mouse\$script -Job C:\mpc-test\mouse\job.json"
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcMouseCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcMouseCase'
            $deadline = (Get-Date).AddSeconds(120)
            while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
            Unregister-ScheduledTask -TaskName 'MpcMouseCase' -Confirm:$false
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
        }
        if (-not $json) { throw "job $Name produced no result on the guest" }
        $local = Join-Path $OutDir $Name
        if (Test-Path $local) { Get-ChildItem $local -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
        New-Item -ItemType Directory -Force $local | Out-Null
        Copy-Item -FromSession $session "$guestOut\*" -Destination $local -Force
        $run = $json | ConvertFrom-Json
        if ($run.error) { throw "job $Name failed on the guest: $($run.error)" }
        [pscustomobject]@{ Run = $run; Dir = $local }
    }

    # Hovering the icon brings up a tooltip with the audio format, its channels as the status text's Audio
    # Info would have written them. Develop has no tooltip on the icon at all.
    function Test-StatusTip {
        param($Job, [string] $Channels)
        $tip = $Job.Run.tip
        Note Gray ("      tooltip: " + $(if ($tip.seen) { "'$($tip.text)'" } else { 'none' }))
        if (-not $tip.seen) { return @('no tooltip appeared over the audio channel icon') }
        if ($tip.text -notmatch [regex]::Escape($Channels)) { return @("the tooltip reads '$($tip.text)', expected the channels '$Channels' in it") }
        @()
    }

    # With one adapter the D3D9 device checkbox and combo must be hidden, at open and after an
    # enable/disable cycle. The unfixed build only disables them: on the old page layout they are
    # visible on the Output page itself, on the current one visible (disabled) in the renderer
    # settings popup, so IsWindowVisible is the whole assertion.
    function Test-RoundedBoxCheckbox {
        param($Job)
        $run = $Job.Run
        $problems = @()
        foreach ($phase in 'atOpen', 'opaqueClicked', 'opaqueApplied', 'checkClicked', 'checkApplied', 'outlineClicked', 'disabledClicked') {
            if (-not $run.$phase) { return @("the guest run ended before the $phase check") }
            if (-not $run.$phase.checkVisible) { $problems += "$phase`: the checkbox is hidden" }
        }
        if ($run.atOpen.opaqueSelected) { $problems += 'the case needs Outline selected at open' }
        if ($run.atOpen.checkEnabled) { $problems += 'enabled at open with Outline selected' }
        if (-not $run.opaqueClicked.checkEnabled) { $problems += 'still disabled after clicking Opaque box' }
        if ($run.opaqueApplied.applyEnabled) { $problems += 'Apply stayed on after clicking it' }
        if (-not $run.checkClicked.checked) { $problems += 'the click did not check it' }
        if (-not $run.checkClicked.applyEnabled) { $problems += 'checking it did not turn Apply on' }
        if ($run.outlineClicked.checkEnabled) { $problems += 'still enabled after clicking Outline' }
        if (-not $run.outlineClicked.checked) { $problems += 'selecting Outline cleared it' }
        if (-not $run.disabledClicked.checked -or $run.disabledClicked.applyEnabled) { $problems += 'a click on it while disabled had an effect' }
        $problems
    }

    # Every alpha slider's thumb must sit where its position puts it, on every open of the page (#4384).
    # The thumb centre's share of the channel is compared with the position's share of the range; the
    # unfixed build drew 82 of 0..255 at 82% of the channel on a reopen, where 32% is right.
    function Test-AlphaSliderThumbs {
        param($Job)
        $run = $Job.Run
        if (-not $run.rounds -or @($run.rounds).Count -lt 2) { return @('the guest run ended before the page was reopened') }
        $problems = @()
        foreach ($r in $run.rounds) {
            foreach ($s in $r.sliders) {
                if ($s.max -le $s.min -or $s.channel.R -le $s.channel.L) { $problems += "round $($r.round) slider $($s.id): no usable range or channel"; continue }
                $at = (($s.thumb.L + $s.thumb.R) / 2.0 - $s.channel.L) / ($s.channel.R - $s.channel.L)
                $want = ($s.pos - $s.min) / [double]($s.max - $s.min)
                if ([Math]::Abs($at - $want) -gt 0.05) {
                    $problems += 'round {0} slider {1}: position {2} of {3}..{4} is {5:P0}, thumb drawn at {6:P0}' -f $r.round, $s.id, $s.pos, $s.min, $s.max, $want, $at
                }
            }
        }
        $problems
    }

    function Test-OptionsD3D9Hidden {
        param($Job)
        $run = $Job.Run
        $problems = @()
        if (-not $run.layout) { return @('the guest run ended before the D3D9 controls were found') }
        if ($run.rendererSetToEvrCustom -eq $false) { $problems += 'the renderer combo did not take the EVR Custom selection' }
        foreach ($phase in 'atOpen', 'afterEnable') {
            $p = $run.$phase
            if (-not $p) { $problems += "the guest run ended before the $phase check"; continue }
            if ($p.checkVisible) { $problems += "the D3D9 device checkbox (IDC_D3D9DEVICE) is visible ($phase, layout $($run.layout)): with one adapter it must be hidden (#4033)" }
            if ($p.comboVisible) { $problems += "the D3D9 device combo (IDC_D3D9DEVICE_COMBO) is visible ($phase, layout $($run.layout)): with one adapter it must be hidden (#4033)" }
        }
        $problems
    }

    # The injected check box, judged from its capture. The margin around the control is the dialog's own
    # background and the reference; the label area is everything right of the (square) box. Themed, the
    # label area's dominant colour is the reference and the text is light. The three ways the unfixed
    # build failed each show differently: a native control on Windows 11 has blue text; the Windows 11
    # palette put the control on its own darker rectangle; a light native control (the reporter's Windows
    # 10 captures) puts it on a light one.
    function Test-FileDialogInjectedThemed {
        param([pscustomobject] $Job, [string] $Variant)
        $problems = @()
        $v = $Job.Run.variants.$Variant
        if (-not $v) { return @("the guest run has no variant '$Variant'") }
        if ($v.error) { return @("guest error: $($v.error)") }
        if (-not $v.checkBoxFound) { return @('the injected check box was not found in the folder picker') }
        if ($Variant -in 'background', 'minimized' -and $v.playerForegroundBefore) { $problems += 'the player still had the foreground, so this did not exercise the inactive case' }
        if ($Variant -eq 'minimized' -and -not $v.playerMinimized) { $problems += 'the player was not minimized' }
        $bmp = [System.Drawing.Bitmap]::FromFile((Join-Path $Job.Dir $v.png))
        try {
            $m = [int]$v.margin; $w = [int]$v.checkBox.W; $h = [int]$v.checkBox.H
            $outside = @{}; $inside = @{}; $blue = 0; $light = 0
            for ($y = 0; $y -lt $bmp.Height; $y++) {
                for ($x = 0; $x -lt $bmp.Width; $x++) {
                    $p = $bmp.GetPixel($x, $y)
                    $k = "$($p.R),$($p.G),$($p.B)"
                    $inControl = ($x -ge $m -and $x -lt $m + $w -and $y -ge $m -and $y -lt $m + $h)
                    if (-not $inControl) { $outside[$k] = 1 + [int]$outside[$k]; continue }
                    if ($x -lt $m + $h + 2) { continue }      # the box and the gap after it: judged by the text, not the glyph
                    $inside[$k] = 1 + [int]$inside[$k]
                    # native label text measured at (99..119, 173, 225..255); the ClearType fringe of light text
                    # on the dark dialog reaches (56, 94, 162), so the blue channel alone does not separate them
                    if ($p.B -ge 200 -and $p.R -lt 140) { $blue++ }
                    if ($p.R -gt 190 -and $p.G -gt 190 -and $p.B -gt 190) { $light++ }
                }
            }
            $reference = ($outside.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1).Key
            $labelBg = ($inside.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1).Key
            if ($labelBg -ne $reference) { $problems += "the label is painted on ($labelBg) while the dialog around it is ($reference): the control has a background rectangle of its own" }
            if ($blue -gt 15) { $problems += "$blue blue pixels in the label: Windows painted the control natively (blue label text)" }
            if ($light -lt 15) { $problems += "only $light light pixels in the label: no themed (light) label text found" }
        } finally { $bmp.Dispose() }
        $problems
    }

    # The player window job (#4279): one launch of the player per case, Run-PlayerWindowCase driving the case
    # the job names. Same scheduled-task shape as the others; $Job carries the case's own fields.
    function Invoke-PlayerWindowJob {
        param([string] $Name, [hashtable] $Job, [string] $IniText)
        $guestOut = "C:\mpc-test\mouse\out\$Name"
        $j = @{
            Exe = 'C:\mpc-test\mouse\player\mpc-hc64.exe'; OutDir = $guestOut; Delay = 2000; AutoHide = $false; Fullscreen = $false
            ShowPlaylist = $true; PostCommands = @(); Panels = @(); Window = @{ X = 20; Y = 20; W = 980; H = 620 }
            Ids = @{ PlaylistList = $idPlaylistList; ViewPlaylist = $idViewPlaylist; Fullscreen = $idFullscreen }
        }
        foreach ($k in $Job.Keys) { $j[$k] = $Job[$k] }
        $jobJson = $j | ConvertTo-Json -Depth 6
        $json = Invoke-Command -Session $session -ArgumentList $jobJson, $guestOut, $IniText, $consoleUser {
            param($job, $out, $iniText, $user)
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $out) { Remove-Item $out -Recurse -Force }
            New-Item -ItemType Directory $out | Out-Null
            & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
            Get-ChildItem 'C:\mpc-test\mouse\player' -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
            Remove-Item 'C:\mpc-test\mouse\player\default.mpcpl' -Force -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText('C:\mpc-test\mouse\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)
            [IO.File]::WriteAllText('C:\mpc-test\mouse\job.json', $job)

            $taskArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\mouse\Run-PlayerWindowCase.guest.ps1 -Job C:\mpc-test\mouse\job.json'
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcMouseCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcMouseCase'
            $deadline = (Get-Date).AddSeconds(240)
            while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
            Start-Sleep -Seconds 1
            Unregister-ScheduledTask -TaskName 'MpcMouseCase' -Confirm:$false
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
        }
        if (-not $json) { throw "job $Name produced no result on the guest" }
        $local = Join-Path $OutDir $Name
        if (Test-Path $local) { Get-ChildItem $local -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
        New-Item -ItemType Directory -Force $local | Out-Null
        Copy-Item -FromSession $session "$guestOut\*" -Destination $local -Force
        $run = $json | ConvertFrom-Json
        if ($run.error) { throw "job $Name failed on the guest: $($run.error)" }
        [pscustomobject]@{ Run = $run; Dir = $local }
    }

    # The ini every player window case starts from: auto-hide of windowed controls off, fullscreen controls
    # and docked panels auto-hiding after 2 s, the window placed by the guest script. $Extra overrides.
    function PwIni {
        param([hashtable] $Extra = @{})
        $s = [ordered]@{
            UpdaterAutoCheck = 0; KeepHistory = 0; Volume = 50; MPCTheme = 1; ModernThemeMode = 0; AutoZoom = 0
            RememberWindowPos = 0; RememberWindowSize = 0; HideFullscreenControls = 1; HideFullscreenControlsPolicy = 1
            HideFullscreenDockedPanels = 1; HideWindowedControls = 0; HideFullscreenControlsDelay = 2000
        }
        foreach ($k in $Extra.Keys) { $s[$k] = $Extra[$k] }
        "[Settings]`r`n" + (($s.Keys | ForEach-Object { "$_=$($s[$_])" }) -join "`r`n") + "`r`n"
    }

    function Get-PwState { param($Job, [string] $Tag) @($Job.Run.states | Where-Object { $_.tag -eq $Tag })[0] }

    # Whether the pointer was on the playlist or its edit when a state was taken.
    function Test-OverPanel { param($State) $State.under -in 'Edit', 'SysListView32' }

    # Pixels in a screen rectangle of one capture that differ from the rectangle's commonest colour by more
    # than 48 in a channel: text on a flat row background. 0 on an empty or uniformly filled area.
    function Get-InkPixels {
        param([string] $Dir, $State, [int] $L, [int] $T, [int] $R, [int] $B)
        $bmp = [System.Drawing.Bitmap]::FromFile((Join-Path $Dir $State.png))
        try {
            $px = New-Object 'System.Collections.Generic.List[System.Drawing.Color]'
            $hist = @{}
            for ($y = $T; $y -lt $B; $y++) {
                for ($x = $L; $x -lt $R; $x++) {
                    $c = $bmp.GetPixel($x - $State.shot.L, $y - $State.shot.T)
                    $px.Add($c); $k = $c.ToArgb(); $hist[$k] = 1 + [int]$hist[$k]
                }
            }
            $bg = [System.Drawing.Color]::FromArgb(($hist.GetEnumerator() | Sort-Object Value -Descending | Select-Object -First 1).Key)
            @($px | Where-Object { [math]::Max([math]::Max([math]::Abs($_.R - $bg.R), [math]::Abs($_.G - $bg.G)), [math]::Abs($_.B - $bg.B)) -gt 48 }).Count
        } finally { $bmp.Dispose() }
    }

    # Pixels of one screen rectangle that differ by more than 48 in a channel between two captures.
    function Get-RowDifference {
        param([string] $Dir, $A, $B, $Rect)
        $ia = [System.Drawing.Bitmap]::FromFile((Join-Path $Dir $A.png)); $ib = [System.Drawing.Bitmap]::FromFile((Join-Path $Dir $B.png))
        try {
            $count = 0
            for ($y = $Rect.T; $y -lt $Rect.B; $y++) {
                for ($x = $Rect.L; $x -lt $Rect.R; $x++) {
                    $p = $ia.GetPixel($x - $A.shot.L, $y - $A.shot.T); $q = $ib.GetPixel($x - $B.shot.L, $y - $B.shot.T)
                    if ([math]::Max([math]::Max([math]::Abs($p.R - $q.R), [math]::Abs($p.G - $q.G)), [math]::Abs($p.B - $q.B)) -gt 48) { $count++ }
                }
            }
            $count
        } finally { $ia.Dispose(); $ib.Dispose() }
    }

    # The inline edit is still open in a state, and the list it belongs to is on screen.
    function Test-EditOpen { param($State) $State -and $State.edit -ne 0 -and $State.editVisible -and $State.listVisible }

    # #4279 item 3: the pointer leaves the panel while its inline edit is open, and stays away past the
    # auto-hide delay. Unfixed, auto-hide hid the panel and ended the edit. The control: once the edit is
    # cancelled the panel must hide after all, or auto-hide was never in force and nothing was tested.
    function Test-PwEditLeave {
        param($Job)
        Set-StrictMode -Off   # a run that went wrong lacks states and fields; that is a failure to report, not an error
        $open = Get-PwState $Job 'editOpen'; $left = Get-PwState $Job 'leftPanel'
        if (-not (Test-EditOpen $open)) { return @('the inline edit never opened') }
        if (Test-OverPanel $left) { return @("the pointer did not leave the panel (it was over '$($left.under)')") }
        $problems = @()
        $after = Get-PwState $Job 'afterDelay'
        if (-not (Test-EditOpen $after)) { $problems += "with the pointer off the panel for $($after.t - $left.t) ms the inline edit was gone (edit open $($after.edit -ne 0), list shown $($after.listVisible)): auto-hide ended it (#4279 item 3)" }
        $esc = Get-PwState $Job 'afterEscDelay'
        if ($esc.listVisible) { $problems += 'the playlist never hid once the edit was cancelled: auto-hide was not in force, so the case tested nothing' }
        $problems
    }

    # #4279 item 4: a text selection in the open edit, dragged out of the panel with the button held, held
    # past the auto-hide delay and released there. The edit must survive the hold and the release.
    function Test-PwEditDrag {
        param($Job, [switch] $Fullscreen)
        Set-StrictMode -Off   # a run that went wrong lacks states and fields; that is a failure to report, not an error
        $open = Get-PwState $Job 'editOpen'; $sel = Get-PwState $Job 'selecting'; $out = Get-PwState $Job 'heldOutside'
        if (-not (Test-EditOpen $open)) { return @('the inline edit never opened') }
        if ($sel.captureClass -ne 'Edit') { return @("the button press in the edit did not start a selection (capture '$($sel.captureClass)')") }
        if (Test-OverPanel $out) { return @("the drag did not leave the panel (pointer over '$($out.under)')") }
        $problems = @()
        if ($Fullscreen) {
            $scr = $Job.Run.screen
            if ($open.main.L -ne 0 -or $open.main.T -ne 0 -or $open.main.R -ne $scr.W -or $open.main.B -ne $scr.H) { return @("the player was not fullscreen (main window $($open.main.L),$($open.main.T),$($open.main.R),$($open.main.B))") }
        }
        foreach ($tag in 'heldOutsideDelay', 'afterReleaseDelay') {
            $s = Get-PwState $Job $tag
            if (-not (Test-EditOpen $s)) { $problems += "the inline edit was gone at $tag (edit open $($s.edit -ne 0), list shown $($s.listVisible)): auto-hide ended it (#4279 item 4)" }
        }
        # The control: the panel hid at some point after the edit opened, so auto-hide was in force.
        $hid = @($Job.Run.states | Where-Object { $_.n -gt $open.n -and -not $_.listVisible })
        if (-not $hid) { $problems += 'the playlist never hid in the whole run: auto-hide was not in force, so the case tested nothing' }
        $problems
    }

    # #4279 item 5: wheel notches over the open edit and then over the list must neither end the edit nor
    # change the volume. The control: the same notches over the video do change it.
    function Test-PwEditWheel {
        param($Job)
        Set-StrictMode -Off   # a run that went wrong lacks states and fields; that is a failure to report, not an error
        $open = Get-PwState $Job 'editOpen'; $over = Get-PwState $Job 'overEdit'
        if (-not (Test-EditOpen $open)) { return @('the inline edit never opened') }
        if ($over.under -ne 'Edit') { return @("the pointer was not over the edit for the wheel (it was over '$($over.under)')") }
        $problems = @()
        $v0 = Get-PwState $Job 'beforeWheelVideo'; $v1 = Get-PwState $Job 'afterWheelVideo'
        if (-not $v0 -or -not $v1 -or $v1.volume -ge $v0.volume) { $problems += "the wheel over the video did not lower the volume ($($v0.volume) to $($v1.volume)): the wheel reached nothing, so the case tested nothing" }
        foreach ($where in 'Edit', 'List') {
            $states = @(0..2 | ForEach-Object { Get-PwState $Job "wheel$where$_" } | Where-Object { $_ })
            if (-not $states) { if (-not $problems) { $problems += "no wheel was sent over the $($where.ToLower())" }; continue }
            if ($where -eq 'List') {
                $ol = Get-PwState $Job 'overList'
                if ($ol.under -ne 'SysListView32') { $problems += "the pointer was not over the list for the wheel (it was over '$($ol.under)')"; continue }
            }
            $first = @($states | Where-Object { -not (Test-EditOpen $_) })[0]
            if ($first) { $problems += "a wheel notch over the $($where.ToLower()) ended the inline edit ($($first.tag)) (#4279 item 5)" }
            $moved = @($states | Where-Object { $_.volume -ne $open.volume })[0]
            if ($moved) { $problems += "a wheel notch over the $($where.ToLower()) changed the volume from $($open.volume) to $($moved.volume) ($($moved.tag)) (#4279 item 5)" }
        }
        $problems
    }

    # #4279 item 6: the top-left corner dragged inwards past the minimum size with a fixed aspect ratio. The
    # dragged corner may stop where it likes; the opposite edges, right and bottom, must not move at all.
    function Test-PwResize {
        param($Job)
        Set-StrictMode -Off   # a run that went wrong lacks states and fields; that is a failure to report, not an error
        $start = Get-PwState $Job 'start'; $held = Get-PwState $Job 'endHeld'
        $rects = @($Job.Run.rects)
        if ($rects.Count -lt 20) { return @("only $($rects.Count) sizing samples were recorded") }
        if ($held.captureClass -ne 'MediaPlayerClassicW') { return @("the button press on the corner did not start a sizing loop (capture '$($held.captureClass)')") }
        $last = $rects[-1]
        if ($last.R - $last.L -gt $start.main.R - $start.main.L - 100) { return @('the window hardly shrank: the drag did not size it') }
        $worst = $rects | Sort-Object { [math]::Max([math]::Abs($_.R - $start.main.R), [math]::Abs($_.B - $start.main.B)) } -Descending | Select-Object -First 1
        $drift = [math]::Max([math]::Abs($worst.R - $start.main.R), [math]::Abs($worst.B - $start.main.B))
        if ($drift -gt 1) { return @("the anchored edges moved: right $($start.main.R) to $($worst.R), bottom $($start.main.B) to $($worst.B) at sample $($worst.i) of $($rects.Count), pointer at $($worst.px),$($worst.py) (#4279 item 6)") }
        # No drift only means something if the window was held at its minimum with the pointer well past it.
        # (A drifting window follows the pointer, so this is checked after the drift, not before.)
        if ($last.px -le $last.L + 20) { return @('the pointer never got past the window''s minimum size, so the case tested nothing') }
        @()
    }

    # A playlist row's name, as a screen rectangle: right of the owner-drawn row number, inside the label.
    function Get-NameArea {
        param($State, [int] $Row)
        $it = @($State.items | Where-Object { $_.i -eq $Row })[0]
        if (-not $it -or $it.label.R -le $it.label.L) { return $null }
        @{ L = $it.label.L + 20; T = $it.bounds.T + 3; R = [math]::Min($it.label.R, $it.label.L + 120); B = $it.bounds.B - 3 }
    }

    # #4279 item 9: row 0 being renamed while the clip on it ends and row 1 starts playing. Row 1 must be
    # drawn with its name. The control: the same measure finds row 1's name before the switch.
    function Test-PwPlayingRename {
        param($Job)
        Set-StrictMode -Off   # a run that went wrong lacks states and fields; that is a failure to report, not an error
        $open = Get-PwState $Job 'editOpen'; $sw = Get-PwState $Job 'switchedWithEdit'
        if (-not (Test-EditOpen $open)) { return @('the inline edit never opened') }
        if ($open.title -notlike '*alpha*') { return @("row 0 was not playing when the edit opened (title '$($open.title)')") }
        if ($sw.title -notlike '*bravo*') { return @("row 1 never started playing (title '$($sw.title)')") }
        if (-not (Test-EditOpen $sw)) { return @('the edit was gone before row 1 started playing, so nothing was tested') }
        $a0 = Get-NameArea $open 1; $a1 = Get-NameArea $sw 1
        if (-not $a0 -or -not $a1) { return @('no label rectangle for row 1') }
        $ink0 = Get-InkPixels $Job.Dir $open $a0.L $a0.T $a0.R $a0.B
        $ink1 = Get-InkPixels $Job.Dir $sw $a1.L $a1.T $a1.R $a1.B
        Note Gray "      row 1 name: $ink0 text pixels before the switch, $ink1 after"
        if ($ink0 -lt 30) { return @("only $ink0 text pixels in row 1's name before the switch: the measure cannot see a name here") }
        if ($ink1 -lt 30) { return @("row 1 started playing with row 0 being renamed and was drawn without its name ($ink1 text pixels) (#4279 item 9)") }
        @()
    }

    # #4279 item 1: the web interface moves playback from row 0 to row 1. Both rows must be drawn as a
    # forced redraw of the list draws them. The control: row 0 does look different afterwards.
    function Test-PwWebIndex {
        param($Job)
        Set-StrictMode -Off   # a run that went wrong lacks states and fields; that is a failure to report, not an error
        $before = Get-PwState $Job 'before'; $web = Get-PwState $Job 'afterWeb'; $ref = Get-PwState $Job 'afterRedraw'
        if ($Job.Run.webStatus -ne 200) { return @("the web interface did not answer the command (status '$($Job.Run.webStatus)')") }
        if ($before.title -notlike '*bravo*' -or $web.title -notlike '*charlie*') { return @("playback did not move from row 0 to row 1 (title '$($before.title)', then '$($web.title)')") }
        $problems = @()
        $rows = @{}
        foreach ($i in 0, 1) { $rows[$i] = @($ref.items | Where-Object { $_.i -eq $i })[0].bounds }
        $moved = Get-RowDifference $Job.Dir $before $ref $rows[0]
        if ($moved -lt 100) { return @("row 0 looks the same before and after the switch ($moved px): the playing mark cannot be seen, so nothing was tested") }
        foreach ($i in 0, 1) {
            $d = Get-RowDifference $Job.Dir $web $ref $rows[$i]
            Note Gray "      row ${i}: $d px differ from a forced redraw"
            if ($d -gt 20) { $problems += "row $i was not repainted after the web interface set the index: $d px differ from a forced redraw (#4279 item 1)" }
        }
        $problems
    }

    # #4279 item 10: the playlist and the Edit List editor docked in one zone, the playlist's inline edit
    # open, the pointer away past the auto-hide delay. Hiding the editor would move the playlist and end
    # the edit, so the whole zone must stay where it was. The control: both hide once the edit is cancelled.
    function Test-PwZone {
        param($Job)
        Set-StrictMode -Off   # a run that went wrong lacks states and fields; that is a failure to report, not an error
        $open = Get-PwState $Job 'editOpen'; $left = Get-PwState $Job 'leftPanel'; $after = Get-PwState $Job 'afterDelay'; $esc = Get-PwState $Job 'afterEscDelay'
        if (-not (Test-EditOpen $open)) { return @('the inline edit never opened') }
        if (-not $open.panels.edl.visible) { return @('the Edit List editor was not shown') }
        if (Test-OverPanel $left) { return @("the pointer did not leave the panel (it was over '$($left.under)')") }
        $problems = @()
        if (-not (Test-EditOpen $after)) { $problems += "with the pointer off the zone the inline edit was gone (edit open $($after.edit -ne 0), list shown $($after.listVisible)) (#4279 items 3, 10)" }
        foreach ($p in 'edl', 'playlist') {
            $a = $open.panels.$p; $b = $after.panels.$p
            if (-not $b.visible) { $problems += "the $p panel was hidden with the playlist's edit open (#4279 item 10)" }
            elseif ($a.rect.L -ne $b.rect.L -or $a.rect.R -ne $b.rect.R) { $problems += "the $p panel moved from $($a.rect.L)..$($a.rect.R) to $($b.rect.L)..$($b.rect.R) with the playlist's edit open (#4279 item 10)" }
        }
        if ($esc.panels.edl.visible -or $esc.panels.playlist.visible) { $problems += 'the zone never hid once the edit was cancelled: auto-hide was not in force, so the case tested nothing' }
        $problems
    }

    # --- cases ------------------------------------------------------------------

    # 1. The controls. 101 is a plain comctl32 combo; 105 is the same combo, invalidated on mouse-leave.
    if (-not (Wanted 'control-plain-windows-combo', 'control-harness-detects-echo')) {
    } elseif ($combocase) {
        $c = Invoke-ComboJob -Name 'control' -Exe 'C:\mpc-test\mouse\combocase.exe' -TopClass 'ComboCase' -ComboIds 101, 105 -DelaysMs ($quickDelays + $referenceDelay)
        Complete-Case 'control-plain-windows-combo' (Test-ComboHover $c 101)
        $control = @(Test-ComboHover $c 105 -ExpectEcho)
        Complete-Case 'control-harness-detects-echo' $control
        if ($control.Count) { Note Yellow 'the harness did not reproduce a known echo on this target, so a pass below proves nothing' }
    } else {
        $skipped += 2
        Note Yellow 'controls not run: no Visual Studio C++ toolset to build combocase.exe with; the player cases below are unproven without them'
    }

    # 2. The player, in both themes: the defect of #4276 was in neither's painting but in an invalidate both
    #    share, so one theme passing says nothing about the other.
    foreach ($theme in @{ Name = 'modern'; Value = 1 }, @{ Name = 'classic'; Value = 0 }) {
        if (-not (Wanted "combo-hover-keeps-selected-item-$($theme.Name)", "combo-click-selects-item-$($theme.Name)")) { continue }
        $ini = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nMPCTheme=$($theme.Value)`r`nModernThemeMode=0`r`nLastUsedPage=$idThemePage`r`nOSDFont=Calibri`r`n"
        $c = Invoke-ComboJob -Name "player-$($theme.Name)" -Exe 'C:\mpc-test\mouse\player\mpc-hc64.exe' -TopClass 'MediaPlayerClassicW' `
                 -PostCommand $idOptions -DialogTitle 'Options' -ComboIds $idFontCombo, $idSeekbarCombo `
                 -DelaysMs ($quickDelays + $referenceDelay) -IniText $ini -Pick
        Complete-Case "combo-hover-keeps-selected-item-$($theme.Name)" (Test-ComboHover $c $idFontCombo, $idSeekbarCombo)
        Complete-Case "combo-click-selects-item-$($theme.Name)" (Test-ComboPick $c $idFontCombo, $idSeekbarCombo)
    }

    # 3-4. The playlist under real input. One job drives both cases in one player instance: type-to-find
    #    (54b5aaa66b, c215310313; #3844) and a click on the time column that must not open an in-place
    #    editor holding the time (419dadc920; #3885 item 1). LoopMode=0 and AfterPlayback=0 so nothing
    #    advances by itself. The guest script's header has the reasoning for each assertion.
    if (-not (Wanted 'playlist-type-to-find', 'playlist-click-time-column-no-edit', 'playlist-type-to-find-uppercase')) {
    } elseif ($havePlaylistMedia -and $haveLav) {
        $plIni = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nAllowMultipleInstances=0`r`nLoop=0`r`nLoopMode=0`r`nAfterPlayback=0`r`nShowOSD=0`r`n`r`n[ToolBars\Playlist]`r`nVisible=1`r`n"
        $argLine = (@('alpha', 'bravo', 'charlie', 'delta', 'doge', 'echo') | ForEach-Object { '"C:\mpc-test\mouse\media\pl\{0}.mkv"' -f $_ }) -join ' '
        $c = Invoke-PlaylistJob -Name 'playlist-input' -ArgumentLine "$argLine /play" -IniText $plIni
        Complete-Case 'playlist-type-to-find' (Test-PlaylistTypeToFind $c)
        Complete-Case 'playlist-click-time-column-no-edit' (Test-PlaylistTimeColumn $c)
        Complete-Case 'playlist-type-to-find-uppercase' (Test-PlaylistTypeToFindUppercase $c)
    } else {
        $skipped += 3
        $why = @()
        if (-not $havePlaylistMedia) { $why += 'no media\pl-clip.mkv and no ffmpeg on PATH to make one' }
        if (-not $haveLav) { $why += "no LAVFilters64 beside the player ($playerDir)" }
        Note Yellow "playlist cases not run: $($why -join '; ')"
    }

    # 5. The Keys page of Options: a double-click on a key entry's hotkey cell must open the in-place
    #    hotkey editor (#3853, f17f348494). It plays nothing, so it runs even when the playlist cases are
    #    skipped, in its own player instance. The same run presses Esc in the RemoteCmd and RepCnt editors,
    #    which must cancel the edit.
    if (Wanted 'keys-double-click-edits', 'keys-esc-cancels-text-edit') {
        $keysIni = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nLastUsedPage=$idKeysPage`r`n"
        $c = Invoke-KeysJob -Name 'keys-edit' -IniText $keysIni
        if (Wanted 'keys-double-click-edits') { Complete-Case 'keys-double-click-edits' (Test-KeysEdit $c) }
        if (Wanted 'keys-esc-cancels-text-edit') { Complete-Case 'keys-esc-cancels-text-edit' (Test-KeysEsc $c) }
    }

    # 5b. The Shaders page of Options: Save and Delete after the selected preset's name is typed over
    #     (ledger 129). Plays nothing; its own player instance through the Keys job's shape.
    if (Wanted 'shader-preset-retype-save-delete') {
        $spIni = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nLastUsedPage=$idShadersPage`r`n`r`n" +
                 "[Dialogs\DebugShaders]`r`nFirstRun=0`r`n`r`n" +
                 "[Shaders\Presets]`r`n0=alpha`r`nPreResize0=`r`nPostResize0=`r`n1=bravo`r`nPreResize1=`r`nPostResize1=`r`n2=delta`r`nPreResize2=`r`nPostResize2=`r`n"
        $c = Invoke-KeysJob -Name 'shader-presets' -IniText $spIni -Script 'Run-ShaderPresetCase.guest.ps1' -Extra @{ ComboId = $idPresetCombo; SaveId = $idPresetSave; DeleteId = $idPresetDelete }
        Complete-Case 'shader-preset-retype-save-delete' (Test-ShaderPresets $c)
    }

    # 5c. Options > External Filters > Add Media Type: the Select Media Type dialog must store the type
    #     its box shows, after a typed GUID replaces a picked entry (ledger 132). Plays nothing; its own
    #     player instance through the Keys job's shape. AVI Splitter is in quartz.dll on every guest.
    if (Wanted 'media-type-typed-guid-stored') {
        $avi = '{1B544C20-FD0B-11CE-8C63-00AA0044B51E}'
        $mtIni = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nLastUsedPage=$idExtFiltPage`r`n`r`n" +
                 "[Filters\x64\0000]`r`nSourceType=0`r`nEnabled=1`r`nName=AVI Splitter`r`nCLSID=$avi`r`n" +
                 "DisplayName=@device:sw:{083863F1-70DE-11D0-BD40-00A0C911CE86}\$avi`r`nLoadType=0`r`nMerit=6291456`r`n"
        $c = Invoke-KeysJob -Name 'media-type' -IniText $mtIni -Script 'Run-MediaTypeCase.guest.ps1' -Extra @{ ListId = $idExtFiltList; AddTypeId = $idAddMajorType; ComboId = $idMediaTypeCb; ClosedGuid = $mtClosedGuid; DroppedGuid = $mtDroppedGuid }
        Complete-Case 'media-type-typed-guid-stored' (Test-MediaTypes $c)
    }

    # The Options/theme case (theme 14b), one guest script driven through Invoke-OptionsThemeJob;
    #    Run-OptionsThemeCase.guest.ps1's header says what the unfixed build does. The theme
    #    is set through the ini like the combo cases do (MPCTheme, ModernThemeMode: 0 = Dark, 1 =
    #    Light).
    $themeIds = @{
        D3D9Check = $idD3D9Check; D3D9Combo = $idD3D9Combo; VidRndCombo = $idVidRndCombo
        GearButton = $idButton1; ResetButton = $idResetButton; ModalTitle = 'Video Renderer Settings'
    }

    # 6. With one display adapter the D3D9 render device selection is hidden, and stays hidden
    #    when the page enables/disables controls (#4033, 0654c07e01). Modern Dark.
    if (Wanted 'options-d3d9-device-hidden-on-one-adapter') {
        $d3d9Ini = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nMPCTheme=1`r`nModernThemeMode=0`r`nLastUsedPage=$idOutputPage`r`n"
        $c = Invoke-OptionsThemeJob -Name 'options-d3d9' -Case 'd3d9' -ArgumentLine '' -IniText $d3d9Ini -Ids $themeIds
        if ($c.Run.d3d9Adapters -gt 1) {
            $skipped++
            Note Yellow "options-d3d9-device-hidden-on-one-adapter not testable here: the guest has $($c.Run.d3d9Adapters) D3D9 adapters, the controls are only hidden with one"
        } else {
            Complete-Case 'options-d3d9-device-hidden-on-one-adapter' (Test-OptionsD3D9Hidden $c)
        }
    }

    # 6b. "Rounded corners" follows the Border Style radios and its click alone enables Apply (#4361),
    #     in each theme, since the themed check box draws its own disabled state.
    $subStyleIds = @{ Radio1 = $idRadio1; Radio2 = $idRadio2; RoundedBox = $idRoundedBox; Apply = 12321 }   # ID_APPLY_NOW, afxres.h
    foreach ($v in @(
            @{ Name = 'dark'; Theme = "MPCTheme=1`r`nModernThemeMode=0" }
            @{ Name = 'light'; Theme = "MPCTheme=1`r`nModernThemeMode=1" }
            @{ Name = 'classic'; Theme = 'MPCTheme=0' })) {
        $name = "options-rounded-box-checkbox-$($v.Name)"
        if (Wanted $name) {
            $ini = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`n$($v.Theme)`r`nLastUsedPage=$idSubStylePage`r`n"
            Complete-Case $name (Test-RoundedBoxCheckbox (Invoke-OptionsThemeJob -Name $name -Case 'substyle' -ArgumentLine '' -IniText $ini -Ids $subStyleIds))
        }
    }

    # 6c. The default style's alpha sliders draw their thumb at their position on every open of the page,
    #     not only the first (#4384). The shadow alpha 0xad puts that slider at 82 of 0..255, a value at or
    #     under 100 being what the unfixed build drew in the wrong place. Modern Dark, as the report was.
    if (Wanted 'options-alpha-slider-thumb-on-reopen') {
        $style = '20;20;10;18;2;1;2.000000;2.000000;4.000000;4.000000;0xffffff;0x00ffff;0x000000;0x000000;0x00;0x00;0x80;0xad;1;Arial;18.000000;100.000000;100.000000;0.000000;700;0;0;0;0;0.000000;0.000000;0.000000;0.000000;0'
        $ini = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nMPCTheme=1`r`nModernThemeMode=0`r`nLastUsedPage=$idSubStylePage`r`nSPDefaultStyle=$style`r`n"
        $alphaIds = @{
            Sliders = @((Get-ResourceId 'IDC_SLIDER1' 11020), (Get-ResourceId 'IDC_SLIDER2' 11021), (Get-ResourceId 'IDC_SLIDER3' 11022), (Get-ResourceId 'IDC_SLIDER4' 11023))
            Rounds  = 5
        }
        Complete-Case 'options-alpha-slider-thumb-on-reopen' (Test-AlphaSliderThumbs (Invoke-OptionsThemeJob -Name 'options-alpha-thumb' -Case 'alphathumb' -ArgumentLine '' -IniText $ini -Ids $alphaIds))
    }

    # 7. The controls the player injects into the Windows file dialogs, under Windows dark mode (#4281,
    #    bb78c2c0fe). One job, five launches of the player, each from its own ini; the guest script's header
    #    says what the unfixed build did in each. ModernThemeMode=2 follows Windows (dark, here);
    #    ModernThemeStyle 1 = Windows 10, 2 = Windows 11. The guest turns dark mode on for the duration.
    $fdNames = @('foreground', 'background', 'minimized', 'win11style', 'themeoff')
    if (Wanted ($fdNames | ForEach-Object { "filedialog-injected-themed-$_" })) {
        function FdIni { param([int] $Theme, [int] $Style) "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nMPCTheme=$Theme`r`nModernThemeMode=2`r`nModernThemeStyle=$Style`r`n" }
        $fdVariants = @(
            @{ Name = 'foreground'; Mode = 'foreground'; IniText = (FdIni 1 1) }
            @{ Name = 'background'; Mode = 'background'; IniText = (FdIni 1 1) }
            @{ Name = 'minimized';  Mode = 'minimized';  IniText = (FdIni 1 1) }
            @{ Name = 'win11style'; Mode = 'foreground'; IniText = (FdIni 1 2) }
            @{ Name = 'themeoff';   Mode = 'foreground'; IniText = (FdIni 0 1) }
        )
        $c = Invoke-FileDialogThemeJob -Name 'filedialog-theme' -Variants $fdVariants
        if ($c.Run.osBuild -lt 22000) {
            Note Yellow "target is Windows build $($c.Run.osBuild): on Windows 10 the old hook still fired with the player inactive, so background and minimized passed the unfixed build there; only Windows 11 reproduced #4281 part 1"
        }
        foreach ($name in $fdNames) {
            Complete-Case "filedialog-injected-themed-$name" (Test-FileDialogInjectedThemed $c $name)
        }
    }

    # 8. The status bar's audio channel icon in the modern theme, Audio Info off: the speaker with the
    #    channel count after it, and a tooltip over it with what Audio Info would have shown (#4257). One
    #    launch per clip. The channels are as ChannelsToStr writes them: mono, 2.0, 5.1.
    #    The classic theme keeps its bitmaps and gets the same tooltip, checked with the stereo clip.
    $tipCases = @{ 1 = 'mono'; 2 = '2.0'; 6 = '5.1' }
    if (Wanted ((1, 2, 6 | ForEach-Object { "status-audio-tooltip-$($_)ch" }) + 'status-audio-tooltip-classic')) {
        if (-not $haveAudioClips) {
            Note Yellow 'status-audio-tooltip-* not run: the audio clips could not be made (ffmpeg missing?)'
        } else {
            function TipIni { param([int] $Theme) "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nShowOSD=0`r`nLoop=1`r`nMPCTheme=$Theme`r`nModernThemeMode=0`r`nModernThemeStyle=2`r`nShowAudioFormatInStatusbar=0`r`n" }
            foreach ($n in 1, 2, 6) {
                $name = "status-audio-tooltip-$($n)ch"
                if (-not (Wanted $name)) { continue }
                $c = Invoke-StatusTipJob -Name $name -Clip $audioClips[$n] -IniText (TipIni 1)
                Complete-Case $name (Test-StatusTip $c $tipCases[$n])
            }
            if (Wanted 'status-audio-tooltip-classic') {
                $c = Invoke-StatusTipJob -Name 'status-audio-tooltip-classic' -Clip $audioClips[2] -IniText (TipIni 0)
                Complete-Case 'status-audio-tooltip-classic' (Test-StatusTip $c '2.0')
            }
        }
    }

    # The fullscreen frame job (#4330): one launch of the player, Run-FullscreenFrameCase recording the screen
    # while it toggles fullscreen. Same scheduled-task shape as the others.
    function Invoke-FullscreenFrameJob {
        param([string] $Name, [string] $IniText)
        $guestOut = "C:\mpc-test\mouse\out\$Name"
        $jobJson = @{
            Exe = 'C:\mpc-test\mouse\player\mpc-hc64.exe'; Clip = 'C:\mpc-test\mouse\pw-long.mkv'; Ffmpeg = 'C:\mpc-test\mouse\ffmpeg.exe'
            OutDir = $guestOut; Fps = 60; Rounds = 5; DwellMs = 2000; Window = @{ X = 60; Y = 60; W = 900; H = 600 }
        } | ConvertTo-Json -Depth 4
        $json = Invoke-Command -Session $session -ArgumentList $jobJson, $guestOut, $IniText, $consoleUser {
            param($job, $out, $iniText, $user)
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64, ffmpeg -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $out) { Remove-Item $out -Recurse -Force }
            New-Item -ItemType Directory $out | Out-Null
            & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
            Get-ChildItem 'C:\mpc-test\mouse\player' -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
            [IO.File]::WriteAllText('C:\mpc-test\mouse\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)
            [IO.File]::WriteAllText('C:\mpc-test\mouse\job.json', $job)

            $taskArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\mouse\Run-FullscreenFrameCase.guest.ps1 -Job C:\mpc-test\mouse\job.json'
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcMouseCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcMouseCase'
            $deadline = (Get-Date).AddSeconds(180)
            while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
            Start-Sleep -Seconds 1
            Unregister-ScheduledTask -TaskName 'MpcMouseCase' -Confirm:$false
            Get-Process mpc-hc64, ffmpeg -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
        }
        if (-not $json) { throw "job $Name produced no result on the guest" }
        $local = Join-Path $OutDir $Name
        if (Test-Path $local) { Get-ChildItem $local -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
        New-Item -ItemType Directory -Force $local | Out-Null
        Copy-Item -FromSession $session "$guestOut\*" -Destination $local -Force
        $run = $json | ConvertFrom-Json
        if ($run.error) { throw "job $Name failed on the guest: $($run.error)" }
        [pscustomobject]@{ Run = $run; Dir = $local }
    }

    # The recorded frames that show the basic frame's left border where the window stood. The border is a
    # light steel blue around (186,209,234), which is in neither the dark nor the light theme, the Windows
    # 10/11 frame, the wallpaper nor the clip. A frame counts when a quarter of a 14 px wide strip over the
    # window's left edge is that colour. The whole recording is read: gdigrab starts capturing a variable
    # while after it is launched, so the guest's event times do not place a toggle in the video.
    function Get-BasicFrames {
        param($Job)
        $w = $Job.Run.window
        $x = $w[0] - 2; $y = $w[1] + 40; $sw = 14; $sh = $w[3] - $w[1] - 80
        $raw = Join-Path $Job.Dir 'strip.rgb'
        & $ffmpegExe -hide_banner -loglevel error -y -i (Join-Path $Job.Dir 'rec.mkv') -fps_mode passthrough -vf "crop=$($sw):$($sh):$($x):$($y),format=rgb24" -f rawvideo $raw
        $bytes = [IO.File]::ReadAllBytes($raw)
        [IO.File]::Delete($raw)
        $fb = $sw * $sh * 3
        $hits = [System.Collections.Generic.List[int]]::new()
        for ($f = 0; ($f + 1) * $fb -le $bytes.Length; $f++) {
            $n = 0
            # every other row is plenty for a quarter of the strip
            for ($row = 0; $row -lt $sh; $row += 2) {
                $o = $f * $fb + $row * $sw * 3
                for ($i = $o; $i -lt $o + $sw * 3; $i += 3) {
                    $r = $bytes[$i]; $g = $bytes[$i + 1]; $b = $bytes[$i + 2]
                    if ($r -ge 140 -and $r -le 205 -and $g -ge 170 -and $g -le 225 -and $b -ge 200 -and $b -le 245 -and $b -gt $r + 25) { $n++ }
                }
            }
            if ($n * 8 -ge $sw * $sh) { $hits.Add($f) }
        }
        [pscustomobject]@{ Frames = [int]($bytes.Length / $fb); Hits = $hits }
    }

    function Test-NoBasicFrame {
        param($Job)
        $p = @()
        $scr = $Job.Run.screen
        if (-not (Test-Path (Join-Path $Job.Dir 'rec.mkv'))) { return @('no recording came back from the guest') }
        # Every round must really have gone fullscreen and come back, or no flash is no evidence.
        foreach ($r in $Job.Run.rounds) {
            if ($r.fullscreen[2] - $r.fullscreen[0] -ne $scr[0] -or $r.fullscreen[3] - $r.fullscreen[1] -ne $scr[1]) { $p += "round $($r.round) never covered the screen: $($r.fullscreen -join ',')" }
            if (($r.windowed -join ',') -ne ($Job.Run.window -join ',')) { $p += "round $($r.round) came back to $($r.windowed -join ',') instead of $($Job.Run.window -join ',')" }
        }
        $c = Get-BasicFrames $Job
        if ($c.Frames -lt 300) { $p += "only $($c.Frames) frames recorded" }
        if ($c.Hits.Count) { $p += "the basic frame showed in $($c.Hits.Count) of $($c.Frames) recorded frames (frames $($c.Hits -join ','))" }
        $p
    }

    # 9. The player window, its docked panels and the playlist's inline edit under real input (#4279). One
    #    launch per case; Run-PlayerWindowCase.guest.ps1's header says what the unfixed build did in each.
    #    HideWindowedControls=1 is auto-hide in a window, where the panels hide like fullscreen's do.
    $media = 'C:\mpc-test\mouse\media\pw'
    $pwCases = [ordered]@{
        'playlist-edit-survives-autohide' = @{ Job = @{ Case = 'edit-leave'; AutoHide = $true; Files = @("$media\charlie.mkv") }; Ini = @{ HideWindowedControls = 1 } }
        'playlist-edit-drag-survives-autohide' = @{ Job = @{ Case = 'edit-drag'; AutoHide = $true; Files = @("$media\charlie.mkv") }; Ini = @{ HideWindowedControls = 1 } }
        'playlist-edit-drag-survives-autohide-fullscreen' = @{ Job = @{ Case = 'edit-drag'; Fullscreen = $true; AutoHide = $true; Files = @("$media\charlie.mkv") }; Ini = @{} }
        'playlist-edit-wheel-keeps-edit-and-volume' = @{ Job = @{ Case = 'edit-wheel'; Files = @("$media\charlie.mkv") }; Ini = @{} }
        'window-resize-below-minimum-no-drift' = @{ Job = @{ Case = 'resize'; Files = @("$media\charlie.mkv"); Window = @{ X = 40; Y = 40; W = 900; H = 600 }; Step = 4; Steps = 140 }; Ini = @{ LimitWindowProportions = 1 } }
        'playlist-playing-item-drawn-while-renaming' = @{ Job = @{ Case = 'playing-rename'; Files = @("$media\alpha.mkv", "$media\bravo.mkv") }; Ini = @{} }
        'playlist-web-index-repaints' = @{ Job = @{ Case = 'web-index'; Files = @("$media\bravo.mkv", "$media\charlie.mkv"); WebPort = 13579 }; Ini = @{ EnableWebServer = 1; WebServerPort = 13579; WebServerLocalhostOnly = 1 } }
        'panel-zone-holds-while-editing' = @{
            Job = @{ Case = 'edit-leave'; AutoHide = $true; Files = @("$media\charlie.mkv"); PostCommands = @($idViewEdl)
                     Panels = @(@{ Name = 'playlist'; Id = $idViewPlaylist }, @{ Name = 'edl'; Id = $idViewEdl }) }
            # EnableEDLEditor: without it the command asks "Do you want to activate the EDL editor?" first.
            Ini = @{ HideWindowedControls = 1; EnableEDLEditor = 1 }
        }
    }
    if (-not (Wanted @($pwCases.Keys))) {
    } elseif ($havePwMedia -and $haveLav) {
        foreach ($name in $pwCases.Keys) {
            if (-not $Case -or ($Case | Where-Object { $name -like $_ })) {
                $c = Invoke-PlayerWindowJob -Name $name -Job $pwCases[$name].Job -IniText (PwIni $pwCases[$name].Ini)
                $problems = switch ($pwCases[$name].Job.Case) {
                    'edit-leave'     { if ($name -like 'panel-zone-*') { Test-PwZone $c } else { Test-PwEditLeave $c } }
                    'edit-drag'      { Test-PwEditDrag $c -Fullscreen:([bool]$pwCases[$name].Job['Fullscreen']) }
                    'edit-wheel'     { Test-PwEditWheel $c }
                    'resize'         { Test-PwResize $c }
                    'playing-rename' { Test-PwPlayingRename $c }
                    'web-index'      { Test-PwWebIndex $c }
                }
                Complete-Case $name $problems
            } else { $skipped++ }
        }
    } else {
        $skipped += $pwCases.Count
        $why = @()
        if (-not $havePwMedia) { $why += 'no media\pw-*.mkv and no ffmpeg on PATH to make them' }
        if (-not $haveLav) { $why += "no LAVFilters64 beside the player ($playerDir)" }
        Note Yellow "player window cases not run: $($why -join '; ')"
    }

    # 10. No Vista/7 basic frame across fullscreen toggles (#4330). Five round trips by real double-clicks
    #     with the screen recorded; Run-FullscreenFrameCase.guest.ps1's header says what the unfixed build
    #     did. The first entry after launch never showed it, the later ones and some exits did.
    $ffNames = 'dark', 'themeoff' | ForEach-Object { "fullscreen-toggle-no-basic-frame-$_" }
    if (-not (Wanted $ffNames)) {
    } elseif ($havePwMedia -and $haveLav -and $ffmpegExe) {
        foreach ($name in $ffNames) {
            if (-not (Wanted $name)) { $skipped++; continue }
            $theme = if ($name -like '*-dark') { @{ MPCTheme = 1; ModernThemeMode = 0 } } else { @{ MPCTheme = 0 } }
            $c = Invoke-FullscreenFrameJob -Name $name -IniText (PwIni ($theme + @{ Loop = 1 }))
            Complete-Case $name (Test-NoBasicFrame $c)
        }
    } else {
        $skipped += $ffNames.Count
        $why = @()
        if (-not $havePwMedia) { $why += 'no media\pw-long.mkv' }
        if (-not $haveLav) { $why += "no LAVFilters64 beside the player ($playerDir)" }
        if (-not $ffmpegExe) { $why += 'no ffmpeg on PATH to record and read the screen' }
        Note Yellow "fullscreen frame cases not run: $($why -join '; ')"
    }

    # The menus rebuilt with a menu open (#4257); Run-MenuReloadCase.guest.ps1's header says what the unfixed
    # build did. The same rebuild with the menu closed is the control: it passed on the unfixed build too.
    $mrCases = [ordered]@{ 'menu-reload-while-open' = $true; 'menu-reload-while-closed' = $false }
    if (-not (Wanted @($mrCases.Keys))) {
    } elseif ($havePwMedia -and $haveLav) {
        foreach ($name in @($mrCases.Keys)) {
            if (-not (Wanted $name)) { $skipped++; continue }
            $guestOut = "C:\mpc-test\mouse\out\$name"
            $job = @{ Case = $name; Exe = 'C:\mpc-test\mouse\player\mpc-hc64.exe'; Clip = 'C:\mpc-test\mouse\media\pw\bravo.mkv'; OutDir = $guestOut; MenuOpen = $mrCases[$name]; Rounds = 6 } | ConvertTo-Json
            $json = Invoke-Command -Session $session -ArgumentList $job, $guestOut, (PwIni), $consoleUser {
                param($job, $out, $iniText, $user)
                $ErrorActionPreference = 'Continue'
                Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
                if (Test-Path $out) { Remove-Item $out -Recurse -Force }
                New-Item -ItemType Directory $out | Out-Null
                & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
                Get-ChildItem 'C:\mpc-test\mouse\player' -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
                Remove-Item 'C:\mpc-test\mouse\player\default.mpcpl' -Force -ErrorAction SilentlyContinue
                [IO.File]::WriteAllText('C:\mpc-test\mouse\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)
                [IO.File]::WriteAllText('C:\mpc-test\mouse\job.json', $job)
                $taskArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\mouse\Run-MenuReloadCase.guest.ps1 -Job C:\mpc-test\mouse\job.json'
                $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
                $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
                Register-ScheduledTask -TaskName 'MpcMouseCase' -Action $action -Principal $principal -Force | Out-Null
                Start-ScheduledTask -TaskName 'MpcMouseCase'
                $deadline = (Get-Date).AddSeconds(150)
                while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
                Start-Sleep -Seconds 1
                Unregister-ScheduledTask -TaskName 'MpcMouseCase' -Confirm:$false
                Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
                if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
            }
            if (-not $json) { Complete-Case $name "the case produced no result on the guest"; continue }
            $local = Join-Path $OutDir $name
            if (Test-Path $local) { Get-ChildItem $local -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
            New-Item -ItemType Directory -Force $local | Out-Null
            Copy-Item -FromSession $session "$guestOut\*" -Destination $local -Force
            $r = $json | ConvertFrom-Json
            $problems = @()
            if ($r.error) { $problems += "guest: $($r.error)" }
            if ($r.crashBox) { $problems += "crashed: $(($r.crashBox -replace '\s+', ' ').Substring(0, [Math]::Min(170, ($r.crashBox -replace '\s+', ' ').Length)))" }
            elseif ($r.exited -and $r.exitCode -ne 0) { $problems += ('exit code 0x{0:X8} in round {1}' -f [uint32]([int64]$r.exitCode -band 0xFFFFFFFF), ($r.rounds + 1)) }
            elseif (-not $r.exited) { $problems += 'the player did not exit' }
            # Only a run that got through can vouch for its reloads and for the menu having been open.
            if (-not $problems) {
                if ($r.reloads -lt $r.rounds -or $r.rounds -lt 6) { $problems += "only $($r.reloads) of $($r.rounds) rounds changed the menu handle, so the rebuild did not run" }
                if ($mrCases[$name] -and $r.inMenuWhenSent -lt $r.rounds) { $problems += "the menu was open for only $($r.inMenuWhenSent) of $($r.rounds) rounds" }
            }
            Complete-Case $name $problems
        }
    } else {
        $skipped += $mrCases.Count
        $why = @()
        if (-not $havePwMedia) { $why += 'no media\pw-long.mkv' }
        if (-not $haveLav) { $why += "no LAVFilters64 beside the player ($playerDir)" }
        Note Yellow "menu reload cases not run: $($why -join '; ')"
    }

    # The submenus the player fills when they open: Favorites from the profile's favorites, File > Recent
    # Files from the media history. Run-MenuContentCase.guest.ps1 opens them with real keys and reads the
    # popup's items; the classic theme keeps the item strings readable from outside the player.
    $mcCases = [ordered]@{ 'favorites-menu-lists-favorites' = 'favorites'; 'recent-menu-lists-history' = 'recent' }
    if (-not (Wanted @($mcCases.Keys))) {
    } elseif ($havePwMedia -and $haveLav) {
        $mcClip = 'C:\mpc-test\mouse\media\pw\bravo.mkv'
        $mcIni = (PwIni @{ MPCTheme = 0; KeepHistory = 1 }) +
            "[Favorites\Files]`r`nName0=fav alpha;0;0;C:\mpc-test\mouse\media\pw\alpha.mkv`r`nName1=fav beta;0;0;$mcClip`r`n" +
            "[Favorites\DVDs]`r`nName0=dvd gamma;0;C:\mpc-test\no-such-disc\VIDEO_TS`r`n"
        foreach ($name in @($mcCases.Keys)) {
            if (-not (Wanted $name)) { $skipped++; continue }
            $guestOut = "C:\mpc-test\mouse\out\$name"
            $job = @{ Case = $name; Exe = 'C:\mpc-test\mouse\player\mpc-hc64.exe'; Clip = $mcClip; OutDir = $guestOut; Menu = $mcCases[$name] } | ConvertTo-Json
            $json = Invoke-Command -Session $session -ArgumentList $job, $guestOut, $mcIni, $consoleUser {
                param($job, $out, $iniText, $user)
                $ErrorActionPreference = 'Continue'
                Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
                if (Test-Path $out) { Remove-Item $out -Recurse -Force }
                New-Item -ItemType Directory $out | Out-Null
                & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
                Get-ChildItem 'C:\mpc-test\mouse\player' -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
                Remove-Item 'C:\mpc-test\mouse\player\default.mpcpl' -Force -ErrorAction SilentlyContinue
                [IO.File]::WriteAllText('C:\mpc-test\mouse\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)
                [IO.File]::WriteAllText('C:\mpc-test\mouse\job.json', $job)
                $taskArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\mouse\Run-MenuContentCase.guest.ps1 -Job C:\mpc-test\mouse\job.json'
                $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
                $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
                Register-ScheduledTask -TaskName 'MpcMouseCase' -Action $action -Principal $principal -Force | Out-Null
                Start-ScheduledTask -TaskName 'MpcMouseCase'
                $deadline = (Get-Date).AddSeconds(90)
                while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
                Start-Sleep -Seconds 1
                Unregister-ScheduledTask -TaskName 'MpcMouseCase' -Confirm:$false
                Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
                if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
            }
            if (-not $json) { Complete-Case $name "the case produced no result on the guest"; continue }
            $local = Join-Path $OutDir $name
            if (Test-Path $local) { Get-ChildItem $local -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
            New-Item -ItemType Directory -Force $local | Out-Null
            Copy-Item -FromSession $session "$guestOut\*" -Destination $local -Force
            $r = $json | ConvertFrom-Json
            $items = @($r.items)
            Note DarkGray "  $name items: $($items -join ' | ')"
            $problems = @()
            if ($r.error) { $problems += "guest: $($r.error)" }
            elseif (-not $r.exited -or $r.exitCode -ne 0) { $problems += "the player did not exit cleanly (exited $($r.exited), code $($r.exitCode))" }
            if ($mcCases[$name] -eq 'favorites') {
                # each favorite once, in the profile's order, files before DVDs
                $at = foreach ($want in 'fav alpha', 'fav beta', 'dvd gamma') { [Array]::IndexOf([string[]]$items, $want) }
                if ($at -contains -1) { $problems += "missing favorites: wanted fav alpha, fav beta, dvd gamma" }
                elseif (-not ($at[0] -lt $at[1] -and $at[1] -lt $at[2])) { $problems += "favorites out of order (at $($at -join ', '))" }
                foreach ($want in 'fav alpha', 'fav beta', 'dvd gamma') {
                    if (@($items | Where-Object { $_ -eq $want }).Count -gt 1) { $problems += "$want listed more than once" }
                }
            } else {
                if (-not @($items | Where-Object { $_ -like '*bravo.mkv*' })) { $problems += 'the clip just opened is not in Recent Files' }
            }
            Complete-Case $name $problems
        }
    } else {
        $skipped += $mcCases.Count
        Note Yellow "menu content cases not run: needs media\pw clips and LAVFilters64 beside the player"
    }

    # The themed edit's right-click menu, opened and closed over and over; Run-EditMenuLeakCase.guest.ps1's
    # header says what the unfixed build left behind. It plays nothing, so it needs no media.
    $emName = 'edit-context-menu-no-leak'
    if (Wanted $emName) {
        $emRounds = 30
        $guestOut = "C:\mpc-test\mouse\out\$emName"
        $emIni = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nMPCTheme=1`r`nModernThemeMode=0`r`nLastUsedPage=$idKeysPage`r`n"
        $job = @{
            Case = $emName; Exe = 'C:\mpc-test\mouse\player\mpc-hc64.exe'; OutDir = $guestOut
            PostCommand = $idOptions; DialogTitle = 'Options'; EditId = $idKeysFilter; WarmUp = 5; Rounds = $emRounds
        } | ConvertTo-Json
        $json = Invoke-Command -Session $session -ArgumentList $job, $guestOut, $emIni, $consoleUser {
            param($job, $out, $iniText, $user)
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $out) { Remove-Item $out -Recurse -Force }
            New-Item -ItemType Directory $out | Out-Null
            & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
            Get-ChildItem 'C:\mpc-test\mouse\player' -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
            Remove-Item 'C:\mpc-test\mouse\player\default.mpcpl' -Force -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText('C:\mpc-test\mouse\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)
            [IO.File]::WriteAllText('C:\mpc-test\mouse\job.json', $job)
            $taskArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\mouse\Run-EditMenuLeakCase.guest.ps1 -Job C:\mpc-test\mouse\job.json'
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcMouseCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcMouseCase'
            $deadline = (Get-Date).AddSeconds(180)
            while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
            Start-Sleep -Seconds 1
            Unregister-ScheduledTask -TaskName 'MpcMouseCase' -Confirm:$false
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
        }
        if (-not $json) { Complete-Case $emName 'the case produced no result on the guest' }
        else {
            $local = Join-Path $OutDir $emName
            if (Test-Path $local) { Get-ChildItem $local -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
            New-Item -ItemType Directory -Force $local | Out-Null
            Copy-Item -FromSession $session "$guestOut\*" -Destination $local -Force
            $r = $json | ConvertFrom-Json
            $problems = @()
            if ($r.error) { $problems += "guest: $($r.error)" }
            elseif (-not $r.foreground) { $problems += 'the Options dialog was not the foreground window when input started' }
            # Only a run in which every right-click opened a menu and every Escape closed it counted anything.
            elseif ($r.menusSeen -lt $r.clicks -or $r.menusClosed -lt $r.menusSeen) { $problems += "of $($r.clicks) right-clicks $($r.menusSeen) opened a menu and $($r.menusClosed) closed again: $(@($r.notes) -join '; ')" }
            elseif ($r.clicks -lt $emRounds + 5 -or $null -eq $r.userAfter) { $problems += "only $($r.clicks) right-clicks were made, so nothing was counted" }
            else {
                # The unfixed build left three behind per right-click. Less than one in two leaves room for
                # whatever else the dialog creates once while the pointer is over it.
                $grew = $r.userAfter - $r.userBefore
                Note Gray "${emName}: USER objects $($r.userBefore) -> $($r.userAfter) over $emRounds right-clicks ($(@($r.counts) -join ', '))"
                if ($grew -ge $emRounds / 2) { $problems += "the player's USER objects went from $($r.userBefore) to $($r.userAfter) over $emRounds right-clicks: the edit's menu is left behind each time" }
                if (-not $r.dialogOpen) { $problems += 'the Options dialog was gone at the end, so an Escape went to it and not to a menu' }
            }
            Complete-Case $emName $problems
        }
    }

    # The contrast theme job (#4375): Run-HighContrastCase launches the player once per variant, each from
    # its own ini, under the scheme the variant names. Same scheduled-task shape as the file dialog job.
    function Invoke-HighContrastJob {
        param([string] $Name, [object[]] $Variants, [string] $ArgumentLine)
        $guestOut = "C:\mpc-test\mouse\out\$Name"
        $jobJson = @{
            Exe = 'C:\mpc-test\mouse\player\mpc-hc64.exe'; OutDir = $guestOut; ArgumentLine = $ArgumentLine; Variants = $Variants; OptionsPages = 30
            Ids = @{
                PlaylistList = $idPlaylistList; ViewPlaylist = $idViewPlaylist; EditList = $idEditList; ViewEdl = $idViewEdl
                EdlNewClip = $idEdlNewClip; FavoritesOrganize = $idFavOrganize; FavoritesList = $idFavList; Options = $idOptions; CloseMedia = $idCloseMedia
            }
        } | ConvertTo-Json -Depth 5
        $json = Invoke-Command -Session $session -ArgumentList $jobJson, $guestOut, $consoleUser {
            param($job, $out, $user)
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $out) { Remove-Item $out -Recurse -Force }
            New-Item -ItemType Directory $out | Out-Null
            & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
            [IO.File]::WriteAllText('C:\mpc-test\mouse\job.json', $job)

            $taskArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\mouse\Run-HighContrastCase.guest.ps1 -Job C:\mpc-test\mouse\job.json'
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcMouseCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcMouseCase'
            $deadline = (Get-Date).AddSeconds(900)
            while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
            Start-Sleep -Seconds 1
            Unregister-ScheduledTask -TaskName 'MpcMouseCase' -Confirm:$false
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
        }
        if (-not $json) { throw "job $Name produced no result on the guest" }
        $local = Join-Path $OutDir $Name
        if (Test-Path $local) { Get-ChildItem $local -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
        New-Item -ItemType Directory -Force $local | Out-Null
        Copy-Item -FromSession $session "$guestOut\*" -Destination $local -Force
        $run = $json | ConvertFrom-Json
        if ($run.error) { throw "job $Name failed on the guest: $($run.error)" }
        if ($run.contrastOnAtEnd -ne $false) { Note Yellow "the guest's contrast theme may still be on ($($run.contrastOnAtEnd)): restore the checkpoint" }
        [pscustomobject]@{ Run = $run; Dir = $local }
    }

    # A rectangle of a capture: its commonest colour, and how many pixels are anything but (over 48 off in a
    # channel). Text on a row is that ink: black text on a black row has none.
    function Measure-Ink {
        param([System.Drawing.Bitmap] $Bmp, [int] $L, [int] $T, [int] $R, [int] $B)
        $counts = @{}
        $pixels = [System.Collections.Generic.List[int]]::new()
        for ($y = $T; $y -lt $B; $y++) {
            for ($x = $L; $x -lt $R; $x++) {
                $v = $Bmp.GetPixel($x, $y).ToArgb() -band 0xFFFFFF
                $pixels.Add($v)
                $counts[$v] = 1 + [int]$counts[$v]
            }
        }
        $top = @($counts.GetEnumerator() | Sort-Object Value -Descending)[0].Key
        $tr = ($top -shr 16) -band 255; $tg = ($top -shr 8) -band 255; $tb = $top -band 255
        $ink = 0
        foreach ($v in $pixels) {
            $d = [math]::Max([math]::Max([math]::Abs((($v -shr 16) -band 255) - $tr), [math]::Abs((($v -shr 8) -band 255) - $tg)), [math]::Abs(($v -band 255) - $tb))
            if ($d -gt 48) { $ink++ }
        }
        [pscustomobject]@{ Bg = @($tr, $tg, $tb); Ink = $ink }
    }

    function Test-Background {
        param([string] $Where, [int[]] $Bg, [string] $Expect)
        $luma = ($Bg[0] * 299 + $Bg[1] * 587 + $Bg[2] * 114) / 1000
        $bad = switch ($Expect) {
            'white' { $Bg[0] -ne 255 -or $Bg[1] -ne 255 -or $Bg[2] -ne 255 }
            'dark'  { $luma -ge 80 }
            'light' { $luma -lt 180 }
        }
        if ($bad) { "$Where has background $($Bg -join ',') where the variant expects $Expect" }
    }

    # Every list row that shows text must show it, on the background the variant expects, and the empty part
    # of the list below the rows must be that same background.
    function Test-HighContrastList {
        param($Job, $Variant, [string] $ListName, $List, [string] $Png, [int[]] $RowsToRead, [int] $SkipLeft, [string] $Expect)
        if (-not $List -or -not $List.found) { return @("$ListName was not found") }
        if ($List.count -lt ($RowsToRead | Measure-Object -Maximum).Maximum + 1) { return @("$ListName holds $($List.count) rows, too few to test") }
        $bmp = [System.Drawing.Bitmap]::FromFile((Join-Path $Job.Dir $Png))
        try {
            $p = @()
            $plainBg = $null
            foreach ($i in $RowsToRead) {
                $row = $List.rows[$i]
                $m = Measure-Ink $bmp ($row.L + $SkipLeft) ($row.T + 1) ([math]::Min($row.R, $List.client.R) - 2) ($row.B - 1)
                Note Gray "      $($Variant.Name) $ListName row $i`: background $($m.Bg -join ','), $($m.Ink) text pixels"
                if ($m.Ink -lt 15) { $p += "$ListName row $i shows no text: $($m.Ink) pixels off its background $($m.Bg -join ',')" }
                if ($i -eq $RowsToRead[-1]) { $plainBg = $m.Bg; $p += Test-Background "$ListName row $i" $m.Bg $Expect }
            }
            $emptyTop = $List.lastRowBottom + 4; $emptyBottom = [math]::Min($emptyTop + 16, $List.client.B - 2)
            if ($emptyBottom - $emptyTop -ge 6) {
                $e = Measure-Ink $bmp ($List.client.L + 4) $emptyTop ($List.client.R - 4) $emptyBottom
                Note Gray "      $($Variant.Name) $ListName below the rows: background $($e.Bg -join ',')"
                $apart = (0..2 | ForEach-Object { [math]::Abs($e.Bg[$_] - $plainBg[$_]) } | Measure-Object -Maximum).Maximum
                if ($apart -gt 8) { $p += "$ListName is $($e.Bg -join ',') below its rows and $($plainBg -join ',') behind them" }
            }
            $p
        } finally { $bmp.Dispose() }
    }

    function Test-HighContrastVariant {
        param($Job, $Variant)
        $v = $Job.Run.variants.($Variant.Name)
        if (-not $v) { return @('the guest run never reached this variant') }
        if ($v.error) { return @("the guest stopped: $($v.error)") }
        $p = @()
        if ($v.contrastOn -ne [bool]$Variant.Scheme) { $p += "contrast was $($v.contrastOn), the variant wants $([bool]$Variant.Scheme): nothing was tested" }
        # Dark or light, not the exact colour: Windows 11's black scheme has a window of 32,32,32 and its white one 255,250,239.
        if ($Variant.Scheme -and (($v.sysColours.window | Measure-Object -Maximum).Maximum -lt 128) -ne ($Variant.WindowColour -eq '0,0,0')) { $p += "COLOR_WINDOW is $($v.sysColours.window -join ','), expected something near $($Variant.WindowColour): the scheme did not apply" }
        if ($v.title -notlike '*bravo*') { $p += "bravo never played: the title is '$($v.title)'" }
        if ($p.Count) { return $p }
        $p += Test-HighContrastList $Job $Variant 'playlist' $v.playlist $v.mainPng @(0, 1, 2) 40 $Variant.Expect
        $p += Test-HighContrastList $Job $Variant 'edit list' $v.editList $v.mainPng @(0) 4 $Variant.Expect
        $p += Test-HighContrastList $Job $Variant 'favorites' $v.favorites $v.favoritesPng @(0, 1, 2) 4 $Variant.Expect
        # Contrast off again under the running player: the user's own theme comes back.
        if ($Variant['RestoreExpect']) {
            if ($v.contrastOnAfterRestore) { $p += 'contrast was still on after turning it off' }
            $p += Test-HighContrastList $Job $Variant 'playlist after contrast off' $v.playlistRestored $v.restoredPng @(0, 1, 2) 40 $Variant.RestoreExpect
        }
        $p
    }

    # 11. The lists that draw their own rows, under a contrast theme and with the theme off or on (#4375).
    #     One job, one launch per variant; Run-HighContrastCase.guest.ps1's header says what the unfixed
    #     build did. ModernThemeStyle 1 = Windows 10, 2 = Windows 11; ModernThemeMode 0 = Dark, 1 = Light.
    function HcIni {
        param([hashtable] $Extra)
        $favs = "[Favorites\Files]`r`nName0=one;0;0;C:\mpc-test\mouse\media\pw\bravo.mkv`r`nName1=two;0;0;C:\mpc-test\mouse\media\pw\charlie.mkv`r`nName2=three;0;0;C:\mpc-test\mouse\media\pw\alpha.mkv`r`n"
        # CustomChannelMapping: shows the Audio Switcher page's matrix, for the Options captures.
        (PwIni (@{ EnableEDLEditor = 1; CustomChannelMapping = 1 } + $Extra)) + $favs
    }
    $black = 'High Contrast Black'; $white = 'High Contrast White'
    $hcVariants = @(
        @{ Name = 'themeoff-black';    Scheme = $black; WindowColour = '0,0,0';       Expect = 'dark';  IniText = (HcIni @{ MPCTheme = 0 }) }
        @{ Name = 'themeoff-white';    Scheme = $white; WindowColour = '255,255,255'; Expect = 'dark';  IniText = (HcIni @{ MPCTheme = 0 }) }
        @{ Name = 'dark-black';        Scheme = $black; WindowColour = '0,0,0';       Expect = 'dark';  IniText = (HcIni @{ MPCTheme = 1; ModernThemeMode = 0; ModernThemeStyle = 1 }) }
        @{ Name = 'light-black';       Scheme = $black; WindowColour = '0,0,0';       Expect = 'dark';  IniText = (HcIni @{ MPCTheme = 1; ModernThemeMode = 1; ModernThemeStyle = 1 }) }
        @{ Name = 'win11dark-black';   Scheme = $black; WindowColour = '0,0,0';       Expect = 'dark';  IniText = (HcIni @{ MPCTheme = 1; ModernThemeMode = 0; ModernThemeStyle = 2 }) }
        @{ Name = 'win11light-black';  Scheme = $black; WindowColour = '0,0,0';       Expect = 'dark';  IniText = (HcIni @{ MPCTheme = 1; ModernThemeMode = 1; ModernThemeStyle = 2 }) }
        @{ Name = 'live-themeoff';     Scheme = $black; WindowColour = '0,0,0';       Expect = 'dark';  Live = $true; RestoreExpect = 'white'; IniText = (HcIni @{ MPCTheme = 0 }) }
        @{ Name = 'live-light';        Scheme = $black; WindowColour = '0,0,0';       Expect = 'dark';  Live = $true; RestoreExpect = 'light'; IniText = (HcIni @{ MPCTheme = 1; ModernThemeMode = 1; ModernThemeStyle = 1 }) }
        @{ Name = 'control-off';       Scheme = '';     WindowColour = '';            Expect = 'white'; IniText = (HcIni @{ MPCTheme = 0 }) }
    )
    $hcNames = $hcVariants | ForEach-Object { "high-contrast-lists-$($_.Name)" }
    if (-not (Wanted $hcNames)) {
    } elseif ($havePwMedia -and $haveLav) {
        $hcWanted = @($hcVariants | Where-Object { $n = "high-contrast-lists-$($_.Name)"; -not $Case -or ($Case | Where-Object { $n -like $_ }) })
        $skipped += $hcVariants.Count - $hcWanted.Count
        $hcArgs = '"C:\mpc-test\mouse\media\pw\bravo.mkv" "C:\mpc-test\mouse\media\pw\charlie.mkv" "C:\mpc-test\mouse\media\pw\alpha.mkv" /new /play'
        $c = Invoke-HighContrastJob -Name 'high-contrast' -Variants $hcWanted -ArgumentLine $hcArgs
        foreach ($v in $hcWanted) { Complete-Case "high-contrast-lists-$($v.Name)" (Test-HighContrastVariant $c $v) }
    } else {
        $skipped += $hcVariants.Count
        Note Yellow 'high contrast cases not run: they need the pw clips and LAV Filters beside the player'
    }

    # 12. The information bar brought back by windowed auto-hide while paused has the current chapter (#4385).
    #     The bar refreshed its lines from TIMER_STATS only while visible, and pause kills that timer, so a
    #     bar hidden while playback crossed a chapter mark came back showing the chapter it had at open.
    #     ControlState 23 is the default bars plus the information bar. Run-InfoBarHoverCase.guest.ps1 pauses
    #     once the time label reads 6 s, past the mark at 5; the paused position is read, not assumed.
    if (Wanted 'info-bar-chapter-after-autohide') {
        if (-not ($haveChapterClip -and $haveLav)) {
            $skipped++
            Note Yellow 'info-bar-chapter-after-autohide not run: it needs chapters.mkv (ffmpeg) and LAV Filters beside the player'
        } else {
            $ini = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nShowOSD=0`r`nHideWindowedControls=1`r`nControlState=23`r`n"
            $c = Invoke-StatusTipJob -Name 'info-bar-chapter-after-autohide' -Clip 'chapters.mkv' -IniText $ini `
                -Script 'Run-InfoBarHoverCase.guest.ps1' -Extra @{ InfoBarId = $idInfoBar; PauseId = $idPlayPause; PauseAfterSec = 6 }
            $r = $c.Run
            $p = @()
            if (-not $r.hiddenWhilePlaying) { $p += 'the information bar was not hidden while the clip played: auto-hide never hid the controls, so the case proves nothing' }
            if (-not $r.shown.barVisible) { $p += 'moving the pointer to the bottom of the window did not bring the information bar back' }
            if ("$($r.shown.time)" -notmatch '^(?:(\d+):)?(\d+):(\d+)') { $p += "the time label was not read (text '$($r.shown.time)')" }
            elseif ($p.Count -eq 0) {
                $pos = 3600 * [int]('0' + $Matches[1]) + 60 * [int]$Matches[2] + [int]$Matches[3]
                $chapter = @($r.shown.lines) | Where-Object { $_.label -eq 'Chapter' } | Select-Object -First 1
                Note Gray "      paused at '$($r.shown.time)'; Chapter '$($chapter.info)' (at open '$((@($r.atOpen.lines) | Where-Object { $_.label -eq 'Chapter' } | Select-Object -First 1).info)')"
                $want = if ($pos -lt 5) { $null } elseif ($pos -lt 10) { 'two (2/3)' } else { 'three (3/3)' }
                if (-not $want -or $pos -eq 10) { $p += "paused at $pos s, not clear of a chapter mark, so the case proves nothing" }
                elseif (-not $chapter) { $p += 'the information bar has no Chapter line' }
                elseif ($chapter.info -ne $want) { $p += "the Chapter line says '$($chapter.info)' at $pos s, expected '$want'" }
            }
            Complete-Case 'info-bar-chapter-after-autohide' $p
        }
    }

    # 13. Files dragged onto the player with a real OLE drag (ledger S9). CDropTarget::OnDrop hands the list
    #     to CMainFrame::OnDropFiles over the video and to CPlayerPlaylistBar::OnDropFiles over the docked
    #     playlist; Run-DropCase.guest.ps1's header says what each path does. One launch per job.
    function Invoke-DropJob {
        param([string] $Name, [hashtable] $Job)
        $guestOut = "C:\mpc-test\mouse\out\$Name"
        $j = @{
            Case = $Name; Exe = 'C:\mpc-test\mouse\player\mpc-hc64.exe'; OutDir = $guestOut; Open = @(); Modal = $false; WaitMs = 5000
            Ids = @{ PlaylistList = $idPlaylistList; ViewPlaylist = $idViewPlaylist; PlayerStatus = $idPlayerStatus; PlayerTime = $idPlayerTime; Options = $idOptions }
        }
        foreach ($k in $Job.Keys) { $j[$k] = $Job[$k] }
        if ($AimOff) { $j.Drops = @($j.Drops | ForEach-Object { $c = $_.Clone(); $c.Target = 'off'; $c }) }
        $jobJson = $j | ConvertTo-Json -Depth 6
        $json = Invoke-Command -Session $session -ArgumentList $jobJson, $guestOut, (PwIni), $consoleUser {
            param($job, $out, $iniText, $user)
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64, combocase -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $out) { Remove-Item $out -Recurse -Force }
            New-Item -ItemType Directory $out | Out-Null
            & icacls $out /grant 'Users:(OI)(CI)M' | Out-Null
            Get-ChildItem 'C:\mpc-test\mouse\player' -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
            Remove-Item 'C:\mpc-test\mouse\player\default.mpcpl' -Force -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText('C:\mpc-test\mouse\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)
            [IO.File]::WriteAllText('C:\mpc-test\mouse\job.json', $job)
            $taskArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File C:\mpc-test\mouse\Run-DropCase.guest.ps1 -Job C:\mpc-test\mouse\job.json'
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcMouseCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcMouseCase'
            $deadline = (Get-Date).AddSeconds(150)
            while (-not (Test-Path "$out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
            Start-Sleep -Seconds 1
            Unregister-ScheduledTask -TaskName 'MpcMouseCase' -Confirm:$false
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path "$out\result.json") { Get-Content "$out\result.json" -Raw } else { $null }
        }
        if (-not $json) { return [pscustomobject]@{ Run = [pscustomobject]@{ error = 'the job produced no result on the guest' }; Dir = $null } }
        $local = Join-Path $OutDir $Name
        if (Test-Path $local) { Get-ChildItem $local -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
        New-Item -ItemType Directory -Force $local | Out-Null
        Copy-Item -FromSession $session "$guestOut\*" -Destination $local -Force
        [pscustomobject]@{ Run = ($json | ConvertFrom-Json); Dir = $local }
    }

    # The drag itself has to have happened before anything the player did or did not do means something:
    # ole32 ran the source's QueryContinueDrag, and DoDragDrop returned.
    function Test-DragRan {
        param($Drop)
        $g = $Drop.drag
        if ($g.error) { return "drop $($Drop.n): $($g.error)" }
        if (-not $g.mouseDown) { return "drop $($Drop.n): the button never went down on the drag source" }
        if (-not $g.finished -or $g.queryContinue -eq 0) { return "drop $($Drop.n): ole32 never ran the drag (QueryContinueDrag $($g.queryContinue) times, finished $($g.finished))" }
        # DoDragDrop returns what the target's Drop answered; MFC answers DROPEFFECT_NONE unless CDropTarget::OnDrop
        # took the files. So a nonzero effect is the player saying it had them.
        if ($g.effect -le 0) { return "drop $($Drop.n): the player did not take the drop (effect $($g.effect), under '$($g.under)')" }
    }
    # Seconds into the file, from the time label's "m:ss / m:ss"; -1 when it does not read as a time.
    function Get-PlaySeconds {
        param([string] $Text)
        if ($Text -notmatch '^\s*(?:(\d+):)?(\d+):(\d+)') { return -1 }
        3600 * [int]('0' + $Matches[1]) + 60 * [int]$Matches[2] + [int]$Matches[3]
    }
    # The file opened before the drop is still open and still playing at the end of the watch.
    function Test-KeepsPlaying {
        param($Drop, [string] $Name)
        $p = @()
        $off = @($Drop.samples | Where-Object { $_.title -notlike "*$Name*" })
        if ($off) { $p += "the title left $Name during the watch ('$($off[0].title)')" }
        $s0 = Get-PlaySeconds $Drop.samples[0].time; $s1 = Get-PlaySeconds $Drop.after.time
        if ($s0 -lt 0 -or $s1 -lt 0) { $p += "the time label did not read as a time ('$($Drop.samples[0].time)', '$($Drop.after.time)')" }
        elseif ($s1 - $s0 -lt 2) { $p += "playback stopped moving after the drop: the time went from $s0 s to $s1 s over the watch, status '$($Drop.after.status)'" }
        $p
    }
    # The playlist's rows match the names given, in order.
    function Test-Rows {
        param($Snapshot, [string[]] $Names, [string] $When)
        $items = @($Snapshot.items)
        if ($items.Count -ne $Names.Count) { return "$When the playlist has $($items.Count) rows ($($items -join ', ')), expected $($Names.Count) ($($Names -join ', '))" }
        for ($i = 0; $i -lt $Names.Count; $i++) {
            if ($items[$i] -notlike "*$($Names[$i])*") { return "$When row $i is '$($items[$i])', expected $($Names[$i])" }
        }
    }

    $dm = 'C:\mpc-test\mouse\media\drop'
    $dropCases = [ordered]@{
        'drop-one-file-opens'        = @(@{ Drops = @(@{ Files = @("$dm\one.mkv"); Target = 'video' }) })
        'drop-several-files-queued'  = @(@{ Drops = @(@{ Files = @("$dm\one.mkv", "$dm\two.mkv", "$dm\three.mkv"); Target = 'video' }) })
        'drop-ctrl-appends'          = @(@{ Open = @("$dm\one.mkv"); Drops = @(@{ Files = @("$dm\two.mkv", "$dm\three.mkv"); Target = 'video'; Ctrl = $true }) })
        'drop-subtitle-while-playing' = @(
            @{ Open = @("$dm\one.mkv"); Drops = @(@{ Files = @("$dm\dropped.srt"); Target = 'video' }) },
            @{ Drops = @(@{ Files = @("$dm\dropped.srt"); Target = 'video' }) })
        'drop-folder-expands'        = @(@{ Drops = @(@{ Files = @("$dm\folder"); Target = 'video' }) })
        'drop-on-playlist-appends'   = @(@{ Open = @("$dm\one.mkv"); Drops = @(@{ Files = @("$dm\two.mkv", "$dm\three.mkv"); Target = 'playlist' }) })
        'drop-on-playlist-while-disabled' = @(@{ Open = @("$dm\one.mkv"); Modal = $true; Drops = @(@{ Files = @("$dm\two.mkv", "$dm\three.mkv"); Target = 'playlist' }) })
    }
    if (-not (Wanted @($dropCases.Keys))) {
    } elseif ($havePwMedia -and $haveLav) {
        foreach ($name in @($dropCases.Keys)) {
            if (-not (Wanted $name)) { $skipped++; continue }
            $runs = @(); $k = 0
            foreach ($job in $dropCases[$name]) { $k++; $runs += Invoke-DropJob -Name $(if ($k -gt 1) { "$name-$k" } else { $name }) -Job $job }
            $p = @()
            foreach ($c in $runs) {
                if ($c.Run.error) { $p += "guest: $($c.Run.error)" }
                foreach ($d in @($c.Run.drops)) { $p += Test-DragRan $d }
            }
            if ($p.Count -eq 0) {
                $r = $runs[0].Run; $d = @($r.drops)[0]
                Note Gray "      $name`: dropped under '$($d.drag.under)' (effect $($d.drag.effect)); rows $(@($d.after.items) -join ', '); title '$($d.after.title)'; status '$($d.after.status)'"
                switch ($name) {
                    'drop-one-file-opens' {
                        $p += Test-Rows $d.after @('one') 'after the drop'
                        if ($d.after.title -notlike '*one*') { $p += "the dropped file did not open: title '$($d.after.title)'" }
                    }
                    'drop-several-files-queued' {
                        $p += Test-Rows $d.after @('one', 'two', 'three') 'after the drop'
                        if ($d.after.title -notlike '*one*') { $p += "the first dropped file is not the one playing: title '$($d.after.title)'" }
                    }
                    'drop-ctrl-appends' {
                        $p += Test-Rows $r.before @('one') 'before the drop'
                        $p += Test-Rows $d.after @('one', 'two', 'three') 'after the drop'
                        $p += Test-KeepsPlaying $d 'one'
                    }
                    'drop-subtitle-while-playing' {
                        $p += Test-Rows $d.after @('one') 'after the drop'
                        $p += Test-KeepsPlaying $d 'one'
                        if (-not @($d.samples | Where-Object { $_.status -like '*dropped.srt*' })) { $p += "the subtitle was not reported loaded (status seen: $((@($d.samples.status) | Select-Object -Unique) -join ' / '))" }
                        # The same subtitle on a player with nothing open: the player takes the drop (Test-DragRan),
                        # nothing opens, and the status bar says the subtitle could not be loaded. Before patch890
                        # OnUpdatePlayerStatus wrote the idle text over that message at once, so it never showed.
                        $i = @($runs[1].Run.drops)[0]
                        if ($i) {
                            if ([int]$i.after.count -ne 0) { $p += "on an idle player the subtitle drop left $($i.after.count) playlist rows" }
                            if (@($i.samples | Where-Object { $_.title -like '*dropped*' -or $_.time })) { $p += 'on an idle player the subtitle drop opened something' }
                            if (-not @($i.samples | Where-Object { $_.status -like '*Failed to load subtitle file*' })) { $p += "on an idle player the subtitle drop did not report the failure (status seen: '$((@($i.samples.status) | Select-Object -Unique) -join "' / '")')" }
                        } else { $p += 'the idle player run recorded no drop' }
                    }
                    'drop-folder-expands' {
                        $p += Test-Rows $d.after @('seven', 'six') 'after the drop'
                        if ($d.after.title -notlike '*seven*') { $p += "the folder's first file did not open: title '$($d.after.title)'" }
                    }
                    { $_ -like 'drop-on-playlist-*' } {
                        if ($name -like '*-while-disabled') {
                            if (-not $r.modal -or $r.modal.mainEnabled -or $r.before.enabled) { $p += 'the main frame was not disabled when the drop came, so nothing was tested' }
                        } elseif ($d.drag.under -ne 'SysListView32') { $p += "the drop landed on '$($d.drag.under)', not the playlist" }
                        $p += Test-Rows $r.before @('one') 'before the drop'
                        $p += Test-Rows $d.after @('one', 'two', 'three') 'after the drop'
                        $p += Test-KeepsPlaying $d 'one'
                    }
                }
            }
            Complete-Case $name $p
        }
    } else {
        $skipped += $dropCases.Count
        Note Yellow 'drop cases not run: they need the pw clips and LAV Filters beside the player'
    }
}
finally {
    Remove-PSSession $session -ErrorAction SilentlyContinue
}

Finish
