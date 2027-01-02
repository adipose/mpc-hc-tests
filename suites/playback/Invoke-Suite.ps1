<#
.SYNOPSIS
    The playback suite: plays generated clips in the player under test and
    asserts on what reached the (virtual) speakers and the (virtual) monitor.

.DESCRIPTION
    Every case starts the player from the command line with a fresh portable
    profile, lets it play a clip whose content is declared in clips.json, and
    checks evidence the player has no hand in producing:

      sound    the WAV the virtual audio endpoint wrote -- which tones, on
               which channels, for how long;
      picture  the frame the virtual monitor was sent -- which colour is in
               which corner of where the video should be;
      process  whether the player exited by itself, and with what code.

    It needs two virtual devices on the target, from sibling repositories of
    the tuner emulator, both submodules here: tests\vaudio (vaudio-endpoint,
    a sound card that records) and tests\vdisplay (idd-vdisplay, a monitor
    that can be plugged and read back). $env:MPC_TEST_VAUDIO and
    $env:MPC_TEST_VDISPLAY point the suite at other checkouts, for working on
    a driver and the suite together.

    Installing a driver changes what a guest is, so the suite does not do it
    unasked: if the devices are absent it reports not-ready-on-this-guest and
    skips. -InstallDrivers installs them first (use it on a guest you hold
    and will revert, or as part of provisioning the pool).

.PARAMETER InstallDrivers
    Install or update both virtual devices on the target before running.
#>
[CmdletBinding()]
param(
    [switch] $Probe,
    [string] $VMName = '',
    [string] $OutDir = (Join-Path $PSScriptRoot 'results'),
    [string] $PlayerBinary,
    [switch] $InstallDrivers,
    # A small authored DVD (a folder holding VIDEO_TS) for the DVD cases; ffmpeg cannot write IFOs, so the clip
    # script cannot make one. C:\dev\sample-dvd builds this one with dvdauthor: a root menu set as first play
    # into a 30 s title with chapters at 0, 10 and 20 s. Without it the DVD cases are skipped.
    [string] $SampleDvd = 'C:\dev\sample-dvd\DVD',
    # Run only the cases whose name matches one of these -like patterns; empty runs everything, which is how the
    # orchestrator calls the suite.
    [string[]] $Case = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$description = 'Plays generated clips; asserts on the audio and the frames that reached virtual output devices'
$testsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$repoRoot = Split-Path $testsRoot -Parent
$vaudio = if ($env:MPC_TEST_VAUDIO) { $env:MPC_TEST_VAUDIO } else { Join-Path $testsRoot 'vaudio' }
$vdisplay = if ($env:MPC_TEST_VDISPLAY) { $env:MPC_TEST_VDISPLAY } else { Join-Path $testsRoot 'vdisplay' }
$transport = Join-Path $testsRoot 'emulator\tools\GuestTransport.ps1'

function Resolve-PlayerDir {
    param([string] $Binary)
    if ($Binary) { return (Split-Path (Resolve-Path $Binary).Path -Parent) }
    $own = Join-Path $repoRoot 'bin\mpc-hc_x64\mpc-hc64.exe'
    if (Test-Path $own) { return (Split-Path $own -Parent) }
    return $null
}

if ($Probe) {
    $ready = $true; $reason = ''
    if (-not (Test-Path $transport)) { $ready = $false; $reason = 'emulator submodule not initialised (git submodule update --init tests/emulator)' }
    elseif (-not (Test-Path (Join-Path $vaudio 'tests\wavcheck.py'))) { $ready = $false; $reason = 'vaudio submodule not initialised (git submodule update --init tests/vaudio)' }
    elseif (-not (Test-Path (Join-Path $vdisplay 'tools\Install-VDisplay.ps1'))) { $ready = $false; $reason = 'vdisplay submodule not initialised (git submodule update --init tests/vdisplay)' }
    elseif (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) { $ready = $false; $reason = 'ffmpeg not on PATH' }
    elseif (-not (Get-Command python -ErrorAction SilentlyContinue)) { $ready = $false; $reason = 'python (with numpy) not on PATH' }
    return [pscustomobject]@{ Suite = 'playback'; Description = $description; Ready = $ready; Reason = $reason }
}

New-Item -ItemType Directory -Force $OutDir | Out-Null
# Absolute from here on: .NET file APIs resolve against the process directory, not PowerShell's location.
$OutDir = (Resolve-Path $OutDir).Path
$passed = 0; $failed = 0; $skipped = 0
$notes = [System.Collections.Generic.List[string]]::new()
function Note { param([string] $Colour, [string] $Text) $notes.Add($Text); Write-Host "  $Text" -ForegroundColor $Colour }
function Finish { [pscustomobject]@{ Suite = 'playback'; Passed = $passed; Failed = $failed; Skipped = $skipped; Notes = $notes } }

# --- media and player ---------------------------------------------------------

& (Join-Path $PSScriptRoot 'New-PlaybackClips.ps1') | Out-Null
$media = Join-Path $PSScriptRoot 'media'
$clips = (Get-Content (Join-Path $media 'clips.json') -Raw | ConvertFrom-Json)

$playerDir = Resolve-PlayerDir $PlayerBinary
if (-not $playerDir) { throw 'No player build: pass -PlayerBinary or build this repository (bin\mpc-hc_x64\mpc-hc64.exe).' }

# --- target -------------------------------------------------------------------

. $transport
$cfg = Get-TestBedConfig -Guest $VMName
$session = Connect-TestGuest -Guest $VMName
try {
    if ($InstallDrivers) {
        # Running against a provisioned guest needs nothing built here; installing does.
        foreach ($need in (Join-Path $vaudio 'build\out\x64\vaudio.sys'), (Join-Path $vdisplay 'build\out\x64\vdisplay.dll')) {
            if (-not (Test-Path $need)) { throw "-InstallDrivers needs the drivers built: $need is missing (tools\Build.ps1 in that submodule)." }
        }
        & (Join-Path $vaudio 'tools\Install-VAudio.ps1') -Session $session 6>&1 | Out-Null
        & (Join-Path $vdisplay 'tools\Install-VDisplay.ps1') -Session $session 6>&1 | Out-Null
    }

    $devices = Invoke-Command -Session $session {
        [pscustomobject]@{
            Audio   = [bool](Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.HardwareID -contains 'ROOT\VAudioEndpoint' -and $_.Status -eq 'OK' })
            Display = [bool](Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.HardwareID -contains 'Root\VDisplay' -and $_.Status -eq 'OK' })
            Console = (Get-CimInstance Win32_ComputerSystem).UserName
        }
    }
    if (-not $devices.Audio -or -not $devices.Display) {
        $skipped = 1
        Note Yellow "not run: this guest lacks the virtual audio endpoint and/or virtual display (audio=$($devices.Audio) display=$($devices.Display)); provision it, or run with -InstallDrivers on a guest you will revert"
        return (Finish)
    }
    $consoleUser = if ($cfg.GuestConsoleUser) { $cfg.GuestConsoleUser } else { ($devices.Console -split '\\')[-1] }
    if (-not $consoleUser) { throw 'Nobody is logged on at the guest console; the player needs a desktop.' }

    # Deploy the player as one archive: exe, icon library, LAV Filters, MPC Video Renderer and D3DX9.
    # No symbols, no import libraries.
    $stage = Join-Path $OutDir 'player-stage'
    if (Test-Path $stage) { Get-ChildItem $stage -Recurse -File | ForEach-Object { [IO.File]::Delete($_.FullName) } }
    New-Item -ItemType Directory -Force $stage, (Join-Path $stage 'LAVFilters64') | Out-Null
    Copy-Item (Join-Path $playerDir 'mpc-hc64.exe') $stage
    foreach ($f in 'mpciconlib.dll') { if (Test-Path (Join-Path $playerDir $f)) { Copy-Item (Join-Path $playerDir $f) $stage } }
    # Two translations, for the cases that run the player in a language other than English (the
    # satellite DLL is the resource handle then) and switch between them; the other 42 are not needed.
    foreach ($lang in 'de', 'fr') {
        $dll = Join-Path $playerDir "Lang\mpcresources.$lang.dll"
        if (Test-Path $dll) {
            New-Item -ItemType Directory -Force (Join-Path $stage 'Lang') | Out-Null
            Copy-Item $dll (Join-Path $stage 'Lang')
        }
    }
    Get-ChildItem (Join-Path $playerDir 'LAVFilters64') -File | Where-Object { $_.Extension -in '.ax', '.dll', '.manifest' } | Copy-Item -Destination (Join-Path $stage 'LAVFilters64')
    # The installer puts MPC Video Renderer in MPCVR\ beside the exe, which is where the player loads it from.
    $mpcvrDir = Join-Path $playerDir 'MPCVR'
    if (Test-Path $mpcvrDir) {
        New-Item -ItemType Directory -Force (Join-Path $stage 'MPCVR') | Out-Null
        Get-ChildItem $mpcvrDir -File -Filter '*.ax' | Copy-Item -Destination (Join-Path $stage 'MPCVR')
    }
    # EVR-CP, the default renderer, needs D3DX9_43.dll. A clean Windows has none and the player stops on a
    # modal "missing d3dx9_43.dll" box, so every case runs into its timeout. The installer ships it from
    # distrib\x64; a build tree has it only there, two levels above bin\mpc-hc_x64.
    $d3dx = @((Join-Path $playerDir 'D3DX9_43.dll'), (Join-Path $playerDir '..\..\distrib\x64\D3DX9_43.dll')) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($d3dx) { Copy-Item $d3dx (Join-Path $stage 'D3DX9_43.dll') }
    else { Note Yellow "no D3DX9_43.dll beside the player or in its distrib\x64; EVR-CP will fail to load on a clean guest" }
    # One pixel shader in Shaders\ beside the exe, where the player resolves a relative shader path, for the
    # shader cases: the complement of the frame, as the player's own Invert.hlsl does it.
    New-Item -ItemType Directory -Force (Join-Path $stage 'Shaders') | Out-Null
    $invert = "// `$MinimumShaderProfile: ps_2_0`r`nsampler s0 : register(s0);`r`n`r`nfloat4 main(float2 tex : TEXCOORD0) : COLOR`r`n{`r`n`treturn float4(1, 1, 1, 1) - tex2D(s0, tex);`r`n}`r`n"
    [IO.File]::WriteAllText((Join-Path $stage 'Shaders\Invert.hlsl'), $invert)
    # The D3D11 twin in Shaders11\, which the player substitutes for a Shaders\ file of the same name when
    # the renderer (MPC Video Renderer on D3D11) wants shader model 4.
    New-Item -ItemType Directory -Force (Join-Path $stage 'Shaders11') | Out-Null
    $invert11 = "// `$MinimumShaderProfile: ps_4_0`r`nTexture2D tex : register(t0);`r`nSamplerState samp : register(s0);`r`n`r`nfloat4 main(float4 pos : SV_POSITION, float2 coord : TEXCOORD) : SV_Target`r`n{`r`n`treturn float4(1, 1, 1, 1) - tex.Sample(samp, coord);`r`n}`r`n"
    [IO.File]::WriteAllText((Join-Path $stage 'Shaders11\Invert.hlsl'), $invert11)
    $zip = Join-Path $OutDir 'player.zip'
    if (Test-Path $zip) { [IO.File]::Delete($zip) }
    Compress-Archive -Path (Join-Path $stage '*') -DestinationPath $zip

    Invoke-Command -Session $session {
        foreach ($d in 'C:\mpc-test', 'C:\mpc-test\media', 'C:\mpc-test\out') { if (-not (Test-Path $d)) { New-Item -ItemType Directory $d | Out-Null } }
        Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
    }
    Copy-Item -ToSession $session $zip 'C:\mpc-test\player.zip' -Force
    Copy-Item -ToSession $session (Join-Path $PSScriptRoot 'Run-PlayerCase.guest.ps1') 'C:\mpc-test\' -Force
    Copy-Item -ToSession $session (Join-Path $PSScriptRoot 'Run-ApiCase.guest.ps1') 'C:\mpc-test\' -Force
    Get-ChildItem $media -File | Where-Object { $_.Extension -in '.mkv', '.mp4', '.ass', '.wav', '.png', '.flac', '.rar', '.dsm', '.mp3', '.m4a' } | ForEach-Object { Copy-Item -ToSession $session $_.FullName 'C:\mpc-test\media\' -Force }
    $haveDvd = Test-Path (Join-Path $SampleDvd 'VIDEO_TS\VIDEO_TS.IFO')
    if ($haveDvd) {
        Invoke-Command -Session $session { if (-not (Test-Path 'C:\mpc-test\media\dvd\VIDEO_TS')) { New-Item -ItemType Directory 'C:\mpc-test\media\dvd\VIDEO_TS' | Out-Null } }
        Get-ChildItem (Join-Path $SampleDvd 'VIDEO_TS') -File | ForEach-Object { Copy-Item -ToSession $session $_.FullName 'C:\mpc-test\media\dvd\VIDEO_TS\' -Force }
    }
    Invoke-Command -Session $session {
        Expand-Archive 'C:\mpc-test\player.zip' 'C:\mpc-test\player' -Force
        # A folder of two clips with different tones, for "next file in folder": a.mkv is stereo.mkv, b.mkv is
        # twotracks.mkv (its default track is 1200 Hz), and nothing else is in there.
        if (Test-Path 'C:\mpc-test\media\folder') { Remove-Item 'C:\mpc-test\media\folder' -Recurse -Force }
        New-Item -ItemType Directory 'C:\mpc-test\media\folder' | Out-Null
        Copy-Item 'C:\mpc-test\media\stereo.mkv' 'C:\mpc-test\media\folder\a.mkv'
        Copy-Item 'C:\mpc-test\media\twotracks.mkv' 'C:\mpc-test\media\folder\b.mkv'
        # Two audio-only files in one folder, the second with art of its own, for the cover-art case.
        if (Test-Path 'C:\mpc-test\media\art') { Remove-Item 'C:\mpc-test\media\art' -Recurse -Force }
        New-Item -ItemType Directory 'C:\mpc-test\media\art' | Out-Null
        Copy-Item 'C:\mpc-test\media\dub.wav' 'C:\mpc-test\media\art\a.wav'
        Copy-Item 'C:\mpc-test\media\dub.wav' 'C:\mpc-test\media\art\b.wav'
        Copy-Item 'C:\mpc-test\media\still.png' 'C:\mpc-test\media\art\b.png'
        # A copy of stereo.mkv under a name the history-exclude-filter case's filter matches:
        # HistoryExcludeFilter=secret is a case-insensitive substring match on the full path.
        Copy-Item 'C:\mpc-test\media\stereo.mkv' 'C:\mpc-test\media\SECRET-clip.mkv' -Force
        # A copy of stereo.mkv in a folder and under a name that need escaping in JSON, for the
        # /status.json case. Built from char codes so this file can stay plain ASCII.
        if (Test-Path 'C:\mpc-test\media\json test') { Remove-Item 'C:\mpc-test\media\json test' -Recurse -Force }
        New-Item -ItemType Directory 'C:\mpc-test\media\json test' | Out-Null
        Copy-Item 'C:\mpc-test\media\stereo.mkv' ("C:\mpc-test\media\json test\it's " + [char]0x00FC + "n" + [char]0x00EF + "code & co.mkv")
        # Thirty copies of stereo.mkv, for the playlist cases: more entries than fit in the list, with
        # two-character names so no column goes wide. list30.mpcpl lists them; a case that needs the
        # startup-restore path copies it to C:\mpc-test\player\default.mpcpl for its own run only.
        if (Test-Path 'C:\mpc-test\media\list30') { Remove-Item 'C:\mpc-test\media\list30' -Recurse -Force }
        New-Item -ItemType Directory 'C:\mpc-test\media\list30' | Out-Null
        $mpcpl = [Text.StringBuilder]::new()
        [void] $mpcpl.AppendLine('MPCPLAYLIST')
        foreach ($i in 1..30) {
            $name = '{0:00}.mkv' -f $i
            Copy-Item 'C:\mpc-test\media\stereo.mkv' "C:\mpc-test\media\list30\$name"
            [void] $mpcpl.AppendLine("$i,type,0")
            [void] $mpcpl.AppendLine("$i,filename,C:\mpc-test\media\list30\$name")
        }
        [IO.File]::WriteAllText('C:\mpc-test\media\list30.mpcpl', $mpcpl.ToString(), [Text.UTF8Encoding]::new($true))
        # A folder for the folder-add duplicate case: a.mkv with a subtitle beside it, and b.mkv with
        # b.wav, which autoload attaches to b.mkv's entry as an audio dub.
        if (Test-Path 'C:\mpc-test\media\dupadd') { Remove-Item 'C:\mpc-test\media\dupadd' -Recurse -Force }
        New-Item -ItemType Directory 'C:\mpc-test\media\dupadd' | Out-Null
        Copy-Item 'C:\mpc-test\media\stereo.mkv' 'C:\mpc-test\media\dupadd\a.mkv'
        Copy-Item 'C:\mpc-test\media\twotracks.mkv' 'C:\mpc-test\media\dupadd\b.mkv'
        Copy-Item 'C:\mpc-test\media\dub.wav' 'C:\mpc-test\media\dupadd\b.wav'
        [IO.File]::WriteAllText('C:\mpc-test\media\dupadd\a.srt', "1`r`n00:00:00,500 --> 00:00:02,000`r`nsub`r`n", [Text.Encoding]::ASCII)
        # Playlists that list themselves, for the m3u recursion cases. self.m3u lists clip.mkv (stereo.mkv), then
        # itself by its bare name and again by another spelling, upper case through ..\. a.m3u lists a.mkv
        # (stereo.mkv) and b.m3u, which lists b.mkv (twotracks.mkv, 1200 Hz on its default track) and a.m3u.
        if (Test-Path 'C:\mpc-test\media\m3u') { Remove-Item 'C:\mpc-test\media\m3u' -Recurse -Force }
        New-Item -ItemType Directory 'C:\mpc-test\media\m3u' | Out-Null
        Copy-Item 'C:\mpc-test\media\stereo.mkv' 'C:\mpc-test\media\m3u\clip.mkv'
        Copy-Item 'C:\mpc-test\media\stereo.mkv' 'C:\mpc-test\media\m3u\a.mkv'
        Copy-Item 'C:\mpc-test\media\twotracks.mkv' 'C:\mpc-test\media\m3u\b.mkv'
        $ascii = [Text.Encoding]::ASCII
        [IO.File]::WriteAllText('C:\mpc-test\media\m3u\self.m3u', "#EXTM3U`r`nclip.mkv`r`nself.m3u`r`n..\m3u\SELF.m3u`r`n", $ascii)
        [IO.File]::WriteAllText('C:\mpc-test\media\m3u\a.m3u', "#EXTM3U`r`na.mkv`r`nb.m3u`r`n", $ascii)
        [IO.File]::WriteAllText('C:\mpc-test\media\m3u\b.m3u', "#EXTM3U`r`nb.mkv`r`na.m3u`r`n", $ascii)
    }

    $version = Invoke-Command -Session $session { (Get-Item 'C:\mpc-test\player\mpc-hc64.exe').VersionInfo.ProductVersion }
    Note Gray "player under test: $version from $playerDir"

    # --- one case ---------------------------------------------------------------

    function Invoke-PlayerCase {
        param(
            [string] $Name,
            [string] $Clip,
            [string] $Switches = '/play /close',
            [hashtable] $Settings = @{},
            [string] $PlugModes = '',          # non-empty: plug the virtual monitor with these modes for the case
            [int] $PluggedScale = 0,           # with PlugModes: the plugged monitor's display scale in percent for
                                               # the case (the primary stays at 100%); {plugged} in a setting is
                                               # replaced on the guest by that monitor's device name
            [double] $CaptureAtSec = 0,
            [double] $CloseAtSec = 0,          # non-zero: close the player's window at this time instead of /close
            [ValidateSet('WM_CLOSE', 'SC_CLOSE')] [string] $CloseKind = 'WM_CLOSE',
            [switch] $CloseWhenWindowAppears,  # close the moment a main window exists, not at CloseAtSec
            [int] $CloseRepeat = 1,            # send the close this many times, 50 ms apart
            [int] $RedirectStorm = 0,          # launch this many redirecting second instances mid-playback
            [string[]] $RedirectFiles = @(),   # the files they carry, in rotation
            [double] $StormAtSec = 2,
            [int] $StormIntervalMs = 150,
            [string[]] $SecondArgumentLine = @(), # at SecondAtSec the guest launches one more instance per command line,
                                               # 300 ms apart: close enough to arrive as one selection
            [double] $SecondAtSec = 2,
            [string] $PostCommands = '',         # comma-separated <seconds>:<command id>, posted as WM_COMMAND to the
                                               # player's window at each time (e.g. '2:895,8:887'); the form
                                               # <seconds>:msg:<msg>:<wParam> (decimal, e.g. '3:msg:16:0') posts
                                               # that raw message to the player's frame instead
            [string] $ProbeAt = '',              # comma-separated seconds: at each, the guest reads the player's
                                               # playlist list control (count, selection, scroll, scrollbars)
                                               # into the run's probes array
            [string[]] $HttpAt = @(),          # '<sec>|<method>|<path>|<body>' web requests, run in the same
                                               # time-ordered sequence as the posts and probes; answers land in
                                               # the run's http array, bodies in http-<n>.bin files
            [int] $HttpPort = 13579,           # the port the profile's WebServerPort must match
            [string] $CloseDialogAt = '',      # comma-separated <sec>:<window title>: at each, post IDCANCEL to
                                               # that window of the player's process (a modal it raised)
            [switch] $KeepProfile,             # keep the history file of the previous case: this case is its second run
            [switch] $NoUpdaterSetting,        # leave UpdaterAutoCheck out of the profile, so the first-run
                                               # update-check prompt appears (the case that is about that prompt)
            [hashtable] $Renderer = @{},       # MPC Video Renderer's own settings, which live in the registry
            [hashtable] $IniSections = @{},    # whole ini sections besides [Settings], for the internal filters
            [string] $AcceptDialogAt = '',     # like CloseDialogAt, but posts IDOK: accepts the dialog (the RAR
                                               # entry selector's Select button, which no other option can press)
            [string] $ControlAt = ''           # comma-separated <sec>:probe:<ctrl>, <sec>:combo:<ctrl>:<item data>,
                                               # <sec>:cmd:<ctrl>:<command id>: steps on a dialog control found by
                                               # its id (so a translated title does not matter); the run's
                                               # controls array records each
        )
        $tag = '{0}-{1}' -f $Name, (Get-Date -Format 'HHmmss')
        $guestOut = "C:\mpc-test\out\$tag.json"
        $guestPng = "C:\mpc-test\out\$tag.png"

        # A fresh portable profile: an ini beside the exe puts the player in ini mode, and nothing of the last
        # case -- or of whoever used this guest before -- carries over. UpdaterAutoCheck must be present or
        # the first-run prompt blocks an unattended player; -NoUpdaterSetting leaves it out, for the case
        # that is about that prompt.
        $ini = [ordered]@{ UpdaterAutoCheck = 0; KeepHistory = 0; RememberFilePos = 0; Loop = 0; AllowMultipleInstances = 0; LogoFile = ''; ShowOSD = 0 }
        foreach ($k in $Settings.Keys) { $ini[$k] = $Settings[$k] }
        if ($NoUpdaterSetting) { $ini.Remove('UpdaterAutoCheck') }
        $iniText = "[Settings]`r`n" + (($ini.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join "`r`n") + "`r`n"
        foreach ($section in $IniSections.Keys) {
            $body = $IniSections[$section]
            $iniText += "`r`n[$section]`r`n" + (($body.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join "`r`n") + "`r`n"
        }
        $rendererJson = if ($Renderer.Count) { $Renderer | ConvertTo-Json -Compress } else { '' }

        # An empty Clip runs the player with no file on the command line: a case that needs the playlist
        # restored at startup must not have a command-line open replace it.
        $argumentLine = if ($Clip) { ('"C:\mpc-test\media\{0}" {1}' -f $Clip, $Switches).Trim() } else { $Switches.Trim() }
        # Each later command line carries quoted paths, and no quoting survives the hand-built task line: each goes
        # over as base64 of the UTF-8 string (nothing but [A-Za-z0-9+/=]), comma-joined, and the guest decodes them.
        # The web requests go the same way: their bodies hold ampersands and quotes.
        $secondEncoded = (@($SecondArgumentLine | Where-Object { $_ } | ForEach-Object { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($_)) })) -join ','
        $httpEncoded = (@($HttpAt | Where-Object { $_ } | ForEach-Object { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($_)) })) -join ','
        # The casts are parenthesised: in a command's argument list a bare [bool]$x is the string "[bool]False",
        # which is true on the other side.
        $guest = Invoke-Command -Session $session -ArgumentList $iniText, $PlugModes, $argumentLine, $guestOut, $guestPng, $CaptureAtSec, $CloseAtSec, ([bool]$KeepProfile), $consoleUser, $CloseKind, ([bool]$CloseWhenWindowAppears), $CloseRepeat, $RedirectStorm, ($RedirectFiles -join ','), $StormAtSec, $StormIntervalMs, $rendererJson, $secondEncoded, $SecondAtSec, $PostCommands, $ProbeAt, $httpEncoded, $HttpPort, $CloseDialogAt, $AcceptDialogAt, $ControlAt, $PluggedScale {
            param($iniText, $plugModes, $argumentLine, $out, $png, $captureAt, $closeAt, $keepProfile, $user, $closeKind, $closeOnWindow, $closeRepeat, $redirectStorm, $redirectFiles, $stormAtSec, $stormIntervalMs, $rendererJson, $secondEncoded, $secondAtSec, $postCommands, $probeAt, $httpAt, $httpPort, $closeDialogAt, $acceptDialogAt, $controlAt, $pluggedScale)
            # The session is shared with the driver install scripts, which leave it on 'Stop'; a native tool
            # writing to stderr would then end the case instead of being a result.
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
            # The settings are always this case's own; the history (mpc-hc64.history.ini, where positions and
            # track choices live) is kept only when the case says it is a second run.
            Get-ChildItem 'C:\mpc-test\player' -Filter '*.ini' |
                Where-Object { -not ($keepProfile -and $_.Name -like '*.history.ini') } |
                ForEach-Object { [IO.File]::Delete($_.FullName) }
            [IO.File]::WriteAllText('C:\mpc-test\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)
            # The renderer's settings go to the guest as a file: the runner applies them as the console
            # user, whose hive is the one the player reads, and puts them back when the case ends.
            $rendererFile = 'C:\mpc-test\renderer.json'
            Remove-Item $rendererFile -ErrorAction SilentlyContinue
            if ($rendererJson) { [IO.File]::WriteAllText($rendererFile, $rendererJson) }

            $plug = $null
            if ($plugModes) {
                $status = & 'C:\vdisplay\vdisplayctl.exe' status | ConvertFrom-Json
                if ($status.connectors[0].plugged) { & 'C:\vdisplay\vdisplayctl.exe' unplug 0 | Out-Null; Start-Sleep -Seconds 2 }
                & 'C:\vdisplay\vdisplayctl.exe' plug 0 --modes $plugModes --name MPCTEST | Out-Null
                $plug = (& 'C:\vdisplay\vdisplayctl.exe' wait 0 --timeout 30000 | Out-String)
                Start-Sleep -Seconds 2      # let the shell settle on the new desktop before a window is placed on it
            }

            $taskArgs = "-NoProfile -ExecutionPolicy Bypass -File C:\mpc-test\Run-PlayerCase.guest.ps1 -Exe C:\mpc-test\player\mpc-hc64.exe -ArgumentLine `"$($argumentLine.Replace('"','\"'))`" -Out $out -CaptureAtSec $captureAt -CapturePath $png -CloseAtSec $closeAt$(if ($rendererJson) { ' -RendererFile C:\mpc-test\renderer.json' })"
            # Only the non-defaults go on the line: it is built by hand, and a plain case should read as one.
            # The redirect files are paths under C:\mpc-test\media (no commas, no spaces), joined for the ride and
            # split again on the guest.
            if ($closeKind -ne 'WM_CLOSE') { $taskArgs += " -CloseKind $closeKind" }
            if ($closeOnWindow) { $taskArgs += ' -CloseWhenWindowAppears' }
            if ($closeRepeat -gt 1) { $taskArgs += " -CloseRepeat $closeRepeat" }
            if ($redirectStorm -gt 0) {
                $taskArgs += " -RedirectStorm $redirectStorm -StormAtSec $stormAtSec -StormIntervalMs $stormIntervalMs"
                if ($redirectFiles) { $taskArgs += (' -RedirectFiles "{0}"' -f $redirectFiles) }
            }
            if ($secondEncoded) {
                $taskArgs += " -SecondArgumentLine $secondEncoded"
                if ($secondAtSec -ne 2) { $taskArgs += " -SecondAtSec $secondAtSec" }
            }
            # Digits, dots, colons, commas and the letters of "msg" only: survives the hand-built line with plain quoting.
            if ($postCommands) { $taskArgs += (' -PostCommands "{0}"' -f $postCommands) }
            if ($probeAt) { $taskArgs += (' -ProbeAt "{0}"' -f $probeAt) }
            if ($httpAt) { $taskArgs += " -HttpAt $httpAt -HttpPort $httpPort" }
            if ($closeDialogAt) { $taskArgs += (' -CloseDialogAt "{0}"' -f $closeDialogAt) }
            if ($acceptDialogAt) { $taskArgs += (' -AcceptDialogAt "{0}"' -f $acceptDialogAt) }
            if ($controlAt) { $taskArgs += (' -ControlAt "{0}"' -f $controlAt) }
            if ($pluggedScale) { $taskArgs += " -PluggedScale $pluggedScale" }
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcPlaybackCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcPlaybackCase'
            $taskStarted = Get-Date
            $deadline = $taskStarted.AddSeconds(90)
            while (-not (Test-Path $out) -and (Get-Date) -lt $deadline) {
                Start-Sleep -Seconds 2
            }
            Unregister-ScheduledTask -TaskName 'MpcPlaybackCase' -Confirm:$false
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force

            if ($plugModes) {
                & 'C:\vdisplay\vdisplayctl.exe' unplug 0 | Out-Null
                # Windows plays its device-disconnect chord for the unplug. It opens the shared engine stream, and
                # the next case's player would join that same stream and have the chord at the start of its
                # capture. Let it finish and the stream close first.
                Start-Sleep -Seconds 4
            }

            [pscustomobject]@{
                Json = if (Test-Path $out) { Get-Content $out -Raw } else { $null }
                Plug = $plug
                HasPng = Test-Path $png
                History = if (Test-Path 'C:\mpc-test\player\mpc-hc64.history.ini') { Get-Content 'C:\mpc-test\player\mpc-hc64.history.ini' -Raw } else { $null }
                # The settings as the player's own shutdown left them; ReadAllText detects the UTF-16 BOM.
                Ini = if (Test-Path 'C:\mpc-test\player\mpc-hc64.ini') { [IO.File]::ReadAllText('C:\mpc-test\player\mpc-hc64.ini') } else { $null }
            }
        }
        if (-not $guest.Json) { throw "case $Name produced no result on the guest" }
        $run = $guest.Json | ConvertFrom-Json
        Set-Content (Join-Path $OutDir "$Name.guest.json") $guest.Json

        # The audio captures for this case: written by the driver between the case's start and finish, one per
        # render stream. A case that plays one file has one; a case whose player opens another file (next file in
        # folder) has one per file, in time order. Wav is the largest, Wavs all of them oldest first.
        $from = [datetime]$run.started; $to = ([datetime]$run.finished).AddSeconds(1)
        $wav = $null; $wavs = @()
        $hits = @(Invoke-Command -Session $session -ArgumentList $from, $to {
            param($from, $to)
            Get-ChildItem 'C:\Windows\System32\drivers\DriverData\Audio_Samples\SimpleAudioSample' -Filter *.wav -ErrorAction SilentlyContinue |
                Where-Object { $_.Length -gt 1000 -and $_.LastWriteTime -ge $from -and $_.LastWriteTime -le $to } |
                Sort-Object LastWriteTime | Select-Object FullName, Length
        })
        for ($i = 0; $i -lt $hits.Count; $i++) {
            $local = Join-Path $OutDir ('{0}.{1}.wav' -f $Name, ($i + 1))
            Copy-Item -FromSession $session $hits[$i].FullName $local -Force
            $wavs += $local
        }
        if ($hits.Count) {
            $largest = $hits | Sort-Object Length | Select-Object -Last 1
            $wav = $wavs[[array]::IndexOf(@($hits.FullName), $largest.FullName)]
        }

        $png = $null
        if ($guest.HasPng) { $png = Join-Path $OutDir "$Name.png"; Copy-Item -FromSession $session $guestPng $png -Force }

        # The bodies of the case's web requests, saved by the guest beside the result JSON as http-<n>.bin.
        $httpFiles = @()
        if ($HttpAt.Count -gt 0 -and $run.http) {
            foreach ($answer in @($run.http)) {
                if ($answer.file) {
                    $local = Join-Path $OutDir ('{0}.{1}' -f $Name, $answer.file)
                    Copy-Item -FromSession $session (Join-Path 'C:\mpc-test\out' $answer.file) $local -Force
                    $httpFiles += $local
                }
            }
        }

        # Files the control steps saved beside the result (the grip and status bar crops, desktop shots), named after it on the guest.
        foreach ($step in @($(if ($run.PSObject.Properties['controls']) { $run.controls }))) {
            if ($step.PSObject.Properties['file'] -and $step.file) {
                Copy-Item -FromSession $session (Join-Path 'C:\mpc-test\out' $step.file) (Join-Path $OutDir ($step.file -replace '^.*-(grip|sbar|shot|vrows)-', "$Name-`$1-")) -Force
            }
        }

        if ($guest.History) { Set-Content (Join-Path $OutDir "$Name.history.ini") $guest.History }
        if ($guest.Ini) { Set-Content (Join-Path $OutDir "$Name.ini") $guest.Ini }

        [pscustomobject]@{ Run = $run; Wav = $wav; Wavs = $wavs; Png = $png; Plug = $guest.Plug; History = $guest.History; Ini = $guest.Ini; HttpFiles = $httpFiles }
    }

    # One /slave API case: the profile is written exactly as for Invoke-PlayerCase, then
    # Run-ApiCase.guest.ps1 runs as the console user. The guest hosts a window the player
    # connects back to (started with /slave <hwnd>), sends the case's commands as WM_COPYDATA
    # at their times -- dwData the CMD_ code, lpData the UTF-16 payload, as src/MPCTestAPI does --
    # records every reply in order, and closes the player with CMD_CLOSEAPP. Commands is a list
    # of '<seconds>:<CMD name or number>:<payload>' (MpcApi.h names; the payload may be empty);
    # they ride base64 because quoting does not survive the hand-built task line. The asserting
    # below reads the recorded replies from the result JSON.
    function Invoke-ApiCase {
        param(
            [string] $Name,
            [string] $Clip,
            [string[]] $Commands = @(),
            [hashtable] $Settings = @{},
            [double] $CloseAtSec = 0          # zero: CMD_CLOSEAPP two seconds after the last command
        )
        $tag = '{0}-{1}' -f $Name, (Get-Date -Format 'HHmmss')
        $guestOut = "C:\mpc-test\out\$tag.json"

        # The same fresh portable profile as a player case; nothing of the last case carries over.
        $ini = [ordered]@{ UpdaterAutoCheck = 0; KeepHistory = 0; RememberFilePos = 0; Loop = 0; AllowMultipleInstances = 0; LogoFile = ''; ShowOSD = 0 }
        foreach ($k in $Settings.Keys) { $ini[$k] = $Settings[$k] }
        $iniText = "[Settings]`r`n" + (($ini.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join "`r`n") + "`r`n"

        $commandsEncoded = (@($Commands | Where-Object { $_ } | ForEach-Object { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($_)) })) -join ','

        $guest = Invoke-Command -Session $session -ArgumentList $iniText, $Clip, $commandsEncoded, $CloseAtSec, $guestOut, $consoleUser {
            param($iniText, $clip, $commandsEncoded, $closeAtSec, $out, $user)
            # The session is shared with the driver install scripts, which leave it on 'Stop'; a native tool
            # writing to stderr would then end the case instead of being a result.
            $ErrorActionPreference = 'Continue'
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
            Get-ChildItem 'C:\mpc-test\player' -Filter '*.ini' | ForEach-Object { [IO.File]::Delete($_.FullName) }
            [IO.File]::WriteAllText('C:\mpc-test\player\mpc-hc64.ini', $iniText, [Text.Encoding]::Unicode)

            $taskArgs = "-NoProfile -ExecutionPolicy Bypass -File C:\mpc-test\Run-ApiCase.guest.ps1 -Exe C:\mpc-test\player\mpc-hc64.exe -Clip `"C:\mpc-test\media\$clip`" -Out $out"
            if ($commandsEncoded) { $taskArgs += " -Commands $commandsEncoded" }
            if ($closeAtSec -gt 0) { $taskArgs += " -CloseAtSec $closeAtSec" }
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $taskArgs
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcApiCase' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcApiCase'
            $deadline = (Get-Date).AddSeconds(90)
            while (-not (Test-Path $out) -and (Get-Date) -lt $deadline) {
                Start-Sleep -Seconds 2
            }
            Unregister-ScheduledTask -TaskName 'MpcApiCase' -Confirm:$false
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force

            [pscustomobject]@{
                Json = if (Test-Path $out) { Get-Content $out -Raw } else { $null }
            }
        }
        if (-not $guest.Json) { throw "case $Name produced no result on the guest" }
        $run = $guest.Json | ConvertFrom-Json
        Set-Content (Join-Path $OutDir "$Name.guest.json") $guest.Json

        # The audio captures of the run, same window and copy-back as Invoke-PlayerCase: the mute
        # case reads the muted stretch off the WAV.
        $from = [datetime]$run.started; $to = ([datetime]$run.finished).AddSeconds(1)
        $wav = $null; $wavs = @()
        $hits = @(Invoke-Command -Session $session -ArgumentList $from, $to {
            param($from, $to)
            Get-ChildItem 'C:\Windows\System32\drivers\DriverData\Audio_Samples\SimpleAudioSample' -Filter *.wav -ErrorAction SilentlyContinue |
                Where-Object { $_.Length -gt 1000 -and $_.LastWriteTime -ge $from -and $_.LastWriteTime -le $to } |
                Sort-Object LastWriteTime | Select-Object FullName, Length
        })
        for ($i = 0; $i -lt $hits.Count; $i++) {
            $local = Join-Path $OutDir ('{0}.{1}.wav' -f $Name, ($i + 1))
            Copy-Item -FromSession $session $hits[$i].FullName $local -Force
            $wavs += $local
        }
        if ($hits.Count) {
            $largest = $hits | Sort-Object Length | Select-Object -Last 1
            $wav = $wavs[[array]::IndexOf(@($hits.FullName), $largest.FullName)]
        }

        [pscustomobject]@{ Run = $run; Wav = $wav; Wavs = $wavs }
    }

    # The value of a key in one section of an ini read as text; $null when the ini, the section or the key
    # is absent. Split on the section headers like Get-RememberedPosition does.
    function Get-IniValue {
        param([string] $Ini, [string] $Section, [string] $Key)
        if (-not $Ini) { return $null }
        foreach ($s in ($Ini -split '(?m)^\[')) {
            if ($s -match ('^' + [regex]::Escape($Section) + '\]') -and $s -match ('(?m)^' + [regex]::Escape($Key) + '=(.*)$')) {
                return $Matches[1].Trim()
            }
        }
        $null
    }

    # The position the history file holds for a clip, in seconds; $null when there is no entry. An entry is a
    # section with a Filename line ending in the clip's name and a FilePosition line in milliseconds.
    function Get-RememberedPosition {
        param([string] $History, [string] $Clip)
        if (-not $History) { return $null }
        foreach ($section in ($History -split '(?m)^\[')) {
            if ($section -match ('(?m)^Filename=.*\\' + [regex]::Escape($Clip) + '\s*$') -and $section -match '(?m)^FilePosition=(\d+)') {
                return [int]$Matches[1] / 1000.0
            }
        }
        $null
    }

    # The [Toolbars\PlayerToolBar] ini keys for a saved toolbar layout: ButtonSequence, the vector of
    # command ids as the player's ini binary encoding -- two chars 'A'..'P' per byte, low nibble first
    # (BinaryToAP in Profile.cpp, what WriteProfileBinary writes) -- over the little-endian int32 ids,
    # and ButtonSequenceSize its byte count. GetProfileVectorInt (mplayerc.cpp) reads the size first
    # and keeps the vector only when the binary decodes to exactly that many bytes, so the two must
    # agree. ButtonLayoutRevision, when a case wants one, is added on top as a plain integer.
    function Get-ButtonSequenceIni {
        param([int[]] $Ids)
        $text = [Text.StringBuilder]::new()
        foreach ($id in $Ids) {
            foreach ($byte in [BitConverter]::GetBytes($id)) {
                [void] $text.Append([char](65 + ($byte -band 0x0F)))
                [void] $text.Append([char](65 + (($byte -shr 4) -band 0x0F)))
            }
        }
        [ordered]@{ ButtonSequence = $text.ToString(); ButtonSequenceSize = 4 * $Ids.Count }
    }

    # A RECT (four little-endian int32s, left/top/right/bottom) in the same 'A'..'P'
    # ini binary encoding -- which is how [Settings] LastWindowRect is stored, so a
    # case can seed the player's window position and size (with RememberWindowPos and
    # RememberWindowSize on).
    function Get-RectIniBinary {
        param([int] $Left, [int] $Top, [int] $Right, [int] $Bottom)
        $text = [Text.StringBuilder]::new()
        foreach ($v in @($Left, $Top, $Right, $Bottom)) {
            foreach ($byte in [BitConverter]::GetBytes($v)) {
                [void] $text.Append([char](65 + ($byte -band 0x0F)))
                [void] $text.Append([char](65 + (($byte -shr 4) -band 0x0F)))
            }
        }
        $text.ToString()
    }

    function Test-Audio {
        param([string] $Wav, [int[]] $Tones, [double] $Seconds, [double] $Tolerance = 0.4, [double] $SkipSeconds = 0.1)
        if (-not $Wav) { return 'no audio reached the endpoint' }
        # Shared mode: the engine resamples to the mix format, so rate and depth are the engine's, not the
        # clip's. The player starting and stopping the graph costs a little at each end, hence the tolerance.
        # The tones are read from one second starting -SkipSeconds into the signal; no tones checks the
        # duration alone, for a capture whose pitch the case makes no claim about.
        $checkArgs = @()
        if ($Tones) { $checkArgs += '--expect', ($Tones -join ',') }
        $output = & python (Join-Path $vaudio 'tests\wavcheck.py') $Wav @checkArgs --seconds $Seconds --duration-tolerance $Tolerance --skip-seconds $SkipSeconds 2>&1
        if ($LASTEXITCODE -eq 0) { return $null }
        return (($output | Where-Object { "$_" -match '^FAIL' }) -join '; ')
    }

    Add-Type -AssemblyName System.Drawing
    function Get-ColourName {
        param($c)
        if ($c.R -gt 180 -and $c.G -gt 180 -and $c.B -gt 180) { 'white' }
        elseif ($c.R -gt 180 -and $c.G -lt 90 -and $c.B -lt 90) { 'red' }
        elseif ($c.G -gt 180 -and $c.R -lt 90 -and $c.B -lt 90) { 'green' }
        elseif ($c.B -gt 180 -and $c.R -lt 90 -and $c.G -lt 90) { 'blue' }
        elseif ($c.R -gt 180 -and $c.B -gt 180 -and $c.G -lt 90) { 'magenta' }
        elseif ($c.G -gt 180 -and $c.B -gt 180 -and $c.R -lt 90) { 'cyan' }
        elseif ($c.R -gt 180 -and $c.G -gt 180 -and $c.B -lt 90) { 'yellow' }
        elseif ($c.R -lt 40 -and $c.G -lt 40 -and $c.B -lt 40) { 'black' }
        else { "($($c.R),$($c.G),$($c.B))" }
    }

    # Where a picture of the given shape lands when it is fitted, centred, into the screen; then the colour a
    # quarter of the way in from each of its corners.
    function Test-Picture {
        param([string] $Png, $Picture)
        if (-not $Png) { return 'no frame was captured' }
        $bmp = [System.Drawing.Bitmap]::FromFile($Png)
        try {
            $scale = [math]::Min($bmp.Width / $Picture.width, $bmp.Height / $Picture.height)
            $w = $Picture.width * $scale; $h = $Picture.height * $scale
            $x0 = ($bmp.Width - $w) / 2; $y0 = ($bmp.Height - $h) / 2
            $points = [ordered]@{
                topLeft = @(0.25, 0.25); topRight = @(0.75, 0.25); bottomLeft = @(0.25, 0.75); bottomRight = @(0.75, 0.75)
            }
            $wrong = foreach ($corner in $points.Keys) {
                $p = $points[$corner]
                $got = Get-ColourName $bmp.GetPixel([int]($x0 + $w * $p[0]), [int]($y0 + $h * $p[1]))
                $want = $Picture.corners.$corner
                if ($got -ne $want) { "$corner is $got, expected $want" }
            }
            if ($wrong) { return ($wrong -join '; ') }
            return $null
        } finally { $bmp.Dispose() }
    }

    # Which subtitle band is in the captured frame. The subtitle clips draw one solid magenta or cyan band; the
    # frame is scanned for those two colours (the quadrant picture has neither) rather than sampled at one point,
    # because where the renderer puts a drawing is not what this case is about.
    function Test-Band {
        param([string] $Png, [string] $Expected, [hashtable] $Meaning = @{})
        if (-not $Png) { return 'no frame was captured' }
        $bmp = [System.Drawing.Bitmap]::FromFile($Png)
        $count = @{ magenta = 0; cyan = 0 }
        try {
            for ($y = 0; $y -lt $bmp.Height; $y += 6) {
                for ($x = 0; $x -lt $bmp.Width; $x += 6) {
                    $name = Get-ColourName $bmp.GetPixel($x, $y)
                    if ($count.ContainsKey($name)) { $count[$name]++ }
                }
            }
        } finally { $bmp.Dispose() }
        $found = @($count.Keys | Where-Object { $count[$_] -ge 200 })   # 200 samples at step 6 is 7200 px, a band is far more
        if ($found -contains $Expected) { return $null }
        if ($found.Count -eq 0) { return "no subtitle band in the frame, expected $Expected" }
        $other = $found[0]
        if ($Meaning.ContainsKey($other)) { return "the band is $other, expected ${Expected}: $($Meaning[$other])" }
        return "the band is $other, expected $Expected"
    }

    # The average RMS of a capture's non-silent windows (Get-ToneTimeline.ps1 reads one per
    # window; hz > 0 marks the non-silent ones), skipping the first and the last window where
    # the stream starts and stops. For the case that compares loudness between two runs.
    function Get-CaptureRms {
        param([string] $Wav)
        if (-not $Wav) { return $null }
        $windows = @(& (Join-Path $PSScriptRoot 'Get-ToneTimeline.ps1') -Wav $Wav | Where-Object { $_.hz -gt 0 })
        if ($windows.Count -lt 4) { return $null }
        $windows = $windows[1..($windows.Count - 2)]
        [double] ($windows | Measure-Object rms -Average).Average
    }

    # A case runs when -Case was not given or its name matches one of the patterns. A case the filter skips is
    # not counted at all: its Complete-Case never runs, so it is neither a pass, a fail, nor a skip.
    function Test-CaseSelected {
        param([string] $Name)
        foreach ($pattern in $Case) { if ($Name -like $pattern) { return $true } }
        return ($Case.Count -eq 0)
    }

    # What a flat field should come out as, worked out from the file: PQ to nits, the conversion's
    # fixed curve at the display target, then the sRGB transfer. Checking a renderer against another
    # renderer only says they agree; this says whether the arithmetic is right.
    function Get-FieldLevel {
        param($Field, [double] $DisplayNits)
        $peak = if ($Field.depth -eq 10) { 1023.0 } else { 255.0 }
        $black = if ($Field.depth -eq 10) { 64.0 } else { 16.0 }
        $white = if ($Field.depth -eq 10) { 940.0 } else { 235.0 }
        $signal = if ($Field.range -eq 'limited') { ($Field.code - $black) / ($white - $black) } else { $Field.code / $peak }
        if ($Field.transfer -eq 'hlg') {
            # The fixed EVR-CP/Sync HLG-to-SDR pass (f185a85594, src/filters/renderer/VideoRenderers/
            # HLGToSDR.h): the inverse OETF, the 1.2 system gamma, the GAIN over REF_WHITE^gamma
            # scaling, a soft knee at 0.60, and gamma 2.0 back. A neutral field is unaffected by
            # the BT.2020->BT.709 matrix (its rows sum to 1), so the level is exact for a grey.
            $e = $signal
            if ($e -le 0.5) { $scene = $e * $e / 3.0 } else { $scene = ([math]::Exp(($e - 0.55991073) / 0.17883277) + 0.28466892) / 12.0 }
            $display = [math]::Pow($scene, 1.2)
            $sdr = $display * (0.57 / [math]::Pow(0.2640, 1.2))
            if ($sdr -gt 0.60) { $knee = $sdr - 0.60; $sdr = 0.60 + 0.40 * $knee / ($knee + 0.40) }
            return [math]::Round([math]::Pow([math]::Min([math]::Max($sdr, 0.0), 1.0), 0.5) * 255.0, 1)
        }
        if ($Field.transfer -ne 'pq') { return [math]::Round($signal * 255.0, 1) }   # SDR: the expansion, no curve

        $m1 = 0.1593017578125; $m2 = 78.84375
        $c1 = 0.8359375; $c2 = 18.8515625; $c3 = 18.6875
        $ep = [math]::Pow($signal, 1.0 / $m2)
        $linear = [math]::Pow([math]::Max($ep - $c1, 0.0) / ($c2 - $c3 * $ep), 1.0 / $m1)   # 1.0 is 10000 nits
        $x = $linear * (10000.0 / $DisplayNits)
        $hable = {
            param([double] $v)
            $a = 0.15; $b = 0.50; $cc = 0.10; $d = 0.20; $e = 0.02; $f = 0.30
            (($v * ($a * $v + $cc * $b) + $d * $e) / ($v * ($a * $v + $b) + $d * $f)) - $e / $f
        }
        $mapped = (& $hable $x) / (& $hable 4.8)
        $mapped = [math]::Min([math]::Max($mapped, 0.0), 1.0)
        [math]::Round([math]::Pow($mapped, 1.0 / 2.2) * 255.0, 1)
    }

    # The field fills the screen, so the middle of it is the picture wherever it was fitted.
    function Test-FlatField {
        param([string] $Png, $Field, [double] $DisplayNits, [double] $Tolerance = 4.0)
        if (-not $Png) { return 'no frame was captured' }
        $want = Get-FieldLevel $Field $DisplayNits
        $bmp = [System.Drawing.Bitmap]::FromFile($Png)
        try {
            $sum = 0.0; $n = 0
            for ($y = [int]($bmp.Height * 0.4); $y -lt [int]($bmp.Height * 0.6); $y += 4) {
                for ($x = [int]($bmp.Width * 0.4); $x -lt [int]($bmp.Width * 0.6); $x += 4) {
                    $p = $bmp.GetPixel($x, $y)
                    $sum += ($p.R + $p.G + $p.B) / 3.0; $n++
                }
            }
            $got = [math]::Round($sum / $n, 1)
        } finally { $bmp.Dispose() }
        if ([math]::Abs($got - $want) -gt $Tolerance) {
            return "the picture is $got, expected $want from the file (tolerance $Tolerance)"
        }
        return $null
    }

    function Complete-Case {
        param([string] $Name, [string[]] $Problems)
        $Problems = @($Problems | Where-Object { $_ })
        if ($Problems.Count -eq 0) { $script:passed++; Note Green "PASS $Name" }
        else { $script:failed++; Note Red "FAIL ${Name}: $($Problems -join ' | ')" }
    }

    function Get-ProcessProblem {
        param($Run)
        if ($Run.timedOut) { return 'the player did not exit by itself (/close) and had to be killed' }
        if ($Run.exitCode -ne 0) { return "the player exited with code $($Run.exitCode)" }
        return $null
    }

    $seconds = [double]$clips.seconds

    # One unmeasured run first. The first player after a restore is slow to start sounding: 5 to 6 s on both
    # Windows 11 guests (cold disk cache, first loads of the player, LAV and the audio stack), against about
    # 1 s for every run after it. A case timed from launch then measures the guest instead: repeat-file-forever,
    # closed at 10 s, captured 4.0 s and read as a repeat that stopped after the 4 s clip.
    $null = Invoke-PlayerCase -Name 'warm-up' -Clip 'stereo.mkv'
    Get-ChildItem $OutDir -Filter 'warm-up*' | Remove-Item -Force

    # --- cases ------------------------------------------------------------------

    # 1. The baseline every other case stands on: open, play to the end, close, exit 0; the whole clip's audio
    #    arrives, left on the left.
    if (Test-CaseSelected 'plays-to-end-and-exits') {
        $c = Invoke-PlayerCase -Name 'plays-to-end-and-exits' -Clip 'stereo.mkv'
        Complete-Case 'plays-to-end-and-exits' @(
            (Get-ProcessProblem $c.Run),
            (Test-Audio $c.Wav $clips.clips.'stereo.mkv'.audio[0].tones $seconds)
        )
    }

    # 2. The container's default flag picks the audio track: track 2 here, not track 1.
    #    (#99, #1551, #2093, #2673, #3935 -- the most re-reported behaviour in the tracker after file position.)
    if (Test-CaseSelected 'default-audio-track') {
        $c = Invoke-PlayerCase -Name 'default-audio-track' -Clip 'twotracks.mkv'
        $default = @($clips.clips.'twotracks.mkv'.audio | Where-Object default)[0]
        Complete-Case 'default-audio-track' @(
            (Get-ProcessProblem $c.Run),
            (Test-Audio $c.Wav $default.tones $seconds)
        )
    }

    # 3. Fullscreen on a second monitor: the picture fills the monitor it was sent to, the right way up.
    if (Test-CaseSelected 'fullscreen-second-monitor') {
        $c = Invoke-PlayerCase -Name 'fullscreen-second-monitor' -Clip 'stereo.mkv' -Switches '/play /close /fullscreen /monitor 2' -PlugModes '1920x1080@60' -CaptureAtSec 2.5
        Complete-Case 'fullscreen-second-monitor' @(
            (Get-ProcessProblem $c.Run),
            (Test-Picture $c.Png $clips.clips.'stereo.mkv'.picture)
        )
    }

    # 4. Display rotation metadata is honoured, in the direction ffmpeg's own autorotation takes as correct.
    #    (#375, #3832, then #3909 "[Regression bug 3832]".)
    if (Test-CaseSelected 'rotation-metadata') {
        $c = Invoke-PlayerCase -Name 'rotation-metadata' -Clip 'rotated90.mp4' -Switches '/play /close /fullscreen /monitor 2' -PlugModes '1920x1080@60' -CaptureAtSec 2.5
        Complete-Case 'rotation-metadata' @(
            (Get-ProcessProblem $c.Run),
            (Test-Picture $c.Png $clips.clips.'rotated90.mp4'.picture)
        )
    }

    # 4b. The flip and rotate commands reach the renderer: View > Pan&Scan, posted as WM_COMMAND once
    #    the clip is loaded (the commands are disabled before that, and MFC drops a disabled command).
    #    ID_PANSCAN_ROTATEXM (878) flips the picture top to bottom; ID_PANSCAN_ROTATEZ270 (881) turns
    #    it a quarter turn counterclockwise (m_AngleZ 90), which also makes the fitted picture portrait.
    #    Both go through CMainFrame::OnCmdMsg to the handlers in CVideoGeometry (step 6 of the
    #    CMainFrame split), so a command map that stopped routing shows up here as an
    #    unrotated frame.
    $quad = $clips.clips.'long.mkv'.picture
    $viewTurns = [ordered]@{
        'view-flip-vertical' = @{ Command = 878; Picture = [ordered]@{ width = $quad.width; height = $quad.height
            corners = [ordered]@{ topLeft = $quad.corners.bottomLeft; topRight = $quad.corners.bottomRight; bottomLeft = $quad.corners.topLeft; bottomRight = $quad.corners.topRight } } }
        'view-rotate-quarter' = @{ Command = 881; Picture = [ordered]@{ width = $quad.height; height = $quad.width
            corners = [ordered]@{ topLeft = $quad.corners.topRight; topRight = $quad.corners.bottomRight; bottomLeft = $quad.corners.topLeft; bottomRight = $quad.corners.bottomLeft } } }
    }
    foreach ($name in $viewTurns.Keys) {
        if (-not (Test-CaseSelected $name)) { continue }
        $t = $viewTurns[$name]
        $c = Invoke-PlayerCase -Name $name -Clip 'long.mkv' -Switches '/play /fullscreen /monitor 2' -PlugModes '1920x1080@60' `
            -PostCommands "3:$($t.Command)" -CaptureAtSec 5 -CloseAtSec 6.5
        Complete-Case $name @(
            (Get-ProcessProblem $c.Run),
            $(if (-not @($c.Run.posts)[0].delivered) { 'the posted command did not reach a window' }),
            (Test-Picture $c.Png $t.Picture)
        )
    }

    # 4c. Pixel shaders on EVR-CP (DSVidRen 11): the staged Shaders\Invert.hlsl turns the quadrant picture into
    #    its complement, so a shader that reached the renderer shows as cyan / magenta over yellow / black, and
    #    one that did not as the plain picture. The ini selects it as the pre- or post-resize shader, or puts
    #    it in one of two presets. The posted commands are the pre- and post-resize toggles (998, 999) and
    #    next / previous preset (57382, 57384); a preset change applies through the shader-selection event,
    #    not the command. All of it goes through CShaderController (step 9 of the CMainFrame split), so a
    #    command map that stopped routing or a toggle state that stopped being read shows up as the wrong
    #    picture.
    $quad = $clips.clips.'long.mkv'.picture
    $inverted = [ordered]@{ width = $quad.width; height = $quad.height
        corners = [ordered]@{ topLeft = 'cyan'; topRight = 'magenta'; bottomLeft = 'yellow'; bottomRight = 'black' } }
    $presets = @{ '0' = 'a-plain'; PreResize0 = ''; PostResize0 = ''; '1' = 'b-invert'; PreResize1 = 'Invert.hlsl'; PostResize1 = '' }
    $shaderCases = [ordered]@{
        'shader-preresize-applied'      = @{ Shaders = @{ PreResize = 'Invert.hlsl'; PostResize = '' }; Post = ''; Picture = $inverted }
        'shader-preresize-toggled-off'  = @{ Shaders = @{ PreResize = 'Invert.hlsl'; PostResize = '' }; Post = '3:998'; Picture = $quad }
        'shader-postresize-applied'     = @{ Shaders = @{ PreResize = ''; PostResize = 'Invert.hlsl' }; Post = ''; Picture = $inverted }
        'shader-postresize-toggled-off' = @{ Shaders = @{ PreResize = ''; PostResize = 'Invert.hlsl' }; Post = '3:999'; Picture = $quad }
        'shader-preset-next'            = @{ Shaders = @{ PreResize = ''; PostResize = ''; LastPreset = 'a-plain' }; Presets = $true; Post = '3:57382'; Picture = $inverted }
        'shader-preset-prev'            = @{ Shaders = @{ PreResize = 'Invert.hlsl'; PostResize = ''; LastPreset = 'b-invert' }; Presets = $true; Post = '3:57384'; Picture = $quad }
    }
    #    Each case runs again as <name>-mpcvr on MPC Video Renderer (DSVidRen 14, D3D11), which takes the
    #    other branch of SetShaders: the shader files are read and cached by the player itself and the
    #    Shaders11\ twin is substituted. That renderer needs seconds to start on a guest without a GPU,
    #    hence the later times; without an MPCVR\ folder beside the player those variants are skipped.
    $shaderRenderers = [ordered]@{
        ''       = @{ Settings = @{ DSVidRen = 11 }; Renderer = @{}; PostAt = 3; CaptureAt = 5; CloseAt = 6.5 }
        '-mpcvr' = @{ Settings = @{ DSVidRen = 14; LastGPUCheck = 500000 }; Renderer = @{ UseD3D11 = 1 }; PostAt = 10; CaptureAt = 12; CloseAt = 13.5 }
    }
    $shaderMpcvrMissing = -not (Test-Path (Join-Path $playerDir 'MPCVR\MpcVideoRenderer64.ax'))
    foreach ($suffix in $shaderRenderers.Keys) {
        $r = $shaderRenderers[$suffix]
        foreach ($base in $shaderCases.Keys) {
            $name = "$base$suffix"
            if (-not (Test-CaseSelected $name)) { continue }
            if ($suffix -eq '-mpcvr' -and $shaderMpcvrMissing) {
                $skipped++
                Note Yellow "skipped ${name}: the player under test has no MPCVR\MpcVideoRenderer64.ax beside it ($playerDir)"
                continue
            }
            $t = $shaderCases[$base]
            $sections = @{ 'Shaders' = $t.Shaders }
            if ($t.ContainsKey('Presets')) { $sections['Shaders\Presets'] = $presets }
            $post = if ($t.Post) { "$($r.PostAt):$(($t.Post -split ':')[1])" } else { '' }
            $c = Invoke-PlayerCase -Name $name -Clip 'long.mkv' -Switches '/play /fullscreen /monitor 2' -PlugModes '1920x1080@60' `
                -Settings ($r.Settings + @{ PreSizeShadersEnabled = 1; PostSizeShadersEnabled = 1 }) -IniSections $sections -Renderer $r.Renderer `
                -PostCommands $post -CaptureAtSec $r.CaptureAt -CloseAtSec $r.CloseAt
            Complete-Case $name @(
                (Get-ProcessProblem $c.Run),
                $(if ($post -and -not @($c.Run.posts)[0].delivered) { 'the posted command did not reach a window' }),
                (Test-Picture $c.Png $t.Picture)
            )
        }
    }

    # 5. Remember file position, the most re-reported behaviour in the tracker (#1595, #1805, #2287, #2659,
    #    #3182, #3352, #3847). Three runs on one profile: play and close the window part-way, so the player's
    #    own shutdown writes the position; open again, which must resume there; open once more with the
    #    option off, which must start from the beginning although the position is still on file.
    $long = $clips.clips.'long.mkv'
    $remember = @{ RememberFilePos = 1; KeepHistory = 1; RememberPosForLongerThan = 0 }
    $closeAt = 8.0
    $stored = $null     # written by the first run; a filter can run any of the three without the others
    if (Test-CaseSelected 'remember-position-first-run') {
        $a = Invoke-PlayerCase -Name 'remember-position-first-run' -Clip 'long.mkv' -Switches '/play' -Settings $remember -CloseAtSec $closeAt
        $stored = Get-RememberedPosition $a.History 'long.mkv'
        Complete-Case 'remember-position-first-run' @(
            (Get-ProcessProblem $a.Run),
            $(if (-not $a.Run.closeSent) { 'the close request did not reach a window' }),
            (Test-Audio $a.Wav $long.audio[0].tones $closeAt 1.0),
            $(if ($null -eq $stored) { 'no position for the clip in mpc-hc64.history.ini' }
              elseif ([math]::Abs($stored - $closeAt) -gt 1.5) { "history holds position ${stored}s, closed at ${closeAt}s" })
        )
    }

    if (Test-CaseSelected 'remember-position-resumes') {
        $b = Invoke-PlayerCase -Name 'remember-position-resumes' -Clip 'long.mkv' -Settings $remember -KeepProfile
        Complete-Case 'remember-position-resumes' @(
            (Get-ProcessProblem $b.Run),
            $(if ($null -ne $stored) { Test-Audio $b.Wav $long.audio[0].tones ([double]$long.seconds - $stored) 1.5 } else { 'no stored position to resume from' })
        )
    }

    if (Test-CaseSelected 'remember-position-off-starts-over') {
        $c = Invoke-PlayerCase -Name 'remember-position-off-starts-over' -Clip 'long.mkv' -Settings @{ RememberFilePos = 0; KeepHistory = 1 } -KeepProfile
        Complete-Case 'remember-position-off-starts-over' @(
            (Get-ProcessProblem $c.Run),
            (Test-Audio $c.Wav $long.audio[0].tones ([double]$long.seconds) 1.0)
        )
    }

    # 6. Repeat forever, per file: the 4 s clip is still playing when the window is closed at 10 s, and it is the
    #    same tones on the second time round. (#1691, #1850, #2488, #3324, #3738.)
    #    The close is 10 s after launch, so the capture is 10 s less however long the player took to start
    #    sounding: about 0.5 s on the Windows 10 guests, 2.3 s once on a Windows 11 guest, which failed a
    #    +-1 s tolerance. +-3 s: a repeat that does not happen stops after the clip's 4 s, far outside it.
    $stereo = $clips.clips.'stereo.mkv'     # case 7 asserts on it too, so it is defined outside the filters
    if (Test-CaseSelected 'repeat-file-forever') {
        $c = Invoke-PlayerCase -Name 'repeat-file-forever' -Clip 'stereo.mkv' -Switches '/play' -Settings @{ Loop = 1; LoopMode = 0 } -CloseAtSec 10
        Complete-Case 'repeat-file-forever' @(
            (Get-ProcessProblem $c.Run),
            (Test-Audio $c.Wav $stereo.audio[0].tones 10 3.0),
            (Test-Audio $c.Wav $stereo.audio[0].tones 10 3.0 -SkipSeconds 6)
        )
    }

    # 7. After playback: play the next file in the folder. a.mkv (440/880) is followed by b.mkv (1200 on its
    #    default track); with nothing after b the player closes the file and waits, and the window is closed at
    #    12 s. Each file is its own graph, so its own render stream and its own capture: two, in that order,
    #    each the whole clip. The setting is used rather than /playnext because it is the option the reports
    #    are about, and /close would outrank it. (#414, #697, #1419, #2200, #2209, #2579.)
    if (Test-CaseSelected 'next-file-in-folder') {
        $c = Invoke-PlayerCase -Name 'next-file-in-folder' -Clip 'folder\a.mkv' -Switches '/play' -Settings @{ AfterPlayback = 1 } -CloseAtSec 12
        $second = @($clips.clips.'twotracks.mkv'.audio | Where-Object default)[0]
        $problems = @((Get-ProcessProblem $c.Run))
        if ($c.Wavs.Count -ne 2) {
            $problems += "$($c.Wavs.Count) audio stream(s) reached the endpoint, expected 2 (one per file)"
        } else {
            $problems += (Test-Audio $c.Wavs[0] $stereo.audio[0].tones $seconds)
            $problems += (Test-Audio $c.Wavs[1] $second.tones $seconds)
        }
        Complete-Case 'next-file-in-folder' $problems
    }

    # 8. The container's default flag picks the subtitle track: track 2's cyan band at the centre, not track 1's
    #    magenta one, with the internal renderer. (#1551, #2452, #2876, #3283, #3914.)
    if (Test-CaseSelected 'default-subtitle-track') {
        $subs = $clips.clips.'subs.mkv'
        $defaultSub = @($subs.subtitles | Where-Object default)[0]
        $otherSub = @($subs.subtitles | Where-Object { -not $_.default })[0]
        $c = Invoke-PlayerCase -Name 'default-subtitle-track' -Clip 'subs.mkv' -Switches '/play /close /fullscreen /monitor 2' -PlugModes '1920x1080@60' -CaptureAtSec 2.5
        Complete-Case 'default-subtitle-track' @(
            (Get-ProcessProblem $c.Run),
            (Test-Picture $c.Png $subs.picture),
            (Test-Band $c.Png $defaultSub.band @{ $otherSub.band = "track $($otherSub.track) was rendered, which is not the default" })
        )
    }

    # 9. A subtitle file beside the clip, same base name, is loaded by itself and shown. (#1121, #1164, #1894,
    #    #3152.)
    if (Test-CaseSelected 'external-subtitle-autoload') {
        $ext = $clips.clips.'ext.mkv'
        $c = Invoke-PlayerCase -Name 'external-subtitle-autoload' -Clip 'ext.mkv' -Switches '/play /close /fullscreen /monitor 2' -PlugModes '1920x1080@60' -CaptureAtSec 2.5
        Complete-Case 'external-subtitle-autoload' @(
            (Get-ProcessProblem $c.Run),
            (Test-Picture $c.Png $ext.picture),
            (Test-Band $c.Png $ext.sidecar.band)
        )
    }

    # 10-13. MPC Video Renderer, which ships with the player and is picked by DSVidRen 14. Its own
    #    settings are not in the ini: they are in the registry, under the user that runs the player,
    #    which is why these cases pass -Renderer instead of putting them in -Settings.
    #
    #    What is asserted is the level the file implies, worked out by Get-FieldLevel -- not what some
    #    other renderer produces. The two 0.65 cases are each other's control: the same clip at two
    #    display targets must come out at two different levels, so neither can pass on a stuck value.
    #
    #    The capture is late and the clips are long because the renderer takes several seconds to get
    #    going on a guest with no GPU, where it also compiles its shaders. At 3 s the frame is still
    #    the player's logo.
    $rendererIni = @{ DSVidRen = 14; LastGPUCheck = 500000 }
    $rendererLav = @{ 'Internal Filters\LAVVideo\HWAccel' = @{ HWAccel = 0 } }
    $rendererBase = @{ UseD3D11 = 1; ConvertToSdr = 1; SdrToneMapping = 0; HdrPassthrough = 0 }

    # A player built from source has no MPCVR\ folder: only the installer and the release zips make one. Without
    # it these cases do not fail, they hang to a kill on a dark frame, which says nothing about the player. So
    # they are skipped, and the note says where the renderer comes from.
    $mpcvrCases = @('mpcvr-sdr-range', 'mpcvr-hdr-to-sdr-125', 'mpcvr-hdr-to-sdr-200', 'mpcvr-hdr-to-sdr-dark')
    $mpcvrMissing = -not (Test-Path (Join-Path $playerDir 'MPCVR\MpcVideoRenderer64.ax'))
    if ($mpcvrMissing) {
        $wanted = @($mpcvrCases | Where-Object { Test-CaseSelected $_ })
        if ($wanted.Count) {
            $skipped += $wanted.Count
            Note Yellow "skipped $($wanted -join ', '): the player under test has no MPCVR\MpcVideoRenderer64.ax beside it ($playerDir). Copy the MPCVR folder from a release zip (https://github.com/clsid2/mpc-hc/releases) next to mpc-hc64.exe."
        }
        $mpcvrCases = @()
    }

    if ($mpcvrCases -contains 'mpcvr-sdr-range' -and (Test-CaseSelected 'mpcvr-sdr-range')) {
        $field = $clips.clips.'flat_sdr.mkv'.field
        $c = Invoke-PlayerCase -Name 'mpcvr-sdr-range' -Clip 'flat_sdr.mkv' `
            -Switches '/play /close /fullscreen /monitor 2' -PlugModes '1920x1080@60' -CaptureAtSec 12 `
            -Settings $rendererIni -IniSections $rendererLav -Renderer ($rendererBase + @{ DisplayNits = 200 })
        Complete-Case 'mpcvr-sdr-range' @(
            (Get-ProcessProblem $c.Run),
            (Test-FlatField $c.Png $field 200)
        )
    }

    if ($mpcvrCases -contains 'mpcvr-hdr-to-sdr-125' -and (Test-CaseSelected 'mpcvr-hdr-to-sdr-125')) {
        $field = $clips.clips.'flat_pq065.mkv'.field
        $c = Invoke-PlayerCase -Name 'mpcvr-hdr-to-sdr-125' -Clip 'flat_pq065.mkv' `
            -Switches '/play /close /fullscreen /monitor 2' -PlugModes '1920x1080@60' -CaptureAtSec 12 `
            -Settings $rendererIni -IniSections $rendererLav -Renderer ($rendererBase + @{ DisplayNits = 125 })
        Complete-Case 'mpcvr-hdr-to-sdr-125' @(
            (Get-ProcessProblem $c.Run),
            (Test-FlatField $c.Png $field 125)
        )
    }

    if ($mpcvrCases -contains 'mpcvr-hdr-to-sdr-200' -and (Test-CaseSelected 'mpcvr-hdr-to-sdr-200')) {
        $field = $clips.clips.'flat_pq065.mkv'.field
        $c = Invoke-PlayerCase -Name 'mpcvr-hdr-to-sdr-200' -Clip 'flat_pq065.mkv' `
            -Switches '/play /close /fullscreen /monitor 2' -PlugModes '1920x1080@60' -CaptureAtSec 12 `
            -Settings $rendererIni -IniSections $rendererLav -Renderer ($rendererBase + @{ DisplayNits = 200 })
        Complete-Case 'mpcvr-hdr-to-sdr-200' @(
            (Get-ProcessProblem $c.Run),
            (Test-FlatField $c.Png $field 200),
            # the display target must actually have moved the picture, or both cases are reading something stuck
            $(if ($null -eq (Test-FlatField $c.Png $field 125)) { 'the 200 nit picture also passes as 125 nit, so the setting did nothing' })
        )
    }

    if ($mpcvrCases -contains 'mpcvr-hdr-to-sdr-dark' -and (Test-CaseSelected 'mpcvr-hdr-to-sdr-dark')) {
        $field = $clips.clips.'flat_pq025.mkv'.field
        $c = Invoke-PlayerCase -Name 'mpcvr-hdr-to-sdr-dark' -Clip 'flat_pq025.mkv' `
            -Switches '/play /close /fullscreen /monitor 2' -PlugModes '1920x1080@60' -CaptureAtSec 12 `
            -Settings $rendererIni -IniSections $rendererLav -Renderer ($rendererBase + @{ DisplayNits = 200 })
        Complete-Case 'mpcvr-hdr-to-sdr-dark' @(
            (Get-ProcessProblem $c.Run),
            (Test-FlatField $c.Png $field 200)
        )
    }

    # 14-15. clsid2/mpc-hc@a0735130e "Reset internal filters to enabled (once)": UpdateSettings, on loading a
    #    profile at SettingsVersion 8, re-enables every internal source and transform filter once and writes
    #    the profile at APPSETTINGS_VERSION (9 in AppSettings.h); a profile already there is left alone, so a
    #    filter a user turns off after the upgrade stays off. SRC_FLV and TRA_MPEG2 stand in for the two
    #    lists (SrcFiltersKeys/TraFiltersKeys in AppSettings.cpp, both defaulting to 1); they were chosen
    #    because stereo.mkv uses neither, so a filter left off cannot stop the clip playing. They are set
    #    to 0 in [Internal Filters], and what matters is what the player's own exit writes back. The first
    #    case guards the reset itself, the second that it does not run on every launch.
    $filterSection = [ordered]@{ SRC_FLV = 0; TRA_MPEG2 = 0 }
    if (Test-CaseSelected 'filters-reset-once-from-version-8') {
        $c = Invoke-PlayerCase -Name 'filters-reset-once-from-version-8' -Clip 'stereo.mkv' -Settings @{ SettingsVersion = 8 } -IniSections @{ 'Internal Filters' = $filterSection }
        $version = Get-IniValue $c.Ini 'Settings' 'SettingsVersion'
        $src = Get-IniValue $c.Ini 'Internal Filters' 'SRC_FLV'
        $tra = Get-IniValue $c.Ini 'Internal Filters' 'TRA_MPEG2'
        Complete-Case 'filters-reset-once-from-version-8' @(
            (Get-ProcessProblem $c.Run),
            $(if ($null -eq $c.Ini) { 'no mpc-hc64.ini came back from the guest' }),
            $(if ($c.Ini -and $version -ne '9') { "SettingsVersion is $version, expected 9 (APPSETTINGS_VERSION in AppSettings.h)" }),
            $(if ($c.Ini -and ($src -ne '1' -or $tra -ne '1')) { "filters set to 0 came back SRC_FLV=$src TRA_MPEG2=$tra, both expected 1" })
        )
    }

    if (Test-CaseSelected 'filters-kept-off-at-version-9') {
        $c = Invoke-PlayerCase -Name 'filters-kept-off-at-version-9' -Clip 'stereo.mkv' -Settings @{ SettingsVersion = 9 } -IniSections @{ 'Internal Filters' = $filterSection }
        $src = Get-IniValue $c.Ini 'Internal Filters' 'SRC_FLV'
        $tra = Get-IniValue $c.Ini 'Internal Filters' 'TRA_MPEG2'
        Complete-Case 'filters-kept-off-at-version-9' @(
            (Get-ProcessProblem $c.Run),
            $(if ($null -eq $c.Ini) { 'no mpc-hc64.ini came back from the guest' }
              elseif ($src -ne '0' -or $tra -ne '0') { "filters set to 0 came back SRC_FLV=$src TRA_MPEG2=$tra, both expected to stay 0" })
        )
    }

    # 16-20. The command line, and what a second instance's command line does to the running player. With
    #    AllowMultipleInstances=0 the second instance hands its line to the running player over WM_COPYDATA
    #    and exits; the guest runner records its exit as secondExited/secondExitCode, and the player's side
    #    shows in the audio captures (one per file played, oldest first).

    # 16. "Add to MPC-HC playlist" / /add must not pause what is playing: clsid2/mpc-hc@76ee7f64f4 removed the
    #    blanket pause f82f61855e had put in front of every redirected open (#3838). A second instance adds
    #    stereo.mkv at 2 s; the 20 s clip, closed at 8 s, must sound without a break until the close: about 7 s,
    #    since playback starts about a second after launch on the guest. Paused at 2 s it sounds for about 1.4
    #    (measured on 2.6.4).
    if (Test-CaseSelected 'add-keeps-playing') {
        $c = Invoke-PlayerCase -Name 'add-keeps-playing' -Clip 'long.mkv' -Switches '/play' -CloseAtSec 8 `
            -SecondArgumentLine '"C:\mpc-test\media\stereo.mkv" /add'
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $c.Run.secondExited) { $problems += 'the /add instance did not exit within 10 s' }
        elseif ($c.Run.secondExitCode -ne 0) { $problems += "the /add instance exited with code $($c.Run.secondExitCode)" }
        if ($c.Wavs.Count -ne 1) { $problems += "$($c.Wavs.Count) audio stream(s) reached the endpoint, expected 1 (the running clip's)" }
        else { $problems += (Test-Audio $c.Wavs[0] $long.audio[0].tones 7 1.0) }
        Complete-Case 'add-keeps-playing' $problems
    }

    # 17. /start: clsid2/mpc-hc@bb8bf48324 "Fix regression with setting initial startpos" -- f82f61855e had
    #    dropped it. A 20 s clip started at 12 s plays for about 8, not 20.
    if (Test-CaseSelected 'start-position') {
        $c = Invoke-PlayerCase -Name 'start-position' -Clip 'long.mkv' -Switches '/play /close /start 12000'
        Complete-Case 'start-position' @(
            (Get-ProcessProblem $c.Run),
            (Test-Audio $c.Wav $long.audio[0].tones 8 1.0)
        )
    }

    # 18. The same /start through a redirect (same commits, the ProcessCommandLine path): the second instance
    #    hands "long.mkv /start 12000" to the running player, which replaces stereo.mkv and must start long.mkv
    #    at 12 s. Two captures, oldest first: stereo.mkv's ~2 s, then long.mkv's ~8 s.
    if (Test-CaseSelected 'redirect-start-position') {
        $c = Invoke-PlayerCase -Name 'redirect-start-position' -Clip 'stereo.mkv' -Switches '/play' -CloseAtSec 13 `
            -SecondArgumentLine '"C:\mpc-test\media\long.mkv" /start 12000'
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $c.Run.secondExited) { $problems += 'the redirecting instance did not exit within 10 s' }
        elseif ($c.Run.secondExitCode -ne 0) { $problems += "the redirecting instance exited with code $($c.Run.secondExitCode)" }
        if ($c.Wavs.Count -ne 2) { $problems += "$($c.Wavs.Count) audio stream(s) reached the endpoint, expected 2 (one per file)" }
        else { $problems += (Test-Audio $c.Wavs[1] $long.audio[0].tones 8 1.0) }
        Complete-Case 'redirect-start-position' $problems
    }

    # 19. A redirected multi-file open as Explorer makes it: one instance per file, close together.
    #    clsid2/mpc-hc@2ac66df928 (#4171, of #3991 and #4168). The first redirect, third.mkv, replaces the
    #    playlist and starts playing; the second, folder\b.mkv 300 ms later, is within the redirect threshold
    #    (1000 ms), so it is the same selection: it is appended and the selection sorted by path. The fix starts
    #    that sort at index 1, under the playing file. Sorting from 0 moved "folder\b.mkv" in front of
    #    "third.mkv", which was playing at the end of the list with nothing after it, so b.mkv never played.
    #    LoopMode=1 plays the next playlist entry (AfterPlayback=1 is next file in folder, which
    #    DoAfterPlaybackEvent ignores once the playlist holds two entries). Three captures: stereo.mkv's 2 s,
    #    third.mkv, then b.mkv; on the unfixed player playback stops after third.mkv.
    if (Test-CaseSelected 'redirect-multi-file-order') {
        $c = Invoke-PlayerCase -Name 'redirect-multi-file-order' -Clip 'stereo.mkv' -Switches '/play' -Settings @{ LoopMode = 1 } -CloseAtSec 14 `
            -SecondArgumentLine '"C:\mpc-test\media\third.mkv"', '"C:\mpc-test\media\folder\b.mkv"'
        $second = @($clips.clips.'twotracks.mkv'.audio | Where-Object default)[0]     # folder\b.mkv is a copy of twotracks.mkv
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $c.Run.secondExited) { $problems += 'a redirecting instance did not exit within 10 s' }
        elseif ($c.Run.secondExitCode -ne 0) { $problems += "a redirecting instance exited with code $($c.Run.secondExitCode)" }
        if ($c.Wavs.Count -ne 3) { $problems += "$($c.Wavs.Count) audio stream(s) reached the endpoint, expected 3 (stereo.mkv, then third.mkv, then folder\b.mkv)" }
        else {
            $problems += (Test-Audio $c.Wavs[1] $clips.clips.'third.mkv'.audio[0].tones $seconds 1.0)
            $problems += (Test-Audio $c.Wavs[2] $second.tones $seconds 1.0)
        }
        Complete-Case 'redirect-multi-file-order' $problems
    }

    # 20. A video given with /dub and /add is one playlist entry: clsid2/mpc-hc@b18fd6036a (#4232, of #4224),
    #    which made the ADD branch append video + dub together like the open path always had. The second
    #    instance adds long_silent.mkv with dub.wav; with LoopMode=1 the entry follows stereo.mkv, and what
    #    sounds is the dub's 300 Hz over the video -- not silence (the video alone) and not a third capture
    #    (the dub as an entry of its own). The close covers stereo.mkv's end plus a few seconds of the dub.
    if (Test-CaseSelected 'dub-with-add-is-one-entry') {
        $c = Invoke-PlayerCase -Name 'dub-with-add-is-one-entry' -Clip 'stereo.mkv' -Switches '/play' -Settings @{ LoopMode = 1 } -CloseAtSec 9 `
            -SecondArgumentLine '"C:\mpc-test\media\long_silent.mkv" /dub "C:\mpc-test\media\dub.wav" /add'
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $c.Run.secondExited) { $problems += 'the /add instance did not exit within 10 s' }
        elseif ($c.Run.secondExitCode -ne 0) { $problems += "the /add instance exited with code $($c.Run.secondExitCode)" }
        if ($c.Wavs.Count -ne 2) { $problems += "$($c.Wavs.Count) audio stream(s) reached the endpoint, expected 2 (stereo.mkv, then the video with its dub)" }
        else { $problems += (Test-Audio $c.Wavs[1] $clips.clips.'dub.wav'.audio[0].tones 5 1.5) }
        Complete-Case 'dub-with-add-is-one-entry' $problems
    }

    # 21-23. The end of a file: what happens when playback runs out. These are the first cases that drive a
    #    running player, through the guest runner's PostCommands: a WM_COMMAND posted to the player's window at
    #    a given time after start, the same message a menu accelerator sends. MFC drops a posted command whose
    #    ON_UPDATE_COMMAND_UI reports it disabled, so the posts are timed at 2 s or later, once playback is
    #    underway; the runner records per post whether a window took it, and the cases assert the first one
    #    landed so that a pass cannot come from the commands never arriving.

    # 21. A counted playlist loop plays every entry on every pass, then stops: clsid2/mpc-hc@2df5c77369 made
    #    GraphEventComplete's skip-to-next a POSTED command, so the OnPlayStop during that skip's close zeroed
    #    m_nLoops after the count had been read, and a "repeat N times" playlist no longer stopped after N
    #    passes. folder\a.mkv (440/880) and folder\b.mkv (1200) on the command line are one two-entry playlist,
    #    LoopMode=1 and LoopNum=2 with Loop=0: the fLoopForever half of the setting would ignore the count
    #    (GraphEventComplete tests s.fLoopForever first). Four captures, a b a b, each the whole clip; then the
    #    player stops and the window is closed.
    if (Test-CaseSelected 'playlist-loops-twice') {
        $c = Invoke-PlayerCase -Name 'playlist-loops-twice' -Clip 'folder\a.mkv' -Switches '"C:\mpc-test\media\folder\b.mkv" /play' `
            -Settings @{ LoopMode = 1; LoopNum = 2 } -CloseAtSec 19.5
        $second = @($clips.clips.'twotracks.mkv'.audio | Where-Object default)[0]     # folder\b.mkv is a copy of twotracks.mkv
        $problems = @((Get-ProcessProblem $c.Run))
        if ($c.Wavs.Count -ne 4) { $problems += "$($c.Wavs.Count) audio stream(s) reached the endpoint, expected 4 (two passes of a two-entry playlist)" }
        else {
            for ($i = 0; $i -lt 4; $i++) {
                $want = if ($i % 2 -eq 0) { $stereo.audio[0].tones } else { $second.tones }
                $err = Test-Audio $c.Wavs[$i] $want $seconds 1.0
                if ($err) { $problems += "pass $($i + 1): $err" }
            }
        }
        Complete-Case 'playlist-loops-twice' $problems
    }

    # 22. An image whose source filter reports no duration must not advance to the next playlist entry on its
    #    own: clsid2/mpc-hc@fba51949c1. LAV's internal splitter claims only .gif and .webp among the image
    #    extensions (InsertLAVSplitterSource in FGManager.cpp), so a .png is rendered by DirectShow's Generate
    #    Still Video filter, which has no duration of its own; MPC-HC bounds it with a stop position
    #    StillVideoDuration seconds out (default 10, set to 3 here so the wait fits the case) and EC_COMPLETE
    #    fires when that is reached. The fix returns from GraphEventComplete for such an image instead of
    #    skipping; without it stereo.mkv would start at about 4 s and be heard before the close at 8.
    if (Test-CaseSelected 'image-waits-without-duration') {
        $c = Invoke-PlayerCase -Name 'image-waits-without-duration' -Clip 'still.png' -Switches '"C:\mpc-test\media\stereo.mkv" /play' `
            -Settings @{ LoopMode = 1; StillVideoDuration = 3 } -CloseAtSec 8
        Complete-Case 'image-waits-without-duration' @(
            (Get-ProcessProblem $c.Run),
            $(if ($c.Wavs.Count -ne 0) { "$($c.Wavs.Count) audio stream(s) reached the endpoint, expected none: the image must sit, not advance to stereo.mkv" })
        )
    }

    # 23. The playback rate survives the end of the stream: clsid2/mpc-hc@fb9f5dd489 (#3595, #3915) stopped
    #    OnPlayStop resetting m_dSpeedRate to 1 when the stop is the end of the file. One press of
    #    ID_PLAY_INCRATE doubles the rate (SpeedStep defaults to 0, the doubling branch of OnPlayChangeRate),
    #    so the 4 s clip ends in about half; the replay posted at 8 s must still run at 2x: about 2 s of
    #    audio. The rate change itself opens a new render stream, so there are three captures: before the
    #    change, the rest at 2x, and the replay. Only the replay is judged, by its duration: the renderer does
    #    pitch-shift at 2x (440/880 come out as 880/1760), which is not what this case is about. Measured: the
    #    replay lasts 2.1 s on develop and 4.1 s, at 440 Hz, on 2.5.4.
    if (Test-CaseSelected 'speed-kept-after-end') {
        $c = Invoke-PlayerCase -Name 'speed-kept-after-end' -Clip 'stereo.mkv' -Switches '/play' `
            -Settings @{ AfterPlayback = 0 } -PostCommands '2:895,8:887' -CloseAtSec 14
        $posts = @($c.Run.posts)
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $posts -or -not $posts[0] -or -not $posts[0].delivered) { $problems += 'the posted rate increase did not reach a window' }
        if ($c.Wavs.Count -lt 2) { $problems += "$($c.Wavs.Count) audio stream(s) reached the endpoint, expected the play and then the replay" }
        else { $problems += (Test-Audio $c.Wavs[-1] @() 2 0.7) }
        Complete-Case 'speed-kept-after-end' $problems
    }

    # 24. The default flag outranks the forced flag: clsid2/mpc-hc@9b4408c5c8 swapped the weights in
    #    SetupAudioStreams, so [default] adds 4 and [forced] 2 (#3935). forced.mkv's track 1 is forced and
    #    track 2 is default; neither has a language, so no language preference can decide it instead. Like
    #    default-audio-track, what sounds must be the default track's tones.
    if (Test-CaseSelected 'forced-does-not-outrank-default') {
        $c = Invoke-PlayerCase -Name 'forced-does-not-outrank-default' -Clip 'forced.mkv'
        $default = @($clips.clips.'forced.mkv'.audio | Where-Object default)[0]
        Complete-Case 'forced-does-not-outrank-default' @(
            (Get-ProcessProblem $c.Run),
            (Test-Audio $c.Wav $default.tones $seconds)
        )
    }

    # 25-27. The playlist's list state, read from outside the player: the guest runner probes the playlist's
    #    list control at given times (item count, selection, scroll position, scrollbars) and the cases assert
    #    on what the list shows, not on what the player says. Where a case needs the playlist shown at start it
    #    sets [ToolBars\Playlist] Visible=1, the key CPlayerPlaylistBar::SaveState writes when the bar was
    #    visible at exit.

    # 25. Next/previous must move the playlist's selection with the playing item: clsid2/mpc-hc@b1741976ea
    #    (#3840, #3996). SetNext/SetPrev sync the list's selection to the new position only when the selection
    #    was on the item that was playing, so the case needs a known selection first. A multi-file command line
    #    is opened one file at a time (Open, then an Append per further file), and Append selects the first
    #    item it adds when the list was not empty, so three files leave the selection on the LAST entry while
    #    the first one plays. The skips at 3 s and 5 s walk the playing item onto that selection (probes at 4
    #    and 6 s: still 2, left behind, the pre-fix shape -- the sync condition is not met until playing and
    #    selection coincide); from 7 s on, selection and playing item must move together: back to 1, forward
    #    to 2, back to 1. On an unfixed player the selection never leaves 2.
    if (Test-CaseSelected 'playlist-selection-follows-skip') {
        $c = Invoke-PlayerCase -Name 'playlist-selection-follows-skip' -Clip 'list30\01.mkv' `
            -Switches '"C:\mpc-test\media\list30\02.mkv" "C:\mpc-test\media\list30\03.mkv" /play' `
            -Settings @{ LoopMode = 1 } -IniSections @{ 'ToolBars\Playlist' = @{ Visible = 1 } } `
            -PostCommands '3:922,5:922,7:921,9:922,11:921' -ProbeAt '4,6,8,10,12' -CloseAtSec 13
        $posts = @($c.Run.posts)
        $probes = @($c.Run.probes)
        $expected = @(2, 2, 1, 2, 1)
        $problems = @((Get-ProcessProblem $c.Run))
        if (@($posts | Where-Object delivered).Count -ne 5) { $problems += 'not every posted skip reached a window' }
        if ($probes.Count -ne 5 -or @($probes | Where-Object found).Count -ne 5) {
            $problems += 'the playlist list control was not found at every probe'
        } else {
            foreach ($pr in $probes) {
                if ($pr.count -ne 3) { $problems += "probe at $($pr.at)s: $($pr.count) playlist entries, expected 3" }
                if (-not $pr.visible) { $problems += "probe at $($pr.at)s: the playlist was not shown at start" }
            }
            for ($i = 0; $i -lt $expected.Count; $i++) {
                if ($probes[$i].selected -ne $expected[$i]) {
                    $problems += "probe at $($probes[$i].at)s: the selection is on entry $($probes[$i].selected), expected $($expected[$i]) (the playing item)"
                }
            }
        }
        Complete-Case 'playlist-selection-follows-skip' $problems
    }

    # 26. Showing a hidden playlist must scroll the playing entry fully into view: clsid2/mpc-hc@66d467b094
    #    (#4108, of #4094 and #3889). The hidden bar's list has zero height, and LVM_ENSUREVISIBLE
    #    bottom-aligned the current row into that zero height, leaving the scroll one row past it; the fix
    #    defers the scroll until the bar is shown. To start at the 20th of 30 entries without twenty posted
    #    skips (a skip lands only while the player reports LOADED, so they would have to sit seconds apart),
    #    the case opens list30.mpcpl with a saved playlist position: [PlaylistHistory\<hash>] Position=19,
    #    where the hash is the first 12 base64 characters of the SHA-1 of the lowercased UTF-16 path
    #    (getRFEHash in AppSettings.cpp). Append() then puts the playlist position on the saved entry, and
    #    MainFrm skips its usual SetFirst for a playlist file ("playlists already set first pos (or saved
    #    pos)"). LoopMode=0 (file) with AfterPlayback=0 keeps the player on entry 20 once the 4 s clip
    #    ends, so the probe at 5 s cannot race the advance to entry 21: at the default LoopMode=1
    #    (playlist) the end-of-stream code posts ID_NAVIGATE_SKIPFORWARDFILE before AfterPlayback is ever
    #    consulted. The playlist is shown at 4 s by
    #    posting ID_VIEW_PLAYLIST and probed 1 s later. The playing entry (index 19) must lie fully in view
    #    (perPage counts only fully visible rows), and the list must not be scrolled further than that needs:
    #    top no greater than max(0, 19 - perPage + 1). Being in view alone does not catch the bug when the
    #    whole list nearly fits -- 2.8.0 opened at top 2 with 28 rows showing, the "playlist appears from
    #    number 2" of #4094, where develop opens at top 0.
    if (Test-CaseSelected 'playlist-shows-current-after-hidden') {
        $plPath = 'C:\mpc-test\media\list30.mpcpl'
        $plHash = [Convert]::ToBase64String([Security.Cryptography.SHA1]::Create().ComputeHash([Text.Encoding]::Unicode.GetBytes($plPath.ToLower()))).Substring(0, 12)
        $c = Invoke-PlayerCase -Name 'playlist-shows-current-after-hidden' -Clip 'list30.mpcpl' -Switches '/play' `
            -Settings @{ KeepHistory = 1; AfterPlayback = 0; LoopMode = 0 } -IniSections @{ "PlaylistHistory\$plHash" = @{ Position = 19 } } `
            -PostCommands '4:824' -ProbeAt '5' -CloseAtSec 7
        $posts = @($c.Run.posts)
        $listState = @($c.Run.probes)[0]
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $posts -or -not $posts[0] -or -not $posts[0].delivered) { $problems += 'the posted show-playlist command did not reach a window' }
        if (-not $listState -or -not $listState.found) {
            $problems += 'the playlist list control was not found'
        } else {
            if ($listState.count -ne 30) { $problems += "$($listState.count) playlist entries, expected 30" }
            if (-not $listState.visible) { $problems += 'the playlist was not shown by ID_VIEW_PLAYLIST' }
            $last = $listState.top + $listState.perPage - 1
            if (19 -lt $listState.top -or 19 -gt $last) { $problems += "the playing entry (index 19) is not fully in view: top $($listState.top), fully visible through $last" }
            $maxTop = [math]::Max(0, 19 - $listState.perPage + 1)
            if ($listState.top -gt $maxTop) { $problems += "the list is scrolled to top $($listState.top), further than the playing entry needs (at most $maxTop with $($listState.perPage) rows showing)" }
        }
        Complete-Case 'playlist-shows-current-after-hidden' $problems
    }

    # 27. A playlist restored at startup must not grow a horizontal scrollbar: clsid2/mpc-hc@fbcb10020f
    #    (#3988, of #3972). LoadPlaylist adds the restored entries with the list's redraw off, and a list view
    #    does not lay out its scrollbars while redraw is off, so when ResizeListColumn sized the name column
    #    the client rect still reported the full width and the column ended a vertical scrollbar too wide. The
    #    repro needs the restore path itself -- a command-line open would replace the restored list -- so the
    #    player is launched with no file on the command line and default.mpcpl sits next to the exe (in ini
    #    mode the playlist save path is the exe's folder) with RememberPlaylistItems at its default on. The
    #    mpcpl is removed again after the case so no later launch restores it.
    if (Test-CaseSelected 'playlist-no-horizontal-scrollbar') {
        Invoke-Command -Session $session { Copy-Item 'C:\mpc-test\media\list30.mpcpl' 'C:\mpc-test\player\default.mpcpl' -Force }
        try {
            $c = Invoke-PlayerCase -Name 'playlist-no-horizontal-scrollbar' -Clip '' -Switches '' `
                -IniSections @{ 'ToolBars\Playlist' = @{ Visible = 1 } } -ProbeAt '3' -CloseAtSec 5
            $listState = @($c.Run.probes)[0]
            $problems = @((Get-ProcessProblem $c.Run))
            if (-not $c.Run.closeSent) { $problems += 'the close request did not reach a window' }
            if (-not $listState -or -not $listState.found) {
                $problems += 'the playlist list control was not found'
            } else {
                if ($listState.count -ne 30) { $problems += "$($listState.count) playlist entries restored, expected 30" }
                if (-not $listState.visible) { $problems += 'the playlist was not shown at start' }
                if (-not $listState.vscroll) { $problems += 'no vertical scrollbar on a 30-entry restored playlist' }
                if ($listState.hscroll) { $problems += 'a horizontal scrollbar appeared on the restored playlist' }
            }
            Complete-Case 'playlist-no-horizontal-scrollbar' $problems
        } finally {
            Invoke-Command -Session $session { Remove-Item 'C:\mpc-test\player\default.mpcpl' -Force -ErrorAction SilentlyContinue }
        }
    }

    # 27b. Adding a folder skips files already in the playlist (AddItemNoDuplicate), and that includes the
    #    audio files autoload attached to an entry added earlier in the same pass. Perf backlog R6 replaced the
    #    walk of the whole list per file with a set of lower-cased names; the set has to take in what
    #    AutoLoadFiles added, or b.wav, which sorts after b.mkv, becomes an entry of its own. The folder is
    #    given twice, the second time in upper case, which must add nothing. What is asserted is the
    #    default.mpcpl the player saves right after the add (RememberPlaylistItems at its default on): two
    #    entries, a.mkv with a.srt autoloaded and b.mkv with b.wav. Every build so far passes; this guards the
    #    behaviour, not the speed.
    if (Test-CaseSelected 'folder-add-skips-duplicates') {
        Invoke-Command -Session $session { Remove-Item 'C:\mpc-test\player\default.mpcpl' -Force -ErrorAction SilentlyContinue }
        try {
            $c = Invoke-PlayerCase -Name 'folder-add-skips-duplicates' -Clip 'dupadd' -Switches '"C:\MPC-TEST\MEDIA\DUPADD" /play' `
                -IniSections @{ 'ToolBars\Playlist' = @{ Visible = 1 } } -ProbeAt '3' -CloseAtSec 5
            $listState = @($c.Run.probes)[0]
            $problems = @((Get-ProcessProblem $c.Run))
            if (-not $c.Run.closeSent) { $problems += 'the close request did not reach a window' }
            if (-not $listState -or -not $listState.found) {
                $problems += 'the playlist list control was not found'
            } elseif ($listState.count -ne 2) {
                $problems += "$($listState.count) playlist entries, expected 2 (a.mkv, b.mkv with b.wav)"
            }
            $saved = Invoke-Command -Session $session {
                $p = 'C:\mpc-test\player\default.mpcpl'
                if (Test-Path $p) { @(Get-Content $p -Encoding UTF8) } else { $null }
            }
            if (-not $saved) {
                $problems += 'no default.mpcpl was saved'
            } else {
                # Compare without the folder's spelling: the first add gives it in lower case.
                $lines = @($saved | Where-Object { $_ -match '^\d+,(filename|subtitle),' } | ForEach-Object { ($_ -replace '^(\d+,\w+,).*\\', '$1').ToLowerInvariant() })
                $expected = @('1,filename,a.mkv', '1,subtitle,a.srt', '2,filename,b.mkv', '2,filename,b.wav')
                if (($lines -join '|') -ne ($expected -join '|')) {
                    $problems += "default.mpcpl lists '$($lines -join ' | ')', expected '$($expected -join ' | ')'"
                }
            }
            Complete-Case 'folder-add-skips-duplicates' $problems
        } finally {
            Invoke-Command -Session $session { Remove-Item 'C:\mpc-test\player\default.mpcpl' -Force -ErrorAction SilentlyContinue }
        }
    }

    # 28-30. The persisted toolbar layout, read back off the toolbar itself: every probe also records
    #    toolbarIds, the idCommand of each of the main toolbar's buttons in order (TB_BUTTONCOUNT and
    #    TB_GETBUTTON into a buffer in the player's address space). The layout a case seeds lives in
    #    [Toolbars\PlayerToolBar] (IDS_R_PLAYERTOOLBAR in SettingsDefines.h): ButtonSequence and
    #    ButtonSequenceSize from Get-ButtonSequenceIni, and ButtonLayoutRevision for revisions past 0.
    #    The command ids are the resource.h ones CPlayerToolBar's supportedSvgButtons lists:
    #    ID_LEFTSEPARATOR 957, ID_PLAY_PLAY 887, ID_PLAY_PAUSE 888, ID_PLAY_STOP 890,
    #    ID_NAVIGATE_SKIPBACK 921, ID_NAVIGATE_SKIPFORWARD 922, ID_PLAY_FRAMESTEP 891,
    #    ID_PLAY_DECRATE 894, ID_PLAY_INCRATE 895, ID_DUMMYSEPARATOR 945, ID_VOLUME_MUTE 909. The clip
    #    only keeps the player alive while the probe runs; what is asserted is the toolbar.

    # 28. A saved layout with a duplicated button must be discarded, not loaded as is:
    #    clsid2/mpc-hc@a0968dc305 (#3839, of #3829 -- a layout that named Stop twice put two Stop
    #    buttons on the toolbar). The seeded revision-1 sequence is valid but for the second Stop;
    #    IsValidButtonLayout's duplicate check rejects it and PlaceButtons takes its else branch, the
    #    defaults: play, pause, stop, skipback, decrate, incrate, skipforward, framestep between the
    #    separators and the volume button. On an unfixed player the layout loads as it stands and the
    #    probe sees Stop twice.
    if (Test-CaseSelected 'toolbar-layout-with-duplicates-is-discarded') {
        $layout = Get-ButtonSequenceIni @(957, 887, 888, 890, 890, 945, 909)
        $layout.ButtonLayoutRevision = 1
        $c = Invoke-PlayerCase -Name 'toolbar-layout-with-duplicates-is-discarded' -Clip 'stereo.mkv' `
            -IniSections @{ 'Toolbars\PlayerToolBar' = $layout } -ProbeAt '2'
        $tbProbe = @($c.Run.probes)[0]
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $tbProbe -or $null -eq $tbProbe.toolbarIds) {
            $problems += 'the player toolbar was not found'
        } else {
            $ids = @($tbProbe.toolbarIds)
            $nonSeparator = @($ids | Where-Object { $_ -ne 957 -and $_ -ne 945 })   # separators repeat legitimately
            $duplicates = @($nonSeparator | Group-Object | Where-Object { $_.Count -gt 1 })
            if ($duplicates) { $problems += "duplicate button(s) on the toolbar: $(($duplicates | ForEach-Object Name) -join ', ') ($($ids -join ','))" }
            foreach ($want in @(887, 888, 890, 921, 894, 895, 922, 891)) {
                if ($ids -notcontains $want) { $problems += "default button $want is missing from the toolbar ($($ids -join ','))" }
            }
        }
        Complete-Case 'toolbar-layout-with-duplicates-is-discarded' $problems
    }

    # 29. A revision-1 layout the user removed every movable button from must be honoured, not reset:
    #    clsid2/mpc-hc@90d2b12d68 (#4220 -- the saved sequence of such a layout is only leftsep,
    #    dummysep, volume, which failed IsValidButtonLayout's old minimum of six entries and was
    #    thrown away for the defaults). The minimum is now three entries with the movable part empty,
    #    so the toolbar must come up as exactly the two separators and the volume button: no play,
    #    pause or stop anywhere in it.
    if (Test-CaseSelected 'toolbar-layout-without-movable-buttons-is-kept') {
        $layout = Get-ButtonSequenceIni @(957, 945, 909)
        $layout.ButtonLayoutRevision = 1
        $c = Invoke-PlayerCase -Name 'toolbar-layout-without-movable-buttons-is-kept' -Clip 'stereo.mkv' `
            -IniSections @{ 'Toolbars\PlayerToolBar' = $layout } -ProbeAt '2'
        $tbProbe = @($c.Run.probes)[0]
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $tbProbe -or $null -eq $tbProbe.toolbarIds) {
            $problems += 'the player toolbar was not found'
        } else {
            $ids = @($tbProbe.toolbarIds)
            foreach ($removed in @(887, 888, 890)) {
                if ($ids -contains $removed) { $problems += "button $removed is on the toolbar; the user's empty layout was not honoured ($($ids -join ','))" }
            }
        }
        Complete-Case 'toolbar-layout-without-movable-buttons-is-kept' $problems
    }

    # 30. A layout saved before ButtonLayoutRevision existed must not show a button twice, and must keep
    #    its order: #3829, two Stop buttons. The sequence is byte for byte what 2.5.5 itself saves for this
    #    order (measured: it reads the seed and writes it back unchanged): leftsep, play, pause, stop,
    #    skipforward, framestep, skipback, dummysep, volume, with no revision key. Revision 0 saved
    #    play/pause/stop after the left separator, so the movable part starts at index 4, but
    #    IsValidButtonLayout and PlaceButtons started at 3: 2.6.1 and 2.6.4 show Stop twice from it, and
    #    after #3839 (a0968dc305) the saved Stop counts as a duplicate, the layout is discarded and the
    #    defaults load instead (skipback, decrate, incrate, skipforward, framestep). Fixed by e650c468a6 (#4296).
    if (Test-CaseSelected 'toolbar-old-layout-has-no-duplicates') {
        $layout = Get-ButtonSequenceIni @(957, 887, 888, 890, 922, 891, 921, 945, 909)
        $c = Invoke-PlayerCase -Name 'toolbar-old-layout-has-no-duplicates' -Clip 'stereo.mkv' `
            -IniSections @{ 'Toolbars\PlayerToolBar' = $layout } -ProbeAt '2'
        $tbProbe = @($c.Run.probes)[0]
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $tbProbe -or $null -eq $tbProbe.toolbarIds) {
            $problems += 'the player toolbar was not found'
        } else {
            $ids = @($tbProbe.toolbarIds)
            foreach ($id in @(887, 888, 890)) {
                $n = @($ids | Where-Object { $_ -eq $id }).Count
                if ($n -ne 1) { $problems += "button $id is on the toolbar $n times, expected once ($($ids -join ','))" }
            }
            $buttonsInOrder = @($ids | Where-Object { $_ -ne 957 -and $_ -ne 945 }) -join ','
            $saved = '887,888,890,922,891,921,909'
            if ($buttonsInOrder -ne $saved) { $problems += "the saved layout was not kept: buttons $buttonsInOrder, saved $saved ($($ids -join ','))" }
        }
        Complete-Case 'toolbar-old-layout-has-no-duplicates' $problems
    }

    # 31-35. The web interface: the profile turns it on (EnableWebServer, WebServerPort,
    #    WebServerLocalhostOnly -- checked against SettingsDefines.h) and the guest talks to it
    #    over plain HTTP on 127.0.0.1 (the server binds IPv4 only, so never "localhost"). The
    #    requests ride in the same time-ordered sequence as posted commands; answers land in the
    #    run's http array with their bodies copied back as <case>.http-<n>.bin.
    $web = @{ EnableWebServer = 1; WebServerPort = 13579; WebServerLocalhostOnly = 1 }

    # 31. A web command that opens a modal dialog must not freeze the web server:
    #    clsid2/mpc-hc@a77c59b537 (#4053) -- OnCommand dispatched with a synchronous SendMessage,
    #    and wm_command=815 (ID_VIEW_OPTIONS) opens the modal Options dialog, so the web thread
    #    stayed stuck behind it until someone dismissed the dialog at the player; the fix
    #    dispatches with SendMessageTimeout (5000 ms) instead, so a request holds the web thread
    #    for at most 5 s. The guest makes its requests one after another, so the POST at 3 s
    #    that opens Options holds it for about 5 s (its own 5 s timeout and the server's 5 s
    #    bound race, and the POST's status is not asserted) and the GET scheduled at 4 s is
    #    really sent at about 8 s, with Options still open. Fixed, the web thread is free by
    #    then and the GET answers 200 well within 3000 ms; unfixed it is still stuck behind the
    #    modal, and the GET times out with status 0. The dialog close at 6 s (a modal left open
    #    can leave the player's own WM_CLOSE unanswered) and the player close at 8 s are overdue
    #    by then and happen right after the GET.
    if (Test-CaseSelected 'web-modal-command-does-not-freeze') {
        $c = Invoke-PlayerCase -Name 'web-modal-command-does-not-freeze' -Clip 'long.mkv' -Switches '/play' `
            -Settings $web -CloseAtSec 8 `
            -HttpAt '3|POST|/command.html|wm_command=815', '4|GET|/variables.html|' `
            -CloseDialogAt '6:Options'
        $answers = @($c.Run.http)
        $closes = @($c.Run.dialogCloses)
        $behind = if ($answers.Count -ge 2) { $answers[1] } else { $null }
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $c.Run.closeSent) { $problems += 'the close request did not reach a window' }
        if (-not $closes -or -not $closes[0].delivered) { $problems += 'the Options dialog was not found to close (did the command open it?)' }
        if (-not $behind) {
            $problems += 'the request behind the modal command was never made'
        } else {
            if ($behind.status -ne 200) { $problems += "the request behind the modal command got status $($behind.status), expected 200" }
            if ($behind.ms -gt 3000) { $problems += "the request behind the modal command took $($behind.ms) ms, expected at most 3000" }
        }
        Complete-Case 'web-modal-command-does-not-freeze' $problems
    }

    # 32. A playlist click in the web remote must open the playlist entry, not a chapter:
    #    clsid2/mpc-hc@4802b44e4b (#4093, of #4078) -- the remote sent the entry's
    #    ID_NAVIGATE_JUMPTO_SUBITEM_START + index id as a plain wm_command, which on chaptered
    #    media the player reads as a chapter jump. The fixed remote.html sends
    #    wm_command=-3&index=<n> (CMD_SETPLAYLISTINDEX), which SetSelIdx + posted
    #    WM_MPC_OPENCURPLAYLIST turn into an open of that entry. chapters.mkv (three chapters)
    #    and twotracks.mkv on the command line are a two-entry playlist; the click on entry 2
    #    (index 1) at 6 s must open twotracks.mkv: the last capture sounds its default track's
    #    1200 Hz. On the unfixed player nothing opens (the id means nothing without the fix), so
    #    the last capture is chapters.mkv (440/880). LoopMode=0 keeps the player from advancing by
    #    itself once twotracks.mkv ends; the window is closed at 12 s.
    #    What is asserted is the clicked entry being heard, not chapters.mkv being heard first: on a
    #    slow first launch (a Windows 11 guest just restored from its checkpoint) the player had not
    #    started chapters.mkv's audio by the click, so the only capture was twotracks.mkv's.
    if (Test-CaseSelected 'web-playlist-click-with-chapters') {
        $c = Invoke-PlayerCase -Name 'web-playlist-click-with-chapters' `
            -Clip 'chapters.mkv' -Switches '"C:\mpc-test\media\twotracks.mkv" /play' `
            -Settings ($web + @{ LoopMode = 0 }) -CloseAtSec 12 `
            -HttpAt '6|POST|/command.html|wm_command=-3&index=1'
        $second = @($clips.clips.'twotracks.mkv'.audio | Where-Object default)[0]
        $answers = @($c.Run.http)
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $c.Run.closeSent) { $problems += 'the close request did not reach a window' }
        if (-not $answers -or $answers[0].status -ne 200) { $problems += "the playlist-click command got status $(if ($answers) { $answers[0].status } else { 'none' }), expected 200" }
        if ($c.Wavs.Count -eq 0) { $problems += 'no audio reached the endpoint' }
        else {
            $clicked = Test-Audio $c.Wavs[-1] $second.tones $seconds 1.0
            if ($clicked) { $problems += "the last of $($c.Wavs.Count) capture(s) is not the clicked entry (twotracks.mkv, $($second.tones -join '/') Hz): $clicked" }
        }
        Complete-Case 'web-playlist-click-with-chapters' $problems
    }

    # 33. The JSON endpoints must escape what they quote: clsid2/mpc-hc@a77c59b537 (#4053) added
    #    /status.json with JSONString/JSONEscape doing the quoting. The clip is a copy of
    #    stereo.mkv in a folder "json test" whose name holds an apostrophe, a U+00FC, a U+00EF
    #    and an ampersand (built from char codes so this file stays ASCII), and the path back
    #    through the guest is all base64. The "path" field (m_wndPlaylistBar.GetCurFileName())
    #    must parse and equal the real path exactly.
    if (Test-CaseSelected 'web-status-json-escapes-paths') {
        $jsonClip = "json test\it's " + [char]0x00FC + "n" + [char]0x00EF + "code & co.mkv"
        $c = Invoke-PlayerCase -Name 'web-status-json-escapes-paths' -Clip $jsonClip -Settings $web -HttpAt '2.5|GET|/status.json|'
        $answers = @($c.Run.http)
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $answers -or $answers[0].status -ne 200) {
            $problems += "the status request got status $(if ($answers) { $answers[0].status } else { 'none' }), expected 200"
        } else {
            $status = $null
            try { $status = $answers[0].bodyText | ConvertFrom-Json } catch { }
            if (-not $status) {
                $problems += 'the /status.json body did not parse as JSON'
            } else {
                $want = 'C:\mpc-test\media\' + $jsonClip
                if ($status.path -cne $want) { $problems += "the path field is '$($status.path)', expected exactly '$want'" }
            }
        }
        Complete-Case 'web-status-json-escapes-paths' $problems
    }

    # 34. A filter that keeps matching files out of the history: clsid2/mpc-hc@f310dc2461
    #    (#3987, of #3985, #3920 and #4196). HistoryExcludeFilter is semicolon-separated
    #    substrings, matched case-insensitively against the file's full path
    #    (MatchesHistoryExcludeFilter in AppSettings.cpp); a match is kept out of the recent
    #    files list, the resume positions and the Windows recent documents. SECRET-clip.mkv is
    #    a stereo.mkv copy made on the guest at deploy time, so its path contains "secret".
    #    Two runs on one profile: the matching clip must leave no entry in the history, and
    #    stereo.mkv under the same filter must be recorded, so the case cannot pass on a player
    #    that records nothing. The history is mpc-hc64.history.ini since #3979 (2.8.0) and the
    #    main ini before it, so both are read.
    if (Test-CaseSelected 'history-exclude-filter') {
        $historySettings = @{ KeepHistory = 1; RememberFilePos = 1; RememberPosForLongerThan = 0; HistoryExcludeFilter = 'secret' }
        $a = Invoke-PlayerCase -Name 'history-exclude-filter' -Clip 'SECRET-clip.mkv' -Settings $historySettings
        $b = Invoke-PlayerCase -Name 'history-exclude-filter-control' -Clip 'stereo.mkv' -Settings $historySettings -KeepProfile
        $problems = @((Get-ProcessProblem $a.Run), (Get-ProcessProblem $b.Run))
        $historyA = "$($a.History)`r`n$($a.Ini)"
        $historyB = "$($b.History)`r`n$($b.Ini)"
        if ($historyA -match 'SECRET-clip\.mkv') { $problems += 'the filtered clip is in the history after its own run' }
        if ($historyB -match 'SECRET-clip\.mkv') { $problems += 'the history names SECRET-clip.mkv although HistoryExcludeFilter=secret matches its path' }
        if ($historyB -notmatch 'stereo\.mkv') { $problems += 'stereo.mkv is not in the history although the filter does not match it' }
        Complete-Case 'history-exclude-filter' $problems
    }

    # 34a. A line break in a container title does not split the history ini: ledger 81 (patch881). The ini
    #    writer puts values on one line unescaped and the reader starts a new section at any line beginning
    #    with '[', so linebreak.mkv's title ("First line", LF, "[Injected]", CR LF, "third=x") used to end
    #    the Title value at "First line" and leave an [Injected] section with a third=x key, which swallows
    #    whatever keys follow. The writer now turns CR and LF into spaces. The title is stored only when
    #    the title bar shows the container title (TitleBarTextTitle=1). The positive check, that the Title
    #    holds the whole text on one line, keeps the case from passing on a player that stores no title.
    if (Test-CaseSelected 'history-title-with-line-break') {
        $c = Invoke-PlayerCase -Name 'history-title-with-line-break' -Clip 'linebreak.mkv' `
            -Settings @{ KeepHistory = 1; TitleBarTextTitle = 1 }
        $problems = @(Get-ProcessProblem $c.Run)
        $history = "$($c.History)`r`n$($c.Ini)"
        if ($history -notmatch 'linebreak\.mkv') { $problems += 'linebreak.mkv is not in the history' }
        if ($history -match '(?m)^\[Injected\]') { $problems += 'the history has an [Injected] section, so the title was split across lines' }
        if ($history -match '(?m)^third=') { $problems += 'the history has a third= key, so the title was split across lines' }
        if ($history -notmatch '(?m)^Title=First line \[Injected\]\s+third=x\s*$') { $problems += 'no Title=First line [Injected] third=x line, the title on one line' }
        Complete-Case 'history-title-with-line-break' $problems
    }

    # 35. Closing the player while the first-run "check for updates?" prompt is up must not crash on
    #    exit: clsid2/mpc-hc@92583276c5 (#3989). UpdateChecker::IsAutoUpdateEnabled raises the prompt
    #    -- a modal AfxMessageBox, MB_YESNO, titled with the app name (mpc-hc64, there being no
    #    AFX_IDS_APP_TITLE resource) -- from InitInstance, after the main frame is created and shown,
    #    and only when the profile has no UpdaterAutoCheck, hence -NoUpdaterSetting. Because the box is
    #    modal it pumps messages, so the WM_CLOSE posted to the frame at 3 s is dispatched while
    #    InitInstance is still inside the box: the frame is destroyed and MFC clears m_pMainWnd.
    #    The close goes as a raw message through -PostCommands because the runner's own -CloseAtSec
    #    close runs only after the whole timed-event block, i.e. after the prompt was already
    #    dismissed: a normal close that passes on the unfixed player too. Dismissing the prompt at
    #    6 s (its modal loop ends on its own when the destroyed main window posts quit, so the close
    #    is a backstop that may find no window, and nothing is asserted on it) hands control back to
    #    InitInstance, which before the fix went straight to SendCommandLine(m_pMainWnd->m_hWnd) and
    #    dereferenced the null m_pMainWnd -- 0xC0000005 on exit. Fixed, it returns FALSE, and
    #    ExitInstance still saves the settings, so the prompt's answer (cancel, AUTOUPDATE_DISABLE) is
    #    written. The ini check is what ties the pass to the prompt: a run in which the prompt never
    #    appeared exits 0 too, but writes -1 (AUTOUPDATE_UNKNOWN).
    if (Test-CaseSelected 'close-during-first-run-prompt') {
        $c = Invoke-PlayerCase -Name 'close-during-first-run-prompt' -Clip '' -Switches '' `
            -NoUpdaterSetting -PostCommands '3:msg:16:0' -CloseDialogAt '6:mpc-hc64'
        $updater = Get-IniValue $c.Ini 'Settings' 'UpdaterAutoCheck'
        Complete-Case 'close-during-first-run-prompt' @(
            (Get-ProcessProblem $c.Run),
            $(if (-not $c.Run.posts[0].delivered) { 'the WM_CLOSE posted at 3 s did not reach the player window' }),
            $(if ($updater -ne '0') { "UpdaterAutoCheck came back as $updater, expected 0: the first-run prompt did not appear, or was never answered" })
        )
    }

    # 36. A headless /thumbnails run must report its failures to the caller, not to a message box:
    #    clsid2/mpc-hc@40de2ddea8 (#4234, of issue #4228 -- /thumbnails on a missing source or an
    #    unwritable output raised a modal and hung forever, there being nobody to dismiss it). The
    #    commit latches CLSW_THUMBNAILS as headless (DoMessageBox answers as if cancelled and reports
    #    the text on stderr), and the failure paths -- the open-failed one (OnOpenMediaFailed) and the
    #    empty-playlist one (OpenCurPlaylistItem) -- report the reason, post WM_CLOSE and exit with
    #    m_nExitCode 1. The first run's source does not exist, so it must exit by itself with 1. The
    #    second is the control: stereo.mkv's sheet is written beside the clip as stereo.mkv_thumbs.jpg
    #    (MakeSnapshotFileName; bSnapShotKeepVideoExtension defaults on) and the run exits 0, so the
    #    case cannot pass on a player that fails everything. Get-ProcessProblem would call the 1 a
    #    failure, so the exit codes are asserted directly. The runner kills the process on a timeout,
    #    so even an unfixed player leaves no modal behind.
    if (Test-CaseSelected 'thumbnails-errors-exit-nonzero') {
        $a = Invoke-PlayerCase -Name 'thumbnails-missing-source' -Clip 'does-not-exist.mkv' -Switches '/thumbnails /minimized'
        $b = Invoke-PlayerCase -Name 'thumbnails-control' -Clip 'stereo.mkv' -Switches '/thumbnails /minimized'
        $thumbsWritten = Invoke-Command -Session $session {
            $f = 'C:\mpc-test\media\stereo.mkv_thumbs.jpg'
            $written = (Test-Path $f) -and ((Get-Item $f).Length -gt 0)
            Remove-Item $f -Force -ErrorAction SilentlyContinue
            $written
        }
        $problems = @()
        if ($a.Run.timedOut) { $problems += 'the missing-source run did not exit by itself (the pre-fix hang: a message box nobody can dismiss)' }
        elseif ($a.Run.exitCode -ne 1) { $problems += "the missing-source run exited with code $($a.Run.exitCode), expected 1" }
        if ($b.Run.timedOut) { $problems += 'the control run did not exit by itself' }
        elseif ($b.Run.exitCode -ne 0) { $problems += "the control run exited with code $($b.Run.exitCode), expected 0" }
        if (-not $thumbsWritten) { $problems += 'the control run left no stereo.mkv_thumbs.jpg beside the clip' }
        Complete-Case 'thumbnails-errors-exit-nonzero' $problems
    }

    # A favorite with an A-B range, opened while another file is playing, must loop its range.
    # Closing the playing file cleared the range before the favorite opened, and the call that
    # should have carried it passed it as the bool reopen argument. The favorite still started at
    # mark A, but played on from there to the end. Opened with no file loaded it always worked,
    # which is why stereo.mkv plays first.
    # steps.mkv's segment 5 (10-12 s) is 800 Hz. Looped, the favorite plays 800 Hz more than once
    # through (8 windows) and never reaches 1000 Hz. 900 Hz is allowed: a busy guest can run up to
    # a second past B before the loop seeks back. Unfixed, it is 800 Hz once, then 900-1200 Hz.
    if (Test-CaseSelected 'favorite-restores-its-own-ab-range') {
        $steps = 'C:\mpc-test\media\steps.mkv'
        $favs = [ordered]@{
            Name0 = "Steps two to four;0:20000000:40000000;0;$steps"
            Name1 = "Steps ten to twelve;0:100000000:120000000;0;$steps"
        }
        $c = Invoke-PlayerCase -Name 'favorite-restores-its-own-ab-range' -Clip 'stereo.mkv' -Switches '/play' `
            -IniSections @{ 'Favorites' = @{ RememberABMarks = 1 }; 'Favorites\Files' = $favs } `
            -PostCommands '3:2801' -CloseAtSec 13
        $posts = @($c.Run.posts)
        $problems = @((Get-ProcessProblem $c.Run))
        # The favorite's capture is the largest, about 10 s against stereo.mkv's 3 s. Not the last: the
        # split varies, stereo.mkv sometimes has no capture of its own and the close can leave a tiny
        # one after the favorite's. Read against steps.mkv's tones, stereo.mkv's 440/880 Hz come out
        # as 300-600 Hz, which looks like steps.mkv from its start.
        if (-not $posts -or -not $posts[0] -or -not $posts[0].delivered) { $problems += 'the posted favorite command did not reach a window' }
        elseif (-not $c.Wav) { $problems += 'no audio reached the endpoint for the favorite' }
        else {
            $heard = @(& (Join-Path $PSScriptRoot 'Get-ToneTimeline.ps1') -Wav $c.Wav | Where-Object { $_.hz -gt 0 })
            $byHz = ($heard | Group-Object hz | ForEach-Object { "$($_.Name) Hz x$($_.Count)" }) -join ', '
            $inRange = @($heard | Where-Object { $_.hz -eq 800 }).Count
            $past = @($heard | Where-Object { $_.hz -ge 1000 }).Count
            $before = @($heard | Where-Object { $_.hz -lt 800 }).Count
            if ($heard.Count -eq 0) { $problems += 'the favorite played nothing' }
            elseif ($before) { $problems += "the favorite played before mark A ($byHz)" }
            elseif ($past) { $problems += "the favorite played on past mark B instead of looping ($byHz)" }
            elseif ($inRange -le 8) { $problems += "the favorite's 10-12 s range did not repeat ($byHz)" }
        }
        Complete-Case 'favorite-restores-its-own-ab-range' $problems
    }

    # 36. The same as 30 for a layout saved before the left separator existed (2.5.2 to 2.5.4, before 750b3d2bfc):
    #    play, pause, stop, skipforward, framestep, skipback, dummysep, volume, no revision key. Byte for
    #    byte what 2.5.4 itself saves (measured: seeded with an unknown id among the buttons, its customize
    #    dialog opened and closed, it wrote this back without the unknown id). Here the movable part starts
    #    at index 3, not 4. develop already reads this one right; the case guards the fix for case 30, where
    #    starting every revision-0 layout at 4 would drop skipforward from this one.
    if (Test-CaseSelected 'toolbar-older-layout-keeps-its-order') {
        $layout = Get-ButtonSequenceIni @(887, 888, 890, 922, 891, 921, 945, 909)
        $c = Invoke-PlayerCase -Name 'toolbar-older-layout-keeps-its-order' -Clip 'stereo.mkv' `
            -IniSections @{ 'Toolbars\PlayerToolBar' = $layout } -ProbeAt '2'
        $tbProbe = @($c.Run.probes)[0]
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $tbProbe -or $null -eq $tbProbe.toolbarIds) {
            $problems += 'the player toolbar was not found'
        } else {
            $ids = @($tbProbe.toolbarIds)
            $buttonsInOrder = @($ids | Where-Object { $_ -ne 957 -and $_ -ne 945 }) -join ','
            $saved = '887,888,890,922,891,921,909'
            if ($buttonsInOrder -ne $saved) { $problems += "the saved layout was not kept: buttons $buttonsInOrder, saved $saved ($($ids -join ','))" }
        }
        Complete-Case 'toolbar-older-layout-keeps-its-order' $problems
    }

    # A profile without SecondarySubVerPos must default the secondary subtitle's vertical
    # position to 8, the constructor's value: LoadSettings read the key with a GetProfileInt
    # fallback of 0 while the out-of-range fallback and the constructor used 8, so a profile
    # missing the key put the secondary subtitle at the very top. clsid2/mpc-hc@51937d1eee
    # (#4299). The case's ini never carries the key, and the player's own shutdown writes the
    # settings back, so the saved ini holds what LoadSettings made of it.
    if (Test-CaseSelected 'secondary-sub-position-defaults-to-8') {
        $c = Invoke-PlayerCase -Name 'secondary-sub-position-defaults-to-8' -Clip 'stereo.mkv'
        $verPos = Get-IniValue $c.Ini 'Settings' 'SecondarySubVerPos'
        Complete-Case 'secondary-sub-position-defaults-to-8' @(
            (Get-ProcessProblem $c.Run),
            $(if ($verPos -ne '8') { "the saved profile's SecondarySubVerPos is $verPos, expected 8 (the default for a profile without the key)" })
        )
    }

    # 37. A floating playlist must be restored when leaving fullscreen, even with windowed
    #    controls on autohide: clsid2/mpc-hc@5f9e5d66df (#4083). On leaving fullscreen the
    #    autohide path (SetHiddenDueToFullscreen(false, true)) only knows dock zones, so a
    #    floating bar handed to it stays hidden; the fix restores a floating bar right away.
    #    The seed floats the bar: [ToolBars\Playlist] DockState=59423 (AFX_IDW_DOCKBAR_FLOAT,
    #    CPlayerBar::LoadState) with Visible=1 (CPlayerPlaylistBar::SaveState's key).
    #    HidePlaylistFullScreen and HideWindowedControls are the settings the fix's condition
    #    reads. Fullscreen on and off are posted at 4 and 7 s; the probes after must find the
    #    playlist's list view visible again. Unfixed 2.8.0: the bar stays hidden after leaving
    #    fullscreen. The 3 s probe guards the seed: the bar must be visible then. The toggles land
    #    on a clip that is still playing: on the 4 s stereo.mkv the second toggle could land after the
    #    end, where ID_VIEW_FULLSCREEN does nothing, and the player stayed fullscreen; long.mkv runs
    #    20 s. A run whose window is still fullscreen after the second toggle says so instead of
    #    blaming the bar.
    if (Test-CaseSelected 'floating-playlist-restored-after-fullscreen') {
        $c = Invoke-PlayerCase -Name 'floating-playlist-restored-after-fullscreen' -Clip 'long.mkv' -Switches '/play' `
            -Settings @{ HideWindowedControls = 1; HidePlaylistFullScreen = 1 } `
            -IniSections @{ 'ToolBars\Playlist' = @{ Visible = 1; DockState = 59423 } } `
            -PostCommands '4:830,7:830' -ProbeAt '3,8.5,11,14' -CloseAtSec 15
        $posts = @($c.Run.posts)
        $probes = @($c.Run.probes)
        $problems = @((Get-ProcessProblem $c.Run))
        if (@($posts | Where-Object delivered).Count -ne 2) { $problems += 'not every posted fullscreen toggle reached a window' }
        if ($probes.Count -ne 4 -or @($probes | Where-Object found).Count -ne 4) {
            $problems += 'the playlist list control was not found at every probe'
        } else {
            if (-not $probes[0].visible) { $problems += 'the seeded floating playlist was not visible before fullscreen' }
            $after = $probes[-1].mainRect; $wa = $probes[-1].workArea
            if ($after.left -le $wa.left -and $after.top -le $wa.top -and $after.right -ge $wa.right -and $after.bottom -gt $wa.bottom) {
                $problems += "the player was still fullscreen at 14 s (window $($after.left),$($after.top),$($after.right),$($after.bottom)): a fullscreen toggle did not take effect, so the case proves nothing about the bar"
            } elseif (-not $probes[-1].visible) { $problems += "the floating playlist was not restored after leaving fullscreen (visible at 8.5/11/14 s: $(@($probes[1..3] | ForEach-Object { [bool]$_.visible }) -join '/'))" }
        }
        Complete-Case 'floating-playlist-restored-after-fullscreen' $problems
    }

    # 38. Zoom +/- must keep the window inside the work area, must maximise when the zoom
    #    fills it, and must do nothing on an audio-only file showing the logo:
    #    clsid2/mpc-hc@a9d0cf671b (#3826). Two runs. The logo run plays dub.wav and posts
    #    ID_VIEW_ZOOM_ADD (33457) three times: after the fix each is a no-op and the probed
    #    window rect does not move; 2.6.4 zooms the logo's window by 2% of the work area per
    #    press. The fill run seeds the window (LastWindowRect, RememberWindowPos/Size on,
    #    AutoZoom off so the open does not resize it) at the player's idea of a full work
    #    area: the work area probed in the logo run, inflated by the invisible borders the
    #    same probe read off the window (the player's GetWorkAreaRect inflates by exactly
    #    that, so the seed is its maxRect, 4 px wider per side to be past any rounding).
    #    One zoom-in then ends at newRect == maxRect and the fix's step 5 maximises. On
    #    2.6.4 the zoom grows the window past the work area (the old default rect was never
    #    clamped) or, if Windows clamps the move, fills it without maximising -- either way
    #    one of the two asserts fails.
    if (Test-CaseSelected 'zoom-stays-in-work-area') {
        $problems = @()
        $a = Invoke-PlayerCase -Name 'zoom-stays-in-work-area-logo' -Clip 'dub.wav' -Switches '/play' `
            -PostCommands '3:33457,3.6:33457,4.2:33457' -ProbeAt '2,5.5' -CloseAtSec 7
        $logoProbes = @($a.Run.probes)
        $problems += (Get-ProcessProblem $a.Run)
        if (@($a.Run.posts | Where-Object delivered).Count -ne 3) { $problems += 'not every posted zoom reached a window' }
        if ($logoProbes.Count -ne 2 -or -not $logoProbes[0].mainRect -or -not $logoProbes[1].mainRect) {
            $problems += 'the main window rect was not probed at both times'
        } else {
            foreach ($edge in 'left', 'top', 'right', 'bottom') {
                $moved = [math]::Abs($logoProbes[0].mainRect.$edge - $logoProbes[1].mainRect.$edge)
                if ($moved -gt 2) { $problems += "zooming the logo moved the window's $edge edge by $moved px (a no-op was expected)" }
            }
        }
        $wa = $logoProbes[0].workArea; $mr = $logoProbes[0].mainRect; $fr = $logoProbes[0].frameRect
        if (-not $wa -or -not $mr -or -not $fr) {
            $problems += 'no work area or frame bounds from the logo run to seed the fill run from'
        } else {
            # The invisible borders as the probe read them, then the seed rect: the work area
            # inflated by the borders (the player's maxRect) plus 4 px per side.
            $bL = $fr.left - $mr.left; $bT = $fr.top - $mr.top; $bR = $mr.right - $fr.right; $bB = $mr.bottom - $fr.bottom
            $seedRect = [ordered]@{ left = $wa.left - $bL - 4; top = $wa.top - $bT - 4; right = $wa.right + $bR + 4; bottom = $wa.bottom + $bB + 4 }
            $seed = Get-RectIniBinary $seedRect.left $seedRect.top $seedRect.right $seedRect.bottom
            $b = Invoke-PlayerCase -Name 'zoom-stays-in-work-area-fill' -Clip 'stereo.mkv' -Switches '/play' `
                -Settings @{ RememberWindowPos = 1; RememberWindowSize = 1; AutoZoom = 0; LastWindowRect = $seed } `
                -PostCommands '3:33457' -ProbeAt '2,4.5' -CloseAtSec 6.5
            $fillProbes = @($b.Run.probes)
            $fillPosts = @($b.Run.posts)
            $problems += (Get-ProcessProblem $b.Run)
            if (-not $fillPosts -or -not $fillPosts[0] -or -not $fillPosts[0].delivered) { $problems += 'the posted zoom-in did not reach a window' }
            if ($fillProbes.Count -ne 2 -or -not $fillProbes[0].mainRect -or -not $fillProbes[1].mainRect) {
                $problems += 'the main window rect was not probed at both times'
            } else {
                foreach ($edge in 'left', 'top', 'right', 'bottom') {
                    $off = [math]::Abs($fillProbes[0].mainRect.$edge - $seedRect.$edge)
                    if ($off -gt 10) { $problems += "the seeded window's $edge edge is at $($fillProbes[0].mainRect.$edge), seeded $($seedRect.$edge): the seed did not land" }
                }
                $p = $fillProbes[1]
                if ($p.mainRect.left -lt $wa.left - 16 -or $p.mainRect.top -lt $wa.top - 16 -or $p.mainRect.right -gt $wa.right + 16 -or $p.mainRect.bottom -gt $wa.bottom + 16) {
                    $problems += "after zoom-in the window ($($p.mainRect.left),$($p.mainRect.top),$($p.mainRect.right),$($p.mainRect.bottom)) is outside the work area ($($wa.left),$($wa.top),$($wa.right),$($wa.bottom))"
                }
                if (-not $p.maximized) { $problems += 'the zoom that fills the work area did not maximise the window' }
            }
        }
        Complete-Case 'zoom-stays-in-work-area' $problems
    }

    # The RAR case needs a fixture the generator builds only when rar.exe is on the host.
    $rarCases = @('rar-skip-within-archive')
    $rarReady = Test-Path (Join-Path $media 'two-entry.rar')
    if (-not $rarReady) {
        $wanted = @($rarCases | Where-Object { Test-CaseSelected $_ })
        if ($wanted.Count) {
            $skipped += $wanted.Count
            Note Yellow "skipped $($wanted -join ', '): the RAR fixtures are missing from $media (New-PlaybackClips.ps1 builds them only when C:\Program Files\WinRAR\Rar.exe exists)"
        }
        $rarCases = @()
    }

    # 39. Skip-forward inside a multi-entry RAR must open the next ENTRY, not the next file
    #    in the folder: clsid2/mpc-hc@19432a0678 (#3644). two-entry.rar holds stereo.mkv
    #    (440/880 Hz) and third.mkv (1600 Hz), stored, in that order. Opening it raises the
    #    "Select Media from RAR" dialog (RarEntrySelectorDialog, entry 0 preselected), which
    #    the guest accepts with IDOK at 2 s (-AcceptDialogAt); the ID_NAVIGATE_SKIPFORWARDFILE
    #    (920) posted at 6 s must then produce a second capture sounding 1600 Hz. Unfixed
    #    2.5.5: the skip falls through to SearchInDir and opens the next file in the folder
    #    (twotracks.mkv, 1200 Hz) instead.
    if ($rarCases -contains 'rar-skip-within-archive' -and (Test-CaseSelected 'rar-skip-within-archive')) {
        $c = Invoke-PlayerCase -Name 'rar-skip-within-archive' -Clip 'two-entry.rar' -Switches '/play' `
            -AcceptDialogAt '2:Select Media from RAR,3.5:Select Media from RAR' -PostCommands '6:920' -CloseAtSec 12
        $accepts = @($c.Run.dialogAccepts)
        $posts = @($c.Run.posts)
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $accepts -or -not @($accepts | Where-Object delivered)) { $problems += 'the RAR entry selector was not accepted (the "Select Media from RAR" dialog)' }
        if (-not $posts -or -not $posts[0] -or -not $posts[0].delivered) { $problems += 'the posted skip did not reach a window' }
        if ($c.Wavs.Count -ne 2) {
            $problems += "$($c.Wavs.Count) audio stream(s) reached the endpoint, expected 2 (the first entry, then the second)"
        } else {
            $problems += (Test-Audio $c.Wavs[0] $stereo.audio[0].tones 4 1.0)
            $problems += (Test-Audio $c.Wavs[1] $clips.clips.'third.mkv'.audio[0].tones 4 1.0)
        }
        Complete-Case 'rar-skip-within-archive' $problems
    }

    # 40. ReplayGain must apply the track gain from the tags: clsid2/mpc-hc@2607141ae5
    #    (#4155). rg.flac is 8 s of 440 Hz stereo at half amplitude tagged
    #    REPLAYGAIN_TRACK_GAIN=-6.00 dB (no peak tag, so the clipping guard has nothing to
    #    clamp). Two runs on the same clip, ReplayGainMode 1 (track) vs 0 (off); the on
    #    run's RMS must be about 6 dB below the off run's. FLAC only: the commit reads the
    #    tags from the container metadata as ffmpeg keeps them (FLAC, MP4, ID3v2), and Opus
    #    is not among them. Unfixed 2.8.1 does not know the setting and both runs come out
    #    equal.
    if (Test-CaseSelected 'replaygain-track-gain') {
        $on = Invoke-PlayerCase -Name 'replaygain-track-gain-on' -Clip 'rg.flac' -Settings @{ ReplayGainMode = 1 }
        $off = Invoke-PlayerCase -Name 'replaygain-track-gain-off' -Clip 'rg.flac' -Settings @{ ReplayGainMode = 0 }
        $rmsOn = Get-CaptureRms $on.Wav
        $rmsOff = Get-CaptureRms $off.Wav
        $problems = @((Get-ProcessProblem $on.Run), (Get-ProcessProblem $off.Run))
        $problems += (Test-Audio $on.Wav $clips.clips.'rg.flac'.audio[0].tones 8 1.0)
        $problems += (Test-Audio $off.Wav $clips.clips.'rg.flac'.audio[0].tones 8 1.0)
        if ($null -eq $rmsOn -or $null -eq $rmsOff) {
            $problems += 'could not measure the capture RMS for both runs'
        } else {
            $db = 20 * [math]::Log10($rmsOn / $rmsOff)
            if ([math]::Abs($db - (-6.0)) -gt 1.0) {
                $problems += "ReplayGain on vs off is $([math]::Round($db, 1)) dB, expected -6.0 +/- 1 (rms $([math]::Round($rmsOn, 4)) vs $([math]::Round($rmsOff, 4)))"
            }
        }
        Complete-Case 'replaygain-track-gain' $problems
    }

    # 41. HLG on EVR-CP must be converted to SDR, not passed through washed out:
    #    clsid2/mpc-hc@f185a85594 (#4287) runs an HLG-to-SDR pixel shader first in the
    #    DX9 chain. flat_hlg.mkv is a 10-bit HLG flat field at signal 0.5 (Y=502 limited,
    #    BT.2020 primaries, neutral chroma, so the BT.2020->BT.709 matrix is a no-op on it).
    #    The expected level, 96.4, is computed from the shader's own constants in
    #    Get-FieldLevel; 2.8.2 has no conversion and shows the 0.5 signal as-is: measured
    #    126.4. DSVidRen 11 is EVR-CP. The 8-wide tolerance keeps 96.4 far from 126.4.
    if (Test-CaseSelected 'hlg-on-evrcp-is-not-washed-out') {
        $field = $clips.clips.'flat_hlg.mkv'.field
        $c = Invoke-PlayerCase -Name 'hlg-on-evrcp-is-not-washed-out' -Clip 'flat_hlg.mkv' `
            -Switches '/play /close /fullscreen /monitor 2' -PlugModes '1920x1080@60' -CaptureAtSec 3.5 `
            -Settings @{ DSVidRen = 11 } -IniSections $rendererLav
        Complete-Case 'hlg-on-evrcp-is-not-washed-out' @(
            (Get-ProcessProblem $c.Run),
            (Test-FlatField $c.Png $field 200 8)
        )
    }

    # 42-43. The /slave API (MpcApi.h): the guest hosts a window the player connects back to over
    #    WM_COPYDATA, sends commands as src/MPCTestAPI does and records every reply, so these
    #    cases assert on the protocol itself -- what the player tells a controlling application.
    #
    #    api-setposition-before-load (3d06f27984) is not among them, on purpose. The commit
    #    ignored CMD_SETPOSITION until the file is LOADED, but an early SETPOSITION was already a
    #    no-op on the unfixed build: SeekTo returns when m_pMS is still null, and once the graph
    #    exists mid-load the seek either waits out the duration check or is discarded by the
    #    load's own positioning, so both builds start at 0 and honour the post-load seek -- there
    #    is no observable difference to aim an assertion at. The commit's user-visible fix was
    #    posting the command's action instead of running it inside the media-close chain that
    #    delivered it (a synchronous CloseMedia re-entering a close), which needs a close already
    #    in flight when the command lands: a race this harness cannot stage deterministically.

    # 42. The selected audio track as the API reports it: clsid2/mpc-hc@e7053ee236 (#4213,
    #    unfixed 2.8.2). SendAudioTracksToApi marked the current stream with
    #    `dwFlags == AMSTREAMSELECTINFO_EXCLUSIVE`, but the audio switcher forwards the upstream
    #    splitter's flags for the selected input (StreamSwitcher.cpp Info: *pdwFlags = dwFlags
    #    from the splitter's own Info), and LAV Splitter reports its enabled stream
    #    AMSTREAMSELECTINFO_ENABLED -- the equality never held, and CMD_LISTAUDIOTRACKS always
    #    ended in |-1. twotracks.mkv's default is track 2, so the list must come back
    #    name|name|1. The current-track query is the control: GetCurrentAudioTrackIdx tested
    #    & ENABLED, which held, so it answers 1 on the unfixed build too and proves the second
    #    track really is the one selected -- a pass cannot come from the wrong track playing.
    #    The subtitle half of the fix (iSelected = j, the per-filter index, instead of i, the
    #    running index) sits in the IAMStreamSelect branch, which only external subtitle source
    #    filters take; subs.mkv's embedded tracks go through the ISubStream branch, where the two
    #    indices coincide, so no fixture here can show it.
    if (Test-CaseSelected 'api-reports-selected-audio-track') {
        $c = Invoke-ApiCase -Name 'api-reports-selected-audio-track' -Clip 'twotracks.mkv' -CloseAtSec 5 -Commands @(
            '3:CMD_GETAUDIOTRACKS:',
            '3.3:CMD_GETCURRENTAUDIOTRACK:'
        )
        $problems = @((Get-ProcessProblem $c.Run))
        $replies = @($c.Run.replies)
        if (-not $c.Run.connect) {
            $problems += 'the player never connected to the API host'
        } else {
            $list = $replies | Where-Object { $_.cmd -eq 'CMD_LISTAUDIOTRACKS' } | Select-Object -Last 1
            $current = $replies | Where-Object { $_.cmd -eq 'CMD_CURRENTAUDIOTRACK' } | Select-Object -Last 1
            if (-not $list) {
                $problems += 'CMD_GETAUDIOTRACKS got no CMD_LISTAUDIOTRACKS reply'
            } else {
                # name|name|...|selected, a literal | inside a name escaped as \| (MpcApi.h)
                $fields = $list.payload -split '(?<!\\)\|'
                $selected = $fields[-1]
                if ($fields.Count -ne 3) { $problems += "the audio track list has $($fields.Count - 1) entries, expected 2 ($($list.payload))" }
                if ($selected -ne '1') { $problems += "the API reports selected audio track $selected, expected 1 (the container's default is track 2; unfixed 2.8.2 reports -1)" }
            }
            if (-not $current) {
                $problems += 'CMD_GETCURRENTAUDIOTRACK got no CMD_CURRENTAUDIOTRACK reply'
            } elseif ($current.payload -ne '1') {
                $problems += "the current-track query reports $($current.payload), expected 1 (the control: it answers this on the unfixed build too)"
            }
        }
        Complete-Case 'api-reports-selected-audio-track' $problems
    }

    # 43. Volume and mute over the API: clsid2/mpc-hc@d9f4975bff (#4075, unfixed 2.8.0) added
    #    CMD_SETVOLUME and CMD_SETMUTE plus the CMD_GETVOLUME/CMD_GETMUTE queries, which answer
    #    CMD_CURRENTVOLUME/CMD_CURRENTMUTE. On the unfixed build the command ids mean nothing:
    #    the player ignores them and never answers, so every reply assert fails there -- and the
    #    capture never goes quiet. The setters are honored only from the connected host's window
    #    (MpcApi.h), which the guest's host window is. The mute must not move the volume (the
    #    query after it still says 40), and the WAV must go silent for the muted stretch and come
    #    back after the unmute.
    if (Test-CaseSelected 'api-volume-and-mute-round-trip') {
        $c = Invoke-ApiCase -Name 'api-volume-and-mute-round-trip' -Clip 'long.mkv' -CloseAtSec 9.5 -Commands @(
            '2.5:CMD_GETVOLUME:',
            '3:CMD_SETVOLUME:40',
            '3.3:CMD_GETVOLUME:',
            '5:CMD_SETMUTE:1',
            '5.3:CMD_GETMUTE:',
            '5.6:CMD_GETVOLUME:',
            '7.5:CMD_SETMUTE:0',
            '7.8:CMD_GETMUTE:'
        )
        $problems = @((Get-ProcessProblem $c.Run))
        $replies = @($c.Run.replies)
        if (-not $c.Run.connect) {
            $problems += 'the player never connected to the API host'
        } else {
            # The first reply of a kind at or after a time: what the player reported then. A
            # setter's own change notification and the answer to the query both qualify.
            $replyAt = {
                param([string] $Cmd, [double] $At)
                $replies | Where-Object { $_.cmd -eq $Cmd -and $_.at -ge $At } | Select-Object -First 1
            }
            if (-not @($replies | Where-Object { $_.cmd -eq 'CMD_CURRENTVOLUME' })) {
                $problems += 'CMD_GETVOLUME was never answered (the volume/mute commands are new in #4075; the unfixed build never answers)'
            }
            $vol40 = & $replyAt 'CMD_CURRENTVOLUME' 3.0
            $muteOn = & $replyAt 'CMD_CURRENTMUTE' 5.0
            $volWhileMuted = & $replyAt 'CMD_CURRENTVOLUME' 5.3
            $muteOff = & $replyAt 'CMD_CURRENTMUTE' 7.5
            if (-not $vol40 -or $vol40.payload -ne '40') { $problems += "after CMD_SETVOLUME 40 the player reports volume $(if ($vol40) { $vol40.payload } else { 'nothing' }), expected 40" }
            if (-not $muteOn -or $muteOn.payload -ne '1') { $problems += "after CMD_SETMUTE 1 the player reports mute $(if ($muteOn) { $muteOn.payload } else { 'nothing' }), expected 1" }
            if ($muteOn -and (-not $volWhileMuted -or $volWhileMuted.payload -ne '40')) { $problems += "muted, the volume query reports $(if ($volWhileMuted) { $volWhileMuted.payload } else { 'nothing' }), expected 40 (mute must not move the volume)" }
            if (-not $muteOff -or $muteOff.payload -ne '0') { $problems += "after CMD_SETMUTE 0 the player reports mute $(if ($muteOff) { $muteOff.payload } else { 'nothing' }), expected 0" }
        }
        if (-not $c.Wav) {
            $problems += 'no audio reached the endpoint'
        } else {
            # The capture starts when the render stream opens (about a second into the run), so
            # its clock is not the case's: the muted stretch is found in the data -- a contiguous
            # silent run mid-capture, closed by sound again -- not read off absolute times.
            $timeline = @(& (Join-Path $PSScriptRoot 'Get-ToneTimeline.ps1') -Wav $c.Wav)
            $sound = @($timeline | Where-Object { $_.hz -gt 0 })
            if (-not $sound) {
                $problems += 'the capture never sounds'
            } else {
                $firstSound = $sound[0].t
                $head = @($timeline | Where-Object { $_.t -ge $firstSound -and $_.t -le $firstSound + 2.5 })
                if (@($head | Where-Object { $_.hz -eq 0 }).Count) { $problems += 'the capture is silent before the mute command' }
                # The longest silent run after playback was underway that a sounding window
                # closes; a run still open at the end (the stream closing) does not count.
                $runStart = -1.0; $runLen = 0; $bestLen = 0
                foreach ($w in $timeline) {
                    if ($w.t -le $firstSound + 2.0) { continue }
                    if ($w.hz -eq 0) {
                        if ($runStart -lt 0) { $runStart = $w.t; $runLen = 0 }
                        $runLen++
                    } else {
                        if ($runLen -gt $bestLen) { $bestLen = $runLen }
                        $runStart = -1.0; $runLen = 0
                    }
                }
                if ($bestLen -lt 6) {   # 6 windows of 0.25 s = 1.5 s; the mute holds for 2.5
                    $problems += 'no muted stretch in the capture, followed by sound again (expected about 2.5 s of silence after CMD_SETMUTE 1, sound after CMD_SETMUTE 0)'
                }
            }
        }
        Complete-Case 'api-volume-and-mute-round-trip' $problems
    }

    # 44. Cover art of the next file in the same folder: clsid2/mpc-hc@c9a1ceda5e ("Fix a coverart
    #    loading issue"). UPDATE_MEDIA_ART caches the folder and author it last searched and skips
    #    CoverArt::FindExternal while they match; the unfixed build cached them even when the search
    #    found nothing. art\a.wav has no art, art\b.wav has its own b.png (still.png, flat red).
    #    Opening b over a playing a queues it, so the close in between does not clear the cache
    #    (CloseMedia runs UPDATE_MEDIA_ART only when no next file is queued), and the unfixed build
    #    never looks for b.png: the view stays artless. Unfixed 2.6.4 (the fix is in 2.7.0).
    if (Test-CaseSelected 'cover-art-next-file-in-same-folder') {
        $c = Invoke-PlayerCase -Name 'cover-art-next-file-in-same-folder' -Clip 'art\a.wav' `
            -Switches '/play /monitor 2' -PlugModes '1920x1080@60' `
            -SecondArgumentLine '"C:\mpc-test\media\art\b.wav"' -SecondAtSec 3 -CaptureAtSec 7 -CloseAtSec 9
        $problems = @(Get-ProcessProblem $c.Run)
        if (-not $c.Png) {
            $problems += 'no frame was captured'
        } else {
            # The player is windowed on the plugged monitor and the art is fitted into its view, so
            # count red samples over the whole screen rather than probe one point; neither the
            # desktop nor the logo shown without art has any saturated red. A 600x340 view is about
            # 3200 samples at step 8.
            $bmp = [System.Drawing.Bitmap]::FromFile($c.Png)
            $red = 0; $total = 0
            try {
                for ($y = 0; $y -lt $bmp.Height; $y += 8) {
                    for ($x = 0; $x -lt $bmp.Width; $x += 8) {
                        $total++
                        if ((Get-ColourName $bmp.GetPixel($x, $y)) -eq 'red') { $red++ }
                    }
                }
            } finally { $bmp.Dispose() }
            if ($red -lt 1000) {
                $problems += "b.wav's cover art (b.png, flat red) is not shown: $red of $total samples are red (the folder cache from a.wav, which has no art, skipped the search)"
            }
        }
        Complete-Case 'cover-art-next-file-in-same-folder' $problems
    }

    # The two translation cases need Lang\mpcresources.de.dll and .fr.dll beside the player, built for
    # its version: Translations::SetLanguage loads a satellite only when its fixed file version is the
    # exe's major.minor.patch.0, and otherwise falls back to English without a word. A slot has them
    # only if it built the translations, and a later project-only build leaves the old ones behind (seen
    # on a slot with a 2.8.3 exe and 2.8.2 DLLs: the cases then ran in English and failed as if the
    # player were broken). So they are checked here, and the cases skipped with the reason.
    $languageCases = @('open-dialog-icon-with-translation', 'reopen-dialog-after-language-change')
    $exeVer = (Get-Item (Join-Path $playerDir 'mpc-hc64.exe')).VersionInfo
    $wantLang = '{0}.{1}.{2}.0' -f $exeVer.FileMajorPart, $exeVer.FileMinorPart, $exeVer.FileBuildPart
    $langProblems = foreach ($lang in 'de', 'fr') {
        $dll = Join-Path $playerDir "Lang\mpcresources.$lang.dll"
        if (-not (Test-Path $dll)) { "Lang\mpcresources.$lang.dll is missing" }
        else {
            $v = (Get-Item $dll).VersionInfo
            $got = '{0}.{1}.{2}.{3}' -f $v.FileMajorPart, $v.FileMinorPart, $v.FileBuildPart, $v.FilePrivatePart
            if ($got -ne $wantLang) { "Lang\mpcresources.$lang.dll is $got, the player needs $wantLang" }
        }
    }
    if ($langProblems) {
        $wanted = @($languageCases | Where-Object { Test-CaseSelected $_ })
        if ($wanted.Count) {
            $skipped += $wanted.Count
            Note Yellow "skipped $($wanted -join ', '): $($langProblems -join '; ') ($playerDir). Build the translations for this exe: build.bat Build x64 Translations (or a full build.bat Build x64 Release)."
        }
        $languageCases = @()
    }

    # 45. The Open dialog's icon with a translation active: #4119, 10c2c03ebd. LoadStaticIcon took
    #    the icon from AfxGetResourceHandle(), which with a translation is the satellite DLL, and the
    #    satellites carry no icons; the static stayed empty. The fix loads it from the exe. German
    #    (1031) from the start; the Open dialog (ID_FILE_OPENMEDIA 800) is probed by its icon static,
    #    IDR_MAINFRAME 128, then cancelled. Unfixed 2.8.1.
    if ($languageCases -contains 'open-dialog-icon-with-translation' -and (Test-CaseSelected 'open-dialog-icon-with-translation')) {
        $c = Invoke-PlayerCase -Name 'open-dialog-icon-with-translation' -Clip 'long.mkv' -Switches '/play' `
            -Settings @{ InterfaceLanguage = 1031 } -PostCommands '2:800' -ControlAt '4:probe:128,5:cmd:128:2' -CloseAtSec 7
        $problems = @(Get-ProcessProblem $c.Run)
        $iconProbe = @($c.Run.controls) | Where-Object { $_.op -eq 'probe' } | Select-Object -First 1
        if (-not $iconProbe -or -not $iconProbe.found) {
            $problems += 'the Open dialog (its icon static, id 128) was not found'
        } else {
            if ($iconProbe.dialog -eq 'Open') { $problems += 'the Open dialog is titled "Open": the German translation was not active, so the case proves nothing' }
            if (-not $iconProbe.icon) { $problems += "the Open dialog ('$($iconProbe.dialog)') shows no icon: it was looked up in the translation DLL (#4119)" }
        }
        Complete-Case 'open-dialog-icon-with-translation' $problems
    }

    # 46. Reopening a dialog after a language change: f261d1b782 (#3902). CDpiAwareResizableDialog
    #    cached the dialog template pointer from the first open; a language change frees the satellite
    #    DLL that pointer lives in, so the next open of the same dialog object read unmapped memory
    #    and the player crashed. Organize Favorites (ID_FAVORITES_ORGANIZE 937) is a long-lived member
    #    of the frame whose window is only hidden on Cancel, so its object and its cache survive the
    #    change. German first (the template comes from mpcresources.de.dll); open it (found by its
    #    tab control, IDC_TAB1 11200) and cancel it; Options (815) opens on the Theme page
    #    (LastUsedPage = IDD_PPAGETHEME 10038), its language combo (IDC_COMBO2 11001, item data the
    #    LANGID) goes to French (1036) and OK frees the German DLL; then Organize Favorites again,
    #    and grow it by 80 px: a visible resize reads the template (OnSize -> GetDialogFontInfo),
    #    and the unfixed build reads it through the dangling pointer. The command is disabled while
    #    there are no favorites, so the profile carries one. The reshown window keeps its German
    #    title (it is not recreated), so that the change happened is read from the ini the player
    #    saves on exit. Unfixed 2.7.1: the resize kills the player, exit code 0xC000041D (an exception
    #    inside a window procedure).
    if ($languageCases -contains 'reopen-dialog-after-language-change' -and (Test-CaseSelected 'reopen-dialog-after-language-change')) {
        $c = Invoke-PlayerCase -Name 'reopen-dialog-after-language-change' -Clip 'long.mkv' -Switches '/play' `
            -Settings @{ InterfaceLanguage = 1031; LastUsedPage = 10038 } `
            -IniSections @{ 'Favorites\Files' = @{ Name0 = 'Long;0;0;C:\mpc-test\media\long.mkv' } } -PostCommands '2:937,5:815,11:937' `
            -ControlAt '3:probe:11200,4:cmd:11200:2,7:combo:11001:1036,8:cmd:11001:1,12.5:size:11200:80,14:probe:11200,15:cmd:11200:2' -CloseAtSec 17
        $problems = @(Get-ProcessProblem $c.Run)
        $steps = @($c.Run.controls)
        $first = $steps | Where-Object { $_.op -eq 'probe' -and $_.at -lt 5 } | Select-Object -First 1
        $combo = $steps | Where-Object { $_.op -eq 'combo' } | Select-Object -First 1
        $resize = $steps | Where-Object { $_.op -eq 'size' } | Select-Object -First 1
        $again = $steps | Where-Object { $_.op -eq 'probe' -and $_.at -gt 13 } | Select-Object -First 1
        if (-not $first -or -not $first.found) { $problems += 'Organize Favorites did not open the first time' }
        if (-not $combo -or -not $combo.found -or $combo.index -lt 0) { $problems += 'the Theme page language combo with French was not found, so the language did not change' }
        if (-not $resize -or -not $resize.found) { $problems += 'Organize Favorites did not open again after the language change' }
        if (-not $again -or -not $again.found) { $problems += 'Organize Favorites was gone after the resize (the player read the freed German template)' }
        if (-not $c.Run.exitCode -and (Get-IniValue $c.Ini 'Settings' 'InterfaceLanguage') -ne '1036') {
            $problems += "the saved InterfaceLanguage is '$(Get-IniValue $c.Ini 'Settings' 'InterfaceLanguage')', not 1036: the language did not change, so the case proves nothing"
        }
        Complete-Case 'reopen-dialog-after-language-change' $problems
    }

    # 47. A modeless resizable dialog follows a display scale change: e704c6b7af (#3678, "dpi-aware
    #    dialog to support modeless dialogs ..."). Organize Favorites (937; it needs a favorite to be
    #    enabled) opens at 100%, the primary monitor goes to 125% under it, and the dialog, its tab
    #    control (IDC_TAB1 11200) and its OK button (IDOK 1) are measured before and after.
    #    Windows resizes the dialog window itself on both builds, so that proves nothing; what the fix
    #    does is re-lay the controls out from the template at the new DPI. On unfixed 2.5.5 the OK
    #    button keeps its 100% size in a scaled dialog (x1.00). Asserted, for the scale s Windows
    #    actually applied: OK at least 1 + (s-1)/2 times taller and 1 + (s-1)/5 wider (at 150%, x1.25
    #    and x1.1, the values this case first used on Windows 10), and still inside the dialog.
    #    125%, not 150%: a 1024x768 guest offers up to 125%, and Windows 11 keeps the effective DPI at
    #    125% when asked for more, where Windows 10 applies it. The runner reads the effective DPI
    #    after the change, and a change that did not take is reported as such.
    if (Test-CaseSelected 'modeless-dialog-follows-dpi-change') {
        $c = Invoke-PlayerCase -Name 'modeless-dialog-follows-dpi-change' -Clip 'long.mkv' -Switches '/play' `
            -IniSections @{ 'Favorites\Files' = @{ Name0 = 'Long;0;0;C:\mpc-test\media\long.mkv' } } -PostCommands '2:937' `
            -ControlAt '3:probe:11200,3.2:probe:1,4:dpi:0:125,8:probe:11200,8.2:probe:1,9:cmd:11200:2,10:dpi:0:100' -CloseAtSec 12
        $problems = @(Get-ProcessProblem $c.Run)
        $steps = @($c.Run.controls)
        $dpiStep = $steps | Where-Object { $_.op -eq 'dpi' -and $_.percent -eq 125 } | Select-Object -First 1
        $scale = if ($dpiStep -and $dpiStep.effectiveDpi) { $dpiStep.effectiveDpi / 96 } else { 0 }
        if ([math]::Abs($scale - 1.25) -gt 0.01) { $problems += "the display scale did not change to 125% (effective DPI $(if ($dpiStep) { $dpiStep.effectiveDpi } else { 'unread' })), so the case proves nothing" }
        $probeOf = { param([int] $Ctrl, [bool] $After) $steps | Where-Object { $_.op -eq 'probe' -and $_.ctrl -eq $Ctrl -and (($_.at -gt 5) -eq $After) } | Select-Object -First 1 }
        $ok0 = & $probeOf 1 $false; $ok1 = & $probeOf 1 $true
        if (-not $ok0 -or -not $ok0.found -or -not $ok1 -or -not $ok1.found) {
            $problems += 'Organize Favorites or its OK button was not found before and after the change'
        } else {
            $w = { param($r) $r[2] - $r[0] }; $h = { param($r) $r[3] - $r[1] }
            Note Gray ("      dialog {0}x{1} -> {2}x{3}, OK {4}x{5} -> {6}x{7}" -f (& $w $ok0.dialogRect), (& $h $ok0.dialogRect), (& $w $ok1.dialogRect), (& $h $ok1.dialogRect), (& $w $ok0.rect), (& $h $ok0.rect), (& $w $ok1.rect), (& $h $ok1.rect))
            $hRatio = (& $h $ok1.rect) / (& $h $ok0.rect); $wRatio = (& $w $ok1.rect) / (& $w $ok0.rect)
            if ($scale -gt 1 -and ($hRatio -lt 1 + ($scale - 1) / 2 -or $wRatio -lt 1 + ($scale - 1) / 5)) { $problems += ("the OK button changed x{0:N2} wide, x{1:N2} tall for a 100%->{2:N0}% change: the controls were not laid out again at the new DPI" -f $wRatio, $hRatio, ($scale * 100)) }
            $d = $ok1.dialogRect; $r = $ok1.rect
            if ($r[2] -gt $d[2] -or $r[3] -gt $d[3]) { $problems += "after the change the OK button ($($r -join ',')) reaches outside the dialog ($($d -join ','))" }
        }
        Complete-Case 'modeless-dialog-follows-dpi-change' $problems
    }

    # 48. The status pane reaches the time pane: a99d7ce7c9 ("Simplify statusbar relayout", #3782).
    #    CPlayerStatusBar::Relayout used to size the status label (IDC_PLAYERSTATUS 12026) to the
    #    text it held at that moment, so text that grew later was cut short; it now spans up to 8 px
    #    before the time label (IDC_PLAYERTIME 12027). Both are read from the frame while long.mkv
    #    plays. Unfixed 2.6.1.
    if (Test-CaseSelected 'status-pane-reaches-time-pane') {
        $c = Invoke-PlayerCase -Name 'status-pane-reaches-time-pane' -Clip 'long.mkv' -Switches '/play' `
            -ControlAt '4:fprobe:12026,4.2:fprobe:12027' -CloseAtSec 6
        $problems = @(Get-ProcessProblem $c.Run)
        $status = @($c.Run.controls) | Where-Object { $_.ctrl -eq 12026 } | Select-Object -First 1
        $time = @($c.Run.controls) | Where-Object { $_.ctrl -eq 12027 } | Select-Object -First 1
        if (-not $status -or -not $status.found -or -not $time -or -not $time.found) {
            $problems += 'the status bar labels were not found'
        } else {
            Note Gray "      status '$($status.text)' $($status.rect -join ','); time '$($time.text)' $($time.rect -join ',')"
            $gap = $time.rect[0] - $status.rect[2]
            if ([math]::Abs($gap - 8) -gt 1) { $problems += "the status label ends $gap px before the time label, expected 8: it was sized to its text ('$($status.text)', $($status.rect[2] - $status.rect[0]) px)" }
        }
        Complete-Case 'status-pane-reaches-time-pane' $problems
    }

    # The Color controls dialog follows the color commands: #4515. CMainFrame::OnPlayColor changed the settings
    #    and the renderer, but only the dialog's own Reset button refreshed its sliders, so Reset color settings
    #    (992) and Increase brightness (984) left an open dialog showing the old values. The profile starts at
    #    brightness 20, the dialog is opened (33464) and its brightness slider (IDC_SLI_BRIGHTNESS 11025) is read
    #    after each command: 20, then 21, then the default, 0. Unfixed cd94df90a2 (2.8.5.83) on win10-parity-2 reads 20 all three times.
    if (Test-CaseSelected 'color-dialog-follows-color-commands') {
        $c = Invoke-PlayerCase -Name 'color-dialog-follows-color-commands' -Clip 'long.mkv' -Switches '/play' `
            -Settings @{ VideoBrightness = 20 } -PostCommands '3:33464,5:984,7:992' `
            -ControlAt '4.5:slider:11025,6.5:slider:11025,8.5:slider:11025' -CloseAtSec 10
        $problems = @(Get-ProcessProblem $c.Run)
        $reads = @(@($c.Run.controls) | Where-Object { $_.op -eq 'slider' })
        if ($reads.Count -ne 3 -or @($reads | Where-Object { -not $_.found }).Count) {
            $problems += 'the Color controls brightness slider was not found at every read'
        } else {
            $pos = @($reads | ForEach-Object { $_.pos })
            Note Gray "      brightness slider: $($pos -join ', ')"
            if ($pos[0] -ne 20) { $problems += "the dialog opened at $($pos[0]), not the profile's 20: nothing after it can be judged" }
            elseif ($pos[1] -ne 21) { $problems += "after Increase brightness the slider reads $($pos[1]), expected 21" }
            if ($pos[2] -ne 0) { $problems += "after Reset color settings the slider reads $($pos[2]), expected 0" }
        }
        Complete-Case 'color-dialog-follows-color-commands' $problems
    }

    # The first paint after a stop, on EVR-CP: #4257. Pause and Play from stopped place the video rect
    # (MoveVideoWindow(false, true)) while the presenter is still stopped, and that paint rendered whatever
    # its video surface held: the last frame before the stop. bluered.mkv is blue for its first second and
    # red after, so stopped in the red part, the first frame that may follow a pause or a play is frame 0,
    # blue, and every red read in between is the stale picture. Each vwatch posts the command and reads the
    # pane's centre as fast as PrintWindow allows. The stop is at 9 s, not earlier: on a guest the renderer
    # takes seconds to start, and a stop still inside the blue second makes the stale frame blue too, so
    # the reads at 8.5 s and 14.5 s must see red or the case proves nothing. Frame 0 is made expensive (see
    # New-PlaybackClips.ps1) so the stale paint outlasts a read on the guest's software renderer. Unfixed
    # develop 8f79ced007 on win10-parity-2: RRBBB... after both the pause and the play. The fix draws only
    # the cleared back buffer until a new frame is presented: kkBBB... The final read must be blue, which
    # proves the reads see the picture at all.
    if (Test-CaseSelected 'no-stale-frame-after-stop') {
        $c = Invoke-PlayerCase -Name 'no-stale-frame-after-stop' -Clip 'bluered.mkv' -Switches '/play' `
            -Settings @{ DSVidRen = 11 } -IniSections $rendererLav `
            -PostCommands '9:890,11:887,15:890' -ControlAt '8.5:vwatch:59648:0,10:vwatch:59648:888,14.5:vwatch:59648:0,16:vwatch:59648:887' -CloseAtSec 18
        $problems = @(Get-ProcessProblem $c.Run)
        foreach ($at in 8.5, 14.5) {
            $playing = @($c.Run.controls) | Where-Object { $_.op -eq 'vwatch' -and [double]$_.at -eq $at } | Select-Object -First 1
            if (-not $playing -or $playing.sequence -notmatch 'R') { $problems += "the clip was not showing its red part before the stop at $([int]$at + 1) s (read: $($playing.sequence)), so a stale frame could not be told from frame 0" }
        }
        foreach ($w in @(@{ at = 10; what = 'pause' }, @{ at = 16; what = 'play' })) {
            $r = @($c.Run.controls) | Where-Object { $_.op -eq 'vwatch' -and [double]$_.at -eq $w.at } | Select-Object -First 1
            if (-not $r -or -not $r.found) { $problems += "the video pane was not found for the $($w.what) after stop"; continue }
            Note Gray "      $($w.what) after stop: $($r.sequence)"
            if ($r.sequence -match 'R') { $problems += "the pre-stop frame (red) was shown after $($w.what) from stopped: $($r.sequence)" }
            if ($r.sequence -notmatch 'B$') { $problems += "frame 0 (blue) was not showing at the end of the $($w.what) watch: $($r.sequence)" }
        }
        Complete-Case 'no-stale-frame-after-stop' $problems
    }

    # 49. The size grip after a live DPI change, modern dark theme: #4085, 410e511aa6 (of #4037, #4140).
    #    Organize Favorites at 100%, then the primary monitor to 125%; the grip's corner is captured
    #    before and after (the runner's grip step). The grip glyph is six equal squares in the theme's
    #    grip colour (191,191,191 in Dark). Unfixed 2.8.0 redraws it after the change into a grid of
    #    the wrong size, and the squares come out clipped into bars; the fix draws six whole squares.
    #    The capture before the change is the control: six squares on both builds. 125% rather than 150%,
    #    and the effective DPI checked, for the reasons given at modeless-dialog-follows-dpi-change.
    function Get-GripSquares {
        # The glyph's connected components: pixels within 12 of (191,191,191) and neutral, inside the grip's
        # own rect. The crop also holds the window's shadow edge, whose greys reach that value.
        param([string] $Png, $Grip)
        $cw = [math]::Min(2 * ($Grip.rect[2] - $Grip.rect[0]), $Grip.dialogRect[2] - $Grip.dialogRect[0])
        $ch = [math]::Min(2 * ($Grip.rect[3] - $Grip.rect[1]), $Grip.dialogRect[3] - $Grip.dialogRect[1])
        $gx0 = $Grip.rect[0] - ($Grip.dialogRect[2] - $cw); $gx1 = $Grip.rect[2] - ($Grip.dialogRect[2] - $cw)
        $gy0 = $Grip.rect[1] - ($Grip.dialogRect[3] - $ch); $gy1 = $Grip.rect[3] - ($Grip.dialogRect[3] - $ch)
        $bmp = [System.Drawing.Bitmap]::FromFile($Png)
        try {
            $on = [bool[,]]::new($bmp.Width, $bmp.Height)
            for ($y = [math]::Max(0, $gy0); $y -lt [math]::Min($bmp.Height, $gy1); $y++) { for ($x = [math]::Max(0, $gx0); $x -lt [math]::Min($bmp.Width, $gx1); $x++) {
                $px = $bmp.GetPixel($x, $y)
                $on[$x, $y] = [math]::Abs($px.R - 191) -le 12 -and [math]::Abs($px.R - $px.G) -le 4 -and [math]::Abs($px.R - $px.B) -le 4
            } }
            $seen = [bool[,]]::new($bmp.Width, $bmp.Height)
            $parts = @()
            for ($y = 0; $y -lt $bmp.Height; $y++) { for ($x = 0; $x -lt $bmp.Width; $x++) {
                if (-not $on[$x, $y] -or $seen[$x, $y]) { continue }
                $stack = [System.Collections.Generic.Stack[int[]]]::new(); $stack.Push(@($x, $y)); $seen[$x, $y] = $true
                $x0 = $x; $x1 = $x; $y0 = $y; $y1 = $y; $n = 0
                while ($stack.Count) {
                    $q = $stack.Pop(); $n++
                    $x0 = [math]::Min($x0, $q[0]); $x1 = [math]::Max($x1, $q[0]); $y0 = [math]::Min($y0, $q[1]); $y1 = [math]::Max($y1, $q[1])
                    foreach ($dxy in @(@(1, 0), @(-1, 0), @(0, 1), @(0, -1))) {
                        $nx = $q[0] + $dxy[0]; $ny = $q[1] + $dxy[1]
                        if ($nx -ge 0 -and $ny -ge 0 -and $nx -lt $bmp.Width -and $ny -lt $bmp.Height -and $on[$nx, $ny] -and -not $seen[$nx, $ny]) { $seen[$nx, $ny] = $true; $stack.Push(@($nx, $ny)) }
                    }
                }
                $parts += [pscustomobject]@{ w = $x1 - $x0 + 1; h = $y1 - $y0 + 1; n = $n }
            } }
            $parts
        } finally { $bmp.Dispose() }
    }
    if (Test-CaseSelected 'size-grip-after-dpi-change') {
        $c = Invoke-PlayerCase -Name 'size-grip-after-dpi-change' -Clip 'long.mkv' -Switches '/play' `
            -Settings @{ MPCTheme = 1; ModernThemeMode = 0 } `
            -IniSections @{ 'Favorites\Files' = @{ Name0 = 'Long;0;0;C:\mpc-test\media\long.mkv' } } -PostCommands '2:937' `
            -ControlAt '3:grip:11200,4:dpi:0:125,8:grip:11200,9:cmd:11200:2,10:dpi:0:100' -CloseAtSec 12
        $problems = @(Get-ProcessProblem $c.Run)
        $dpiStep = @($c.Run.controls) | Where-Object { $_.op -eq 'dpi' -and $_.percent -eq 125 } | Select-Object -First 1
        if (-not $dpiStep -or $dpiStep.effectiveDpi -ne 120) { $problems += "the display scale did not change to 125% (effective DPI $(if ($dpiStep) { $dpiStep.effectiveDpi } else { 'unread' })), so the case proves nothing" }
        foreach ($at in 3, 8) {
            $when = if ($at -eq 3) { 'at 100%' } else { 'after the change to 125%' }
            $png = Join-Path $OutDir "size-grip-after-dpi-change-grip-$at.png"
            $grip = @($c.Run.controls) | Where-Object { $_.op -eq 'grip' -and $_.at -eq $at } | Select-Object -First 1
            if (-not (Test-Path $png) -or -not $grip -or -not $grip.gripFound) { $problems += "no grip capture $when"; continue }
            $parts = @(Get-GripSquares $png $grip)
            Note Gray ("      grip $when`: " + (($parts | ForEach-Object { "$($_.w)x$($_.h)" }) -join ' '))
            $squares = @($parts | Where-Object { $_.w -eq $_.h -and $_.n -eq $_.w * $_.h })
            $sizes = @($squares | ForEach-Object { $_.w } | Sort-Object -Unique)
            if ($parts.Count -ne 6 -or $squares.Count -ne 6 -or $sizes.Count -ne 1) {
                $problems += "the grip glyph $when is not six equal squares: $(($parts | ForEach-Object { "$($_.w)x$($_.h)" }) -join ' ')"
            }
        }
        Complete-Case 'size-grip-after-dpi-change' $problems
    }

    # 50-52. The status bar's audio channel icon, #4301. With Audio Info off in the status bar
    #    (ShowAudioFormatInStatusbar=0) the bar keeps a strip right of the time label for an icon of the
    #    audio channels. The runner's sbar step copies the whole bar from the screen; the strip is the part
    #    right of the time label (IDC_PLAYERTIME 12027), inside the bar's 1 px border. The bar colour is
    #    the commonest colour of the bar; glyph pixels differ from it by more than 64 in some channel.
    function Get-AudioIconStrip {
        param([string] $Png, $Step)
        $bmp = [System.Drawing.Bitmap]::FromFile($Png)
        try {
            $x0 = $Step.rect[2] - $Step.barRect[0]; $x1 = $bmp.Width - 1
            $y0 = 2; $y1 = $bmp.Height - 2
            $counts = @{}
            for ($y = $y0; $y -lt $y1; $y++) { for ($x = 1; $x -lt $x1; $x++) { $k = $bmp.GetPixel($x, $y).ToArgb(); $counts[$k] = 1 + [int] $counts[$k] } }
            $bg = [System.Drawing.Color]::FromArgb(($counts.GetEnumerator() | Sort-Object Value | Select-Object -Last 1).Key)
            $near = 0; $ink = 0; $total = 0; $gx0 = [int]::MaxValue; $gy0 = [int]::MaxValue; $gx1 = -1; $gy1 = -1
            for ($y = $y0; $y -lt $y1; $y++) { for ($x = [math]::Max(1, $x0); $x -lt $x1; $x++) {
                $px = $bmp.GetPixel($x, $y); $total++
                $d = [math]::Max([math]::Abs($px.R - $bg.R), [math]::Max([math]::Abs($px.G - $bg.G), [math]::Abs($px.B - $bg.B)))
                if ($d -le 24) { $near++ }
                if ($d -gt 64) { $ink++; $gx0 = [math]::Min($gx0, $x); $gx1 = [math]::Max($gx1, $x); $gy0 = [math]::Min($gy0, $y); $gy1 = [math]::Max($gy1, $y) }
            } }
            [pscustomobject]@{
                Bg = '{0},{1},{2}' -f $bg.R, $bg.G, $bg.B; Width = $x1 - $x0; Height = $y1 - $y0
                Near = $(if ($total) { $near / $total } else { 0 }); Ink = $ink
                GlyphW = $(if ($ink) { $gx1 - $gx0 + 1 } else { 0 }); GlyphH = $(if ($ink) { $gy1 - $gy0 + 1 } else { 0 })
                Top = $(if ($ink) { $gy0 - $y0 } else { -1 }); Bottom = $(if ($ink) { $y1 - 1 - $gy1 } else { -1 })
                Left = $(if ($ink) { $gx0 - $x0 } else { -1 }); Right = $(if ($ink) { $x1 - 1 - $gx1 } else { -1 })
            }
        } finally { $bmp.Dispose() }
    }
    function Get-AudioIconCapture {
        # The sbar step at <At> and its crop, measured; or a problem string.
        param($Run, [string] $Name, [double] $At, [string] $When)
        $step = @($Run.controls) | Where-Object { $_.op -eq 'sbar' -and $_.at -eq $At } | Select-Object -First 1
        $png = Join-Path $OutDir "$Name-sbar-$At.png"
        if (-not $step -or -not $step.found -or -not (Test-Path $png)) { return "no status bar capture $When" }
        $s = Get-AudioIconStrip $png $step
        $s | Add-Member Dpi ([int] $step.dpi)
        $s | Add-Member Png $png
        $s | Add-Member Step $step
        $s | Add-Member Above ([string] $step.aboveBg)
        Note Gray ("      strip $When (dpi {9}): {0}x{1} on {2}, {3:P0} bar colour, {4} glyph px, glyph {5}x{6} ({7} px clear above, {8} below); toolbar above {10}" -f $s.Width, $s.Height, $s.Bg, $s.Near, $s.Ink, $s.GlyphW, $s.GlyphH, $s.Top, $s.Bottom, $s.Dpi, $s.Above)
        $s
    }
    function Test-AudioIconStrip {
        # The strip is the bar's colour with a glyph on it: room for the icon (16 px at least), mostly bar
        # colour (unfixed: the classic bitmap's black background fills two thirds of it on a light bar), and
        # glyph pixels in it (unfixed after the Options toggle: the time label still covers where it goes).
        param($S, [string] $When)
        $p = @()
        if ($S.Width -lt 16) { $p += "the strip $When is $($S.Width) px wide: no room was made for the icon" }
        if ($S.Near -lt 0.6) { $p += ("only {0:P0} of the strip $When is the bar colour ({1}): a box, not a glyph" -f $S.Near, $S.Bg) }
        if ($S.Ink -lt 15) { $p += "the strip $When holds $($S.Ink) glyph pixels: no icon" }
        $p
    }
    function Test-BlackBarUnder {
        # The status bar is black, as in every other theme and as the audio bitmaps were drawn for, under a
        # toolbar of the expected brightness (light: every channel over 200; dark: every channel under 80),
        # which shows the theme mode under test is the one in force.
        param($S, [string] $When, [bool] $Light)
        $p = @()
        if ($S.Bg -ne '0,0,0') { $p += "the status bar $When is $($S.Bg), not black" }
        $a = @($S.Above -split ',' | ForEach-Object { [int] $_ })
        $isLight = $a.Count -eq 3 -and @($a | Where-Object { $_ -le 200 }).Count -eq 0
        $isDark = $a.Count -eq 3 -and @($a | Where-Object { $_ -ge 80 }).Count -eq 0
        if ($Light -and -not $isLight) { $p += "the toolbar above the bar $When is '$($S.Above)', not light: the light theme is not in force" }
        if (-not $Light -and -not $isDark) { $p += "the toolbar above the bar $When is '$($S.Above)', not dark: the dark theme is not in force" }
        $p
    }

    # 50. Windows 11 style, light mode: the status bar stays black like every other theme's, so the
    #    audio bitmap, drawn for a black bar, sits on it with no box around it. Unfixed 2.8.3.18 makes
    #    the bar light (249,249,249) and blits the 33x21 BMP onto it, black background and all.
    if (Test-CaseSelected 'status-audio-icon-light-theme') {
        $c = Invoke-PlayerCase -Name 'status-audio-icon-light-theme' -Clip 'long.mkv' -Switches '/play' `
            -Settings @{ MPCTheme = 1; ModernThemeMode = 1; ModernThemeStyle = 2; ShowAudioFormatInStatusbar = 0 } `
            -ControlAt '4:sbar:12027' -CloseAtSec 6
        $problems = @(Get-ProcessProblem $c.Run)
        $s = Get-AudioIconCapture $c.Run 'status-audio-icon-light-theme' 4 'at 100%'
        if ($s -is [string]) { $problems += $s } else {
            $problems += Test-BlackBarUnder $s 'at 100%' $true
            $problems += Test-AudioIconStrip $s 'at 100%'
        }
        Complete-Case 'status-audio-icon-light-theme' $problems
    }

    # 51. Audio Info turned off in Options while a file is open: the strip must be laid out and drawn
    #    then, not at the next relayout. The file is opened paused (/open) so the timer text does not
    #    change and relayout the bar every second. Windows 10 style dark, whose bar is black like the
    #    classic bitmap's background, so only the layout is under test. Options opens on its User
    #    Interface page (LastUsedPage = IDD_PPAGETHEME 10038), Audio Info (IDC_CHECK12 11091) is cleared
    #    and the sheet OKed. The bar is captured, then invalidated whole (the runner's redraw step, which
    #    repaints without a relayout) and captured again: the strip must already have looked like that.
    #    Unfixed 2.8.2 relayouts before storing the setting, and the next relayout (the status text
    #    losing its audio format) invalidates only the deflated rect, so the strip keeps the time text
    #    the label left behind when it moved: "00:20' 00:20", about 200 pixels off from the repaint.
    if (Test-CaseSelected 'status-audio-icon-after-options-toggle') {
        $c = Invoke-PlayerCase -Name 'status-audio-icon-after-options-toggle' -Clip 'long.mkv' -Switches '/open' `
            -Settings @{ MPCTheme = 1; ModernThemeMode = 0; ModernThemeStyle = 1; ShowAudioFormatInStatusbar = 1; LastUsedPage = 10038 } `
            -PostCommands '2:815' -ControlAt '4:check:11091:0,5:cmd:11091:1,7:sbar:12027,7.5:redraw:12027,8.5:sbar:12027' -CloseAtSec 10
        $problems = @(Get-ProcessProblem $c.Run)
        $check = @($c.Run.controls) | Where-Object { $_.op -eq 'check' } | Select-Object -First 1
        if (-not $check -or -not $check.found -or $check.checked -ne 0) { $problems += 'the Audio Info check box was not found on the Options page, or did not clear' }
        else {
            $s = Get-AudioIconCapture $c.Run 'status-audio-icon-after-options-toggle' 7 'after the toggle'
            $r = Get-AudioIconCapture $c.Run 'status-audio-icon-after-options-toggle' 8.5 'repainted'
            foreach ($x in $s, $r) { if ($x -is [string]) { $problems += $x } }
            if ($s -isnot [string] -and $r -isnot [string]) {
                $problems += Test-AudioIconStrip $s 'after the toggle'
                # Pixel by pixel, the strip as shown against the strip repainted; the same layout both times.
                $a = [System.Drawing.Bitmap]::FromFile($s.Png); $b = [System.Drawing.Bitmap]::FromFile($r.Png)
                try {
                    $x0 = $s.Step.rect[2] - $s.Step.barRect[0]; $off = 0
                    if ($a.Width -ne $b.Width -or $a.Height -ne $b.Height -or $s.Step.rect[2] -ne $r.Step.rect[2]) { $problems += 'the bar moved between the two captures' }
                    else {
                        for ($y = 2; $y -lt $a.Height - 2; $y++) { for ($x = $x0; $x -lt $a.Width - 1; $x++) {
                            $p = $a.GetPixel($x, $y); $q = $b.GetPixel($x, $y)
                            if ([math]::Max([math]::Abs($p.R - $q.R), [math]::Max([math]::Abs($p.G - $q.G), [math]::Abs($p.B - $q.B))) -gt 64) { $off++ }
                        } }
                        Note Gray "      $off strip pixels differ from the repainted bar"
                        if ($off -gt 5) { $problems += "$off pixels of the strip differ from the bar repainted: it was not drawn when Audio Info was turned off" }
                    }
                } finally { $a.Dispose(); $b.Dispose() }
            }
        }
        Complete-Case 'status-audio-icon-after-options-toggle' $problems
    }

    # 52. A live theme change: Windows 11 style in dark mode, then Options (on its Theme page) sets the
    #    theme mode combo (IDC_COMBO1 11000, items Dark, Light, Windows, no item data) to Light and OK.
    #    The toolbar above turns light, which shows the change took; the status bar must stay black, the
    #    icon on it with no box. The capture before the change is the control: both builds draw a glyph
    #    on black there. Unfixed 2.8.3.18 turns the bar light, and the bitmap's black box shows on it.
    if (Test-CaseSelected 'status-audio-icon-follows-theme-change') {
        $c = Invoke-PlayerCase -Name 'status-audio-icon-follows-theme-change' -Clip 'long.mkv' -Switches '/play' `
            -Settings @{ MPCTheme = 1; ModernThemeMode = 0; ModernThemeStyle = 2; ShowAudioFormatInStatusbar = 0; LastUsedPage = 10038 } -PostCommands '4:815' `
            -ControlAt '3:sbar:12027,6:cbindex:11000:1,7:cmd:11000:1,9:sbar:12027' -CloseAtSec 11
        $problems = @(Get-ProcessProblem $c.Run)
        $combo = @($c.Run.controls) | Where-Object { $_.op -eq 'cbindex' } | Select-Object -First 1
        if (-not $combo -or -not $combo.found -or $combo.index -ne 1) { $problems += 'the theme mode combo was not found on the Options page' }
        else {
            $s0 = Get-AudioIconCapture $c.Run 'status-audio-icon-follows-theme-change' 3 'in dark mode'
            $s1 = Get-AudioIconCapture $c.Run 'status-audio-icon-follows-theme-change' 9 'after the change to light'
            foreach ($s in $s0, $s1) { if ($s -is [string]) { $problems += $s } }
            if ($s0 -isnot [string] -and $s1 -isnot [string]) {
                $problems += Test-BlackBarUnder $s0 'in dark mode' $false
                $problems += Test-BlackBarUnder $s1 'after the change to light' $true
                $problems += Test-AudioIconStrip $s0 'in dark mode'
                $problems += Test-AudioIconStrip $s1 'after the change to light'
            }
        }
        Complete-Case 'status-audio-icon-follows-theme-change' $problems
    }

    # 53. A live display scale change: Windows 11 style in dark mode (a black bar on every build, so the case
    #    does not turn on the #4301 bar colour), captured at 100%, after the primary monitor goes to 125%
    #    (the guests' 1024x768 offers no more) and after it comes back. The ink in the strip is the speaker
    #    and, in the modern theme, its "2ch" after it: its width and height must grow with the DPI the bar
    #    reports (at least 0.9 of the ratio; measured 31x16 -> 38x20 px for the speaker and "2ch"), keep
    #    clear of the strip's edges at both scales (nothing clipped), and return to the 100% size.
    #    Unfixed 2.8.3.18 blits the fixed 33x21 bitmap, which stays the same size.
    if (Test-CaseSelected 'status-audio-icon-follows-dpi-change') {
        $c = Invoke-PlayerCase -Name 'status-audio-icon-follows-dpi-change' -Clip 'long.mkv' -Switches '/play' `
            -Settings @{ MPCTheme = 1; ModernThemeMode = 0; ModernThemeStyle = 2; ShowAudioFormatInStatusbar = 0 } `
            -ControlAt '3:sbar:12027,4:dpi:0:125,8:sbar:12027,10:dpi:0:100,13:sbar:12027' -CloseAtSec 15
        $problems = @(Get-ProcessProblem $c.Run)
        $s0 = Get-AudioIconCapture $c.Run 'status-audio-icon-follows-dpi-change' 3 'at 100%'
        $s1 = Get-AudioIconCapture $c.Run 'status-audio-icon-follows-dpi-change' 8 'at 125%'
        $s2 = Get-AudioIconCapture $c.Run 'status-audio-icon-follows-dpi-change' 13 'back at 100%'
        foreach ($s in $s0, $s1, $s2) { if ($s -is [string]) { $problems += $s } }
        if (-not @($s0, $s1, $s2 | Where-Object { $_ -is [string] }).Count) {
            $dpiRatio = $s1.Dpi / [math]::Max(1, $s0.Dpi)
            if ($dpiRatio -lt 1.2 -or $s2.Dpi -ne $s0.Dpi) { $problems += "the bar's DPI went $($s0.Dpi) -> $($s1.Dpi) -> $($s2.Dpi): the display scale did not change and come back" }
            else {
                foreach ($x in @(@($s0, 'at 100%'), @($s1, 'at 125%'), @($s2, 'back at 100%'))) {
                    $s = $x[0]; $when = $x[1]
                    $problems += Test-AudioIconStrip $s $when
                    Note Gray ("      ink $when`: {0}x{1}, clear {2} left, {3} right, {4} above, {5} below" -f $s.GlyphW, $s.GlyphH, $s.Left, $s.Right, $s.Top, $s.Bottom)
                    if ($s.Top -lt 1 -or $s.Bottom -lt 1 -or $s.Left -lt 4 -or $s.Right -lt 1) {
                        $problems += "the icon $when touches the edge of its strip ($($s.Left) left, $($s.Right) right, $($s.Top) above, $($s.Bottom) below): clipped"
                    }
                }
                if ($s1.GlyphW / [math]::Max(1, $s0.GlyphW) -lt 0.9 * $dpiRatio) { $problems += ("the icon went from {0} to {1} px wide for a DPI change of x{2:N2}: it was not rebuilt at the new DPI" -f $s0.GlyphW, $s1.GlyphW, $dpiRatio) }
                if ($s1.GlyphH / [math]::Max(1, $s0.GlyphH) -lt 0.9 * $dpiRatio) { $problems += ("the icon went from {0} to {1} px high for a DPI change of x{2:N2}" -f $s0.GlyphH, $s1.GlyphH, $dpiRatio) }
                if ([math]::Abs($s2.GlyphW - $s0.GlyphW) -gt 1 -or [math]::Abs($s2.GlyphH - $s0.GlyphH) -gt 1) {
                    $problems += "back at 100% the icon is $($s2.GlyphW)x$($s2.GlyphH), not $($s0.GlyphW)x$($s0.GlyphH) as before the change"
                }
            }
        }
        Complete-Case 'status-audio-icon-follows-dpi-change' $problems
    }

    # 54. Leaving fullscreen on a monitor of a different DPI must give back the window it took: #4319.
    #    The window sits on the primary (100%); the fullscreen monitor is the plugged one at 200%, and
    #    FullscreenSeparateControls=0 so the frame itself moves there. Coming back, Windows sends
    #    WM_DPICHANGED with the restored rect scaled by 96/192, and the unfixed player took it: the
    #    window halved on every exit. Two round trips (posted ID_VIEW_FULLSCREEN, 830); after each, the
    #    window must be the size it was before the first. The probes while fullscreen guard the setup:
    #    a toggle that did not land on the 200% monitor proves nothing.
    if (Test-CaseSelected 'fullscreen-exit-keeps-size-across-dpi') {
        $c = Invoke-PlayerCase -Name 'fullscreen-exit-keeps-size-across-dpi' -Clip 'long.mkv' -Switches '/play' `
            -PlugModes '3840x2160@60' -PluggedScale 200 `
            -Settings @{ FullScreenMonitor = '{plugged}'; FullscreenSeparateControls = 0 } `
            -PostCommands '4:830,7:830,10:830,13:830' -ProbeAt '3,6,9,12,15' -CloseAtSec 16
        $posts = @($c.Run.posts)
        $probes = @($c.Run.probes)
        $plugged = $c.Run.plugged
        $problems = @((Get-ProcessProblem $c.Run))
        if (-not $plugged -or -not $plugged.device) { $problems += 'no second monitor was found on the guest after the plug' }
        elseif ($plugged.effectiveDpi -ne 192) { $problems += "the plugged monitor's effective DPI was $($plugged.effectiveDpi), not 192, so the case proves nothing" }
        if (@($posts | Where-Object delivered).Count -ne 4) { $problems += 'not every posted fullscreen toggle reached a window' }
        if ($probes.Count -ne 5 -or @($probes | Where-Object { $_.mainRect }).Count -ne 5) {
            $problems += 'the main window was not found at every probe'
        } elseif (-not $problems) {
            $size = { param($r) '{0}x{1}' -f ($r.right - $r.left), ($r.bottom - $r.top) }
            $before = $probes[0]
            if ($before.dpi -ne 96) { $problems += "the window started at $($before.dpi) DPI, not on the 100% primary" }
            foreach ($i in 1, 3) {
                if ($probes[$i].dpi -ne 192) { $problems += "at $($probes[$i].at) s the window was at $($probes[$i].dpi) DPI ($(& $size $probes[$i].mainRect)): fullscreen did not go to the 200% monitor, so the case proves nothing" }
            }
            foreach ($i in 2, 4) {
                $r = $probes[$i].mainRect; $b = $before.mainRect
                if ([math]::Abs(($r.right - $r.left) - ($b.right - $b.left)) -gt 2 -or [math]::Abs(($r.bottom - $r.top) - ($b.bottom - $b.top)) -gt 2) {
                    $problems += "after leaving fullscreen ($($probes[$i].at) s) the window was $(& $size $r) at $($probes[$i].dpi) DPI, not the $(& $size $b) it was before"
                }
            }
        }
        Complete-Case 'fullscreen-exit-keeps-size-across-dpi' $problems
    }

    # 55. A DSM file with two bytes after its last packet plays to the end and exits. The DSM splitter's Sync()
    #    returned false without moving when fewer than three bytes were left, and DemuxLoop, which treats false as
    #    "keep scanning", spun on it at full CPU: no end of stream, so /close never came (unfixed a19e22c0a6).
    if (Test-CaseSelected 'dsm-trailing-bytes-plays-to-end') {
        $c = Invoke-PlayerCase -Name 'dsm-trailing-bytes-plays-to-end' -Clip 'tail.dsm'
        Complete-Case 'dsm-trailing-bytes-plays-to-end' @(
            (Get-ProcessProblem $c.Run),
            (Test-Audio $c.Wav $clips.clips.'tail.dsm'.audio[0].tones $seconds)
        )
    }

    # 56. The same file started at 3.95 s, after the last packet's start: tail.dsm has no sync point table, so the
    #    seek scans with FindSyncPoint, whose second pass reaches the end of the file without finding a later
    #    packet and looped on the same Sync() before playback could start. Only the exit is asserted: what plays
    #    is the last packet's 100 ms, too short to measure.
    if (Test-CaseSelected 'dsm-trailing-bytes-seek-near-end') {
        $c = Invoke-PlayerCase -Name 'dsm-trailing-bytes-seek-near-end' -Clip 'tail.dsm' -Switches '/play /close /start 3950'
        Complete-Case 'dsm-trailing-bytes-seek-near-end' @((Get-ProcessProblem $c.Run))
    }

    # 57. Shift subtitle after a track change. Paused on subshift.mkv's SRT track, "Next subtitle" leaves
    #    m_nCurSubtitle on a cue; switching to track 2, which libass renders and the Subresync bar cannot edit,
    #    empties the bar, and the shift used that index anyway: ShiftSubtitle read past the empty list and
    #    SaveSubtitle called through a null m_pSubStream (unfixed d74fa713a8: 0xC0000005 at the first shift).
    #    Posted: pause, ID_GOTO_NEXT_SUB, ID_STREAM_SUB_NEXT, ID_SUBRESYNC_SHIFT_UP twice. The player must
    #    still be there for the close at 10 s, and exit 0.
    if (Test-CaseSelected 'subtitle-shift-after-track-change') {
        $c = Invoke-PlayerCase -Name 'subtitle-shift-after-track-change' -Clip 'subshift.mkv' -Switches '/play' `
            -Settings @{ RenderSSAUsingLibass = 1; AfterPlayback = 0 } -PostCommands '3:888,4:32781,5:954,6:32783,7:32783' -CloseAtSec 10
        $posts = @($c.Run.posts)
        $problems = @((Get-ProcessProblem $c.Run))
        if ($posts.Count -lt 5 -or @($posts | Where-Object { -not $_.delivered }).Count) { $problems += 'not every posted command reached the player' }
        Complete-Case 'subtitle-shift-after-track-change' $problems
    }

    # 58. Text from the media reaches the web pages as text: ledger 28. markup.mkv's segment title and audio
    #    track name are both <img src=x onerror=alert(1)>. With TitleBarTextTitle=1 the window title, which
    #    /status.html reports and javascript.js used to write with innerHTML, is that tag; the status answer
    #    must carry it, or the case proves nothing. /variables.html puts the audio track's name in its
    #    audiotrack paragraph, and that must arrive escaped (unfixed, before #4334: the raw tag). The script
    #    side, the player page's title cell, needs a browser and is not checked here.
    if (Test-CaseSelected 'web-pages-escape-media-text') {
        $c = Invoke-PlayerCase -Name 'web-pages-escape-media-text' -Clip 'markup.mkv' -Settings ($web + @{ TitleBarTextTitle = 1 }) `
            -HttpAt '2.5|GET|/status.html|', '2.6|GET|/variables.html|'
        $answers = @($c.Run.http)
        $problems = @((Get-ProcessProblem $c.Run))
        if ($answers.Count -lt 2 -or $answers[0].status -ne 200 -or $answers[1].status -ne 200) {
            $problems += "the web requests got status $(($answers | ForEach-Object { $_.status }) -join ', '), expected 200, 200"
        } else {
            if ($answers[0].bodyText -notmatch [regex]::Escape('OnStatus("<img src=x onerror=alert(1)>"')) {
                $problems += "/status.html does not carry the media title: $($answers[0].bodyText)"
            }
            $line = @($answers[1].bodyText -split "`n" | Where-Object { $_ -match 'id="audiotrack"' })[0]
            if (-not $line) { $problems += '/variables.html has no audiotrack paragraph' }
            elseif ($line -match '<img') { $problems += "/variables.html writes the track name as markup: $($line.Trim())" }
            elseif ($line -notmatch [regex]::Escape('&lt;img src=x onerror=alert(1)&gt;')) { $problems += "/variables.html does not show the track name: $($line.Trim())" }
        }
        Complete-Case 'web-pages-escape-media-text' $problems
    }

    # 59. An m3u that lists itself plays its clip once and stops: #4350 (patch789).
    #    ParseM3UPlayList opened a nested .m3u/.m3u8 entry with no check against the playlists it was already
    #    inside, so m3u\self.m3u, which lists clip.mkv and then itself (as "self.m3u" and as "..\m3u\SELF.m3u"),
    #    recursed until the stack overflowed. The fix skips an entry naming a playlist already being parsed,
    #    compared canonicalized and case-insensitively. One capture, stereo.mkv's, and /close exits 0.
    if (Test-CaseSelected 'm3u-lists-itself') {
        $c = Invoke-PlayerCase -Name 'm3u-lists-itself' -Clip 'm3u\self.m3u'
        $problems = @((Get-ProcessProblem $c.Run))
        if ($c.Wavs.Count -ne 1) { $problems += "$($c.Wavs.Count) audio stream(s) reached the endpoint, expected 1 (the clip, once)" }
        else { $problems += (Test-Audio $c.Wavs[0] $stereo.audio[0].tones $seconds) }
        Complete-Case 'm3u-lists-itself' $problems
    }

    # 60. The same through two playlists: m3u\a.m3u lists a.mkv and b.m3u, which lists b.mkv and a.m3u again.
    #    The playlist is a.mkv then b.mkv, each heard once (LoopMode=1 plays the next entry, LoopNum=1 stops
    #    after one pass); unfixed, a and b open each other until the stack overflows.
    if (Test-CaseSelected 'm3u-lists-itself-through-another') {
        $c = Invoke-PlayerCase -Name 'm3u-lists-itself-through-another' -Clip 'm3u\a.m3u' -Settings @{ LoopMode = 1; LoopNum = 1 }
        $second = @($clips.clips.'twotracks.mkv'.audio | Where-Object default)[0]     # m3u\b.mkv is a copy of twotracks.mkv
        $problems = @((Get-ProcessProblem $c.Run))
        if ($c.Wavs.Count -ne 2) { $problems += "$($c.Wavs.Count) audio stream(s) reached the endpoint, expected 2 (a.mkv, then b.mkv)" }
        else {
            $problems += (Test-Audio $c.Wavs[0] $stereo.audio[0].tones $seconds 1.0)
            $problems += (Test-Audio $c.Wavs[1] $second.tones $seconds 1.0)
        }
        Complete-Case 'm3u-lists-itself-through-another' $problems
    }

    # 61-63. PauseWhenMinimized (Advanced, patch789): CMainFrame::OnSize pauses a playing file that has video
    #    when the window is minimized, and resumes it on restore unless something played, paused or stopped
    #    in between. steps.mkv (video, and a tone stepping 300..1200 Hz every 2 s) says by its pitch where
    #    playback is, so the captures tell a pause (the tone picks up where it stopped) from a mute (it jumps
    #    ahead). Minimize and restore are WM_SYSCOMMAND SC_MINIMIZE (61472) and SC_RESTORE (61728) posted to the
    #    frame: not pointer input, so posting is the real path; the probes check the window really was iconic.
    #    The player starts sounding about 1 s after launch, so with a close at 11 s an uninterrupted run sounds
    #    for about 10 s and a 4 s pause takes that to about 6.

    # Seconds of sound across a case's captures (0.25 s windows of Get-ToneTimeline with a tone in them) and
    # the last tone heard.
    function Get-SoundSummary {
        param([string[]] $Wavs)
        $windows = 0; $last = 0
        foreach ($w in $Wavs) {
            foreach ($t in @(& (Join-Path $PSScriptRoot 'Get-ToneTimeline.ps1') -Wav $w | Where-Object { $_.hz -gt 0 })) { $windows++; $last = $t.hz }
        }
        [pscustomobject]@{ Seconds = $windows * 0.25; LastHz = $last }
    }

    function Get-IconicProblems {
        param($Run, [hashtable] $Want)   # probe time -> whether the frame must be iconic then
        $probes = @($(if ($Run.PSObject.Properties['probes']) { $Run.probes }))
        foreach ($at in $Want.Keys) {
            $p = @($probes | Where-Object { [double]$_.at -eq $at })[0]
            if (-not $p -or $null -eq $p.iconic) { "no probe of the frame at $at s" }
            elseif ([bool]$p.iconic -ne $Want[$at]) { "at $at s the frame was $(if ($p.iconic) { 'minimized' } else { 'not minimized' }), expected $(if ($Want[$at]) { 'minimized' } else { 'restored' })" }
        }
        $posts = @($(if ($Run.PSObject.Properties['posts']) { $Run.posts }))
        if (-not $posts -or @($posts | Where-Object { -not $_.delivered }).Count) { 'not every posted message reached the frame' }
    }

    # 61. Minimized at 3 s, restored at 7: about 4 s of the run is silent and the tone resumes where it stopped.
    #    Unfixed (no such setting) the audio plays straight through, about 10 s.
    if (Test-CaseSelected 'pause-when-minimized') {
        $c = Invoke-PlayerCase -Name 'pause-when-minimized' -Clip 'steps.mkv' -Switches '/play' -Settings @{ PauseWhenMinimized = 1 } `
            -PostCommands '3:msg:274:61472,7:msg:274:61728' -ProbeAt '4,8' -CloseAtSec 11
        $s = Get-SoundSummary $c.Wavs
        Note Gray "pause-when-minimized: $($s.Seconds) s of sound in $($c.Wavs.Count) capture(s), last tone $($s.LastHz) Hz"
        $problems = @((Get-ProcessProblem $c.Run)) + @(Get-IconicProblems $c.Run @{ 4.0 = $true; 8.0 = $false })
        if ($s.Seconds -gt 8.0) { $problems += "$($s.Seconds) s of sound: the minimize did not pause (an uninterrupted run sounds about 10 s, a paused one about 6)" }
        elseif ($s.Seconds -lt 4.0) { $problems += "$($s.Seconds) s of sound: playback did not resume after the restore (about 6 s expected)" }
        # steps.mkv's segment k (300 + 100k Hz) starts at 2k s: S seconds played end in segment floor(S/2), so a
        # later tone means the position ran on while silent, a mute rather than a pause.
        elseif ((($s.LastHz - 300) / 100) -gt ([math]::Floor($s.Seconds / 2) + 1)) { $problems += "the last tone is $($s.LastHz) Hz after $($s.Seconds) s of sound: the position ran on while silent" }
        Complete-Case 'pause-when-minimized' $problems
    }

    # 62. The user's own pause wins: minimized at 3 s (paused by the setting), played at 4 (ID_PLAY_PLAY 887),
    #    paused at 6 (ID_PLAY_PAUSE 888), restored at 7. The user's play cleared the minimize's claim on the pause,
    #    so the restore must not resume it: about 2 + 2 s of sound. Resumed, it would be about 4 s more.
    if (Test-CaseSelected 'pause-when-minimized-user-pause-wins') {
        $c = Invoke-PlayerCase -Name 'pause-when-minimized-user-pause-wins' -Clip 'steps.mkv' -Switches '/play' -Settings @{ PauseWhenMinimized = 1 } `
            -PostCommands '3:msg:274:61472,4:887,6:888,7:msg:274:61728' -ProbeAt '3.5,8' -CloseAtSec 11
        $s = Get-SoundSummary $c.Wavs
        Note Gray "pause-when-minimized-user-pause-wins: $($s.Seconds) s of sound in $($c.Wavs.Count) capture(s), last tone $($s.LastHz) Hz"
        $problems = @((Get-ProcessProblem $c.Run)) + @(Get-IconicProblems $c.Run @{ 3.5 = $true; 8.0 = $false })
        if ($s.Seconds -gt 5.5) { $problems += "$($s.Seconds) s of sound: the restore resumed what the user had paused (about 4 s expected)" }
        elseif ($s.Seconds -lt 3.0) { $problems += "$($s.Seconds) s of sound: the play posted while minimized did not sound (about 4 s expected)" }
        Complete-Case 'pause-when-minimized-user-pause-wins' $problems
    }

    # 63. The control: with the setting off (the default) a minimize does not interrupt playback, about 10 s.
    if (Test-CaseSelected 'pause-when-minimized-off') {
        $c = Invoke-PlayerCase -Name 'pause-when-minimized-off' -Clip 'steps.mkv' -Switches '/play' `
            -PostCommands '3:msg:274:61472,7:msg:274:61728' -ProbeAt '4,8' -CloseAtSec 11
        $s = Get-SoundSummary $c.Wavs
        Note Gray "pause-when-minimized-off: $($s.Seconds) s of sound in $($c.Wavs.Count) capture(s), last tone $($s.LastHz) Hz"
        $problems = @((Get-ProcessProblem $c.Run)) + @(Get-IconicProblems $c.Run @{ 4.0 = $true; 8.0 = $false })
        if ($s.Seconds -lt 8.5) { $problems += "$($s.Seconds) s of sound with the setting off: the minimize interrupted playback (about 10 s expected)" }
        Complete-Case 'pause-when-minimized-off' $problems
    }

    # 64. Only the four fps items of Play > Playback rate set a rate from the video's fps: ledger 19 (patch819).
    #    OnPlayChangeRate tested nID >= ID_PLAY_PLAYBACKRATE_FPS23 || nID <= ID_PLAY_PLAYBACKRATE_FPS59, true for
    #    every id, so any id in the rate range that is not a standard rate (5015, which no menu item uses) fell
    #    through to the fps branch and set 25 fps. On EVR-CP (m_pCAP, and a GetFPS of 24 for flat_sdr.mkv) the
    #    posted FPS25 item (5021) at 5 s must give 25/24, the control that the fps path works and GetFPS is known
    #    by then; 1.00x (5005) puts it back, and the unused 5015 at 8 s must leave it at 1 (unfixed develop
    #    98ce8e37f3: 25/24 again). LastGPUCheck keeps the first-run GPU check from swapping EVR-CP for MPCVR. The
    #    update handler's half of the fix, the fps items disabled without m_pCAP, needs the menu and is not here.
    if (Test-CaseSelected 'fps-rate-ignores-unused-ids') {
        $c = Invoke-PlayerCase -Name 'fps-rate-ignores-unused-ids' -Clip 'flat_sdr.mkv' -Switches '/play' `
            -Settings ($web + @{ DSVidRen = 11; LastGPUCheck = 500000 }) -IniSections $rendererLav `
            -PostCommands '5:5021,7:5005,8:5015' -HttpAt '6|GET|/status.json|', '9|GET|/status.json|' -CloseAtSec 11
        $answers = @($c.Run.http)
        $problems = @((Get-ProcessProblem $c.Run))
        $want = @(@{ rate = 25.0 / 24.0; what = 'after the FPS25 item (5021)' }, @{ rate = 1.0; what = 'after 1.00x and then the unused id 5015' })
        for ($i = 0; $i -lt 2; $i++) {
            $status = $null
            if ($answers.Count -gt $i -and $answers[$i].status -eq 200) { try { $status = $answers[$i].bodyText | ConvertFrom-Json } catch { } }
            if (-not $status) { $problems += "the status request $($want[$i].what) got no JSON (status $(if ($answers.Count -gt $i) { $answers[$i].status } else { 'none' }))"; continue }
            Note Gray "      rate $($want[$i].what): $($status.rate)"
            if ([math]::Abs([double] $status.rate - $want[$i].rate) -gt 0.001) { $problems += "the rate $($want[$i].what) is $($status.rate), expected $([math]::Round($want[$i].rate, 5))" }
        }
        Complete-Case 'fps-rate-ignores-unused-ids' $problems
    }

    # 65. Favorites: the first file favorite plays from its menu id, and quick add records the playing file.
    #    Written for the move of the favorites and recent files code into CFavoritesRecent (patch828), which
    #    routes these commands through CMainFrame::OnCmdMsg. The profile holds one favorite, third.mkv with a
    #    start of 1 s (10000000 in REFERENCE_TIME) under the name fav-third. ID_FAVORITES_FILE_START (2800) at
    #    1.5 s replaces stereo.mkv with it: a second capture with third.mkv's 1600 Hz, about 3 s long because it
    #    starts at 1 s. ID_FAVORITES_QUICKADDFAVORITE (975) at 4 s adds what is playing as Name1; its start is
    #    the current position, so it cannot match Name0 and be dropped as a duplicate.
    if (Test-CaseSelected 'favorites-play-and-quick-add') {
        $c = Invoke-PlayerCase -Name 'favorites-play-and-quick-add' -Clip 'stereo.mkv' -Switches '/play' `
            -IniSections @{ 'Favorites\Files' = @{ Name0 = 'fav-third;10000000;0;C:\mpc-test\media\third.mkv' } } `
            -PostCommands '1.5:2800,4:975' -CloseAtSec 8
        $problems = @((Get-ProcessProblem $c.Run))
        if ($c.Wavs.Count -ne 2) { $problems += "$($c.Wavs.Count) audio stream(s) reached the endpoint, expected 2 (stereo.mkv, then the favorite)" }
        else { $problems += (Test-Audio $c.Wavs[1] $clips.clips.'third.mkv'.audio[0].tones ($seconds - 1) 1.0) }
        $added = Get-IniValue $c.Ini 'Favorites\Files' 'Name1'
        Note Gray "      quick add wrote Name1=$added"
        if ($null -eq $c.Ini) { $problems += 'no mpc-hc64.ini came back from the guest' }
        elseif (-not $added) { $problems += 'quick add left no second entry in [Favorites\Files]' }
        elseif ($added -notlike '*;C:\mpc-test\media\third.mkv') { $problems += "quick add wrote '$added', expected an entry for third.mkv" }
        Complete-Case 'favorites-play-and-quick-add' $problems
    }

    # 66. Recent files: the first recent file entry (ID_RECENT_FILE_START, 34000) reopens what was opened last,
    #    through OnRecentFile and OpenRecentFileEntry (also moved in patch828). With the history on, stereo.mkv
    #    is that entry once it has opened; the command at 2 s replaces the current item and reopens it, so a
    #    second capture of the whole clip follows the first.
    if (Test-CaseSelected 'recent-file-reopens') {
        $c = Invoke-PlayerCase -Name 'recent-file-reopens' -Clip 'stereo.mkv' -Switches '/play' -Settings @{ KeepHistory = 1 } `
            -PostCommands '2:34000' -CloseAtSec 9
        $problems = @((Get-ProcessProblem $c.Run))
        if ($c.Wavs.Count -ne 2) { $problems += "$($c.Wavs.Count) audio stream(s) reached the endpoint, expected 2 (stereo.mkv, then its reopen from the recent files)" }
        else { $problems += (Test-Audio $c.Wavs[1] $clips.clips.'stereo.mkv'.audio[0].tones $seconds 1.0) }
        Complete-Case 'recent-file-reopens' $problems
    }

    # 67. The information bar shown while paused has the current chapter: #4385. The bar refreshes its lines
    #    from TIMER_STATS only while it is visible, and pause kills that timer, so a bar hidden while playback
    #    crossed a chapter mark showed the chapter it had at open until playback resumed. chapters.mkv has
    #    marks at 4 and 8 s. The bar starts hidden (ControlState without CS_INFOBAR), the clip is paused at
    #    7 s, the View > Information command shows the bar at 8 s, and at 9.5 s its Chapter line must name
    #    the chapter of the paused position, read from the time label rather than assumed, since a guest
    #    can start playback late. A position before the first mark proves nothing and fails the case.
    if (Test-CaseSelected 'info-bar-chapter-after-hidden-pause') {
        $c = Invoke-PlayerCase -Name 'info-bar-chapter-after-hidden-pause' -Clip 'chapters.mkv' -Switches '/play' `
            -Settings @{ ControlState = 19 } -PostCommands '7:888,8:820' -ControlAt '9.5:ibar:10020,9.6:fprobe:12027' -CloseAtSec 11
        $problems = @((Get-ProcessProblem $c.Run))
        $bar = @($c.Run.controls) | Where-Object { $_.op -eq 'ibar' } | Select-Object -First 1
        $time = @($c.Run.controls) | Where-Object { $_.op -eq 'fprobe' } | Select-Object -First 1
        if (-not $bar -or -not $bar.found) { $problems += 'the information bar was not found visible after View > Information' }
        elseif (-not $time -or -not $time.found -or $time.text -notmatch '^(?:(\d+):)?(\d+):(\d+)') { $problems += "the time label was not read (text '$($time.text)')" }
        else {
            $pos = 3600 * [int] ('0' + $Matches[1]) + 60 * [int] $Matches[2] + [int] $Matches[3]
            $chapter = @($bar.lines) | Where-Object { $_.label -eq 'Chapter' } | Select-Object -First 1
            Note Gray "      paused at '$($time.text)'; Chapter '$($chapter.info)'"
            $want = @('one (1/3)', 'two (2/3)', 'three (3/3)')[[math]::Min(2, [math]::Floor($pos / 4))]
            if ($pos -lt 4 -or $pos % 4 -eq 0) { $problems += "paused at $pos s, which is not past a chapter mark (or is on one), so the case proves nothing" }
            elseif (-not $chapter) { $problems += 'the information bar has no Chapter line' }
            elseif ($chapter.info -ne $want) { $problems += "the Chapter line says '$($chapter.info)' at $pos s, expected '$want'" }
        }
        Complete-Case 'info-bar-chapter-after-hidden-pause' $problems
    }

    # 68. The same for a DVD (#4385): the DVD lines (Location, Video, Audio) are also set only by TIMER_STATS
    #    while the bar is visible, so a bar hidden since the open came back showing "-" for all three. The
    #    sample DVD's first play goes straight into the title. Plain EVR (DSVidRen=10): before patch841 the
    #    default EVR-CP deadlocked opening this DVD (case 69), every time on win10-parity-2 and in about half
    #    the opens on the host. MPCVR (DSVidRen=14) also plays it on the guest, with the same fail/pass, but
    #    needs the MPCVR folder a source build lacks. Next chapter at 4 s and pause at 6 s with the
    #    bar hidden, View > Information at 7 s, and at 8.5 s the Location line must name chapter 2 of 3.
    if (Test-CaseSelected 'info-bar-dvd-after-hidden-pause') {
        if (-not $haveDvd) {
            $skipped++
            Note Yellow "skipped info-bar-dvd-after-hidden-pause: no VIDEO_TS under -SampleDvd ($SampleDvd)"
        } else {
            $c = Invoke-PlayerCase -Name 'info-bar-dvd-after-hidden-pause' -Clip 'dvd\VIDEO_TS\VIDEO_TS.IFO' -Switches '/play' `
                -Settings @{ ControlState = 19; RememberDVDPos = 0; DSVidRen = 10 } -PostCommands '4:922,6:888,7:820' -ControlAt '8.5:ibar:10020' -CloseAtSec 10
            $problems = @((Get-ProcessProblem $c.Run))
            $bar = @($c.Run.controls) | Where-Object { $_.op -eq 'ibar' } | Select-Object -First 1
            if (-not $bar -or -not $bar.found) { $problems += 'the information bar was not found visible after View > Information' }
            else {
                $location = @($bar.lines) | Where-Object { $_.label -eq 'Location' } | Select-Object -First 1
                Note Gray "      Location '$($location.info)'"
                if (-not $location) { $problems += 'the information bar has no Location line: not playing the DVD?' }
                elseif ($location.info -notmatch 'Chapter: 02/03') { $problems += "the Location line says '$($location.info)', expected chapter 02/03 after one Next chapter" }
            }
            Complete-Case 'info-bar-dvd-after-hidden-pause' $problems
        }
    }

    # 69. EVR-CP opens a DVD without deadlocking (patch841). The DVD's in-band format changes reach the
    #    presenter's ProcessMessage(INVALIDATEMEDIATYPE) with the EVR's filter lock held, and it waits for the
    #    render thread to renegotiate; the render thread was reading the input pin for HLG, which takes that
    #    same lock, and the UI thread then blocked on it in GetState. The player sat at "Opening..." on a
    #    frozen frame, deaf to WM_CLOSE: every time on win10-parity-2, about half the opens on the host. A
    #    close at 8 s must end the player. EVR Sync had the same pin check but never hung on this disc, here
    #    or on the host, so it has no case.
    if (Test-CaseSelected 'dvd-opens-evr-cp') {
        if (-not $haveDvd) {
            $skipped++
            Note Yellow "skipped dvd-opens-evr-cp: no VIDEO_TS under -SampleDvd ($SampleDvd)"
        } else {
            $c = Invoke-PlayerCase -Name 'dvd-opens-evr-cp' -Clip 'dvd\VIDEO_TS\VIDEO_TS.IFO' -Switches '/play' `
                -Settings @{ RememberDVDPos = 0; DSVidRen = 11 } -CloseAtSec 8
            Complete-Case 'dvd-opens-evr-cp' @((Get-ProcessProblem $c.Run))
        }
    }

    # 70-72. libass with a subtitle buffer (SPCSize2=10, the render thread of CSubPicQueue). Until patch865
    #    GetRenderersSettings forced the buffer off whenever libass was on, so on a player before it these run
    #    without the thread and pass all the same: they are here to catch the thread breaking libass, not as
    #    the proof of that change, which is unit\test_SubPicQueue.cpp. Asserted: the band of the expected track
    #    is in the frame, for an embedded track, for a file beside the clip, and after a seek back at 1.5 s
    #    (ID_PLAY_SEEKBACKWARDMED, which invalidates what the thread rendered ahead), and the player exits 0.
    $libassBuffered = @{ RenderSSAUsingLibass = 1; RenderSRTUsingLibass = 1; SPCSize2 = 10 }
    if (Test-CaseSelected 'libass-buffered-embedded-track') {
        $subs = $clips.clips.'subs.mkv'
        $defaultSub = @($subs.subtitles | Where-Object default)[0]
        $c = Invoke-PlayerCase -Name 'libass-buffered-embedded-track' -Clip 'subs.mkv' -Switches '/play /close /fullscreen /monitor 2' `
            -PlugModes '1920x1080@60' -CaptureAtSec 2.5 -Settings $libassBuffered
        Complete-Case 'libass-buffered-embedded-track' @(
            (Get-ProcessProblem $c.Run),
            (Test-Picture $c.Png $subs.picture),
            (Test-Band $c.Png $defaultSub.band)
        )
    }
    if (Test-CaseSelected 'libass-buffered-external-file') {
        $ext = $clips.clips.'ext.mkv'
        $c = Invoke-PlayerCase -Name 'libass-buffered-external-file' -Clip 'ext.mkv' -Switches '/play /close /fullscreen /monitor 2' `
            -PlugModes '1920x1080@60' -CaptureAtSec 2.5 -Settings $libassBuffered
        Complete-Case 'libass-buffered-external-file' @(
            (Get-ProcessProblem $c.Run),
            (Test-Picture $c.Png $ext.picture),
            (Test-Band $c.Png $ext.sidecar.band)
        )
    }
    if (Test-CaseSelected 'libass-buffered-after-seek') {
        $subs = $clips.clips.'subs.mkv'
        $defaultSub = @($subs.subtitles | Where-Object default)[0]
        $c = Invoke-PlayerCase -Name 'libass-buffered-after-seek' -Clip 'subs.mkv' -Switches '/play /close /fullscreen /monitor 2' `
            -PlugModes '1920x1080@60' -PostCommands '1.5:901' -CaptureAtSec 2.5 -Settings $libassBuffered
        $problems = @((Get-ProcessProblem $c.Run), (Test-Band $c.Png $defaultSub.band))
        if (@($c.Run.posts | Where-Object { -not $_.delivered }).Count) { $problems += 'the seek did not reach the player' }
        Complete-Case 'libass-buffered-after-seek' $problems
    }

    # 73. A resizable dialog that names no template and sets its anchors in OnInitDialog follows a display
    #    scale change (patch869). Pan&Scan presets (the "Edit..." item after the five default presets, 4105)
    #    is a CDpiAwareResizableDialog that overrides neither GetDialogTemplateID nor SetupAnchors. On a DPI
    #    change the base class removed every anchor and could lay nothing out again without a template, so
    #    its controls kept their 100% size and nothing moved when the dialog was resized after it. Opened at
    #    100%, the primary goes live to 125% (as in modeless-dialog-follows-dpi-change), then the dialog grows
    #    by 80 px each way. Its OK button (IDOK 1, anchored bottom right) and preset list (IDC_LIST1 11160,
    #    anchored top left to bottom right) are measured at each step. Asserted: OK laid out again at the new
    #    DPI, by the rule case 47 uses, and inside the dialog; after the resize OK keeps its distance from the
    #    dialog's bottom-right corner (2 px) and the list grows by at least 70 px each way.
    if (Test-CaseSelected 'templateless-dialog-follows-dpi-change') {
        $c = Invoke-PlayerCase -Name 'templateless-dialog-follows-dpi-change' -Clip 'long.mkv' -Switches '/play' -PostCommands '2:4105' `
            -ControlAt '3:probe:1,3.2:probe:11160,4:dpi:0:125,8:probe:1,8.2:probe:11160,9:size:1:80,10:probe:1,10.2:probe:11160,11:cmd:1:2,12:dpi:0:100' -CloseAtSec 14
        $problems = @(Get-ProcessProblem $c.Run)
        $steps = @($c.Run.controls)
        $dpiStep = $steps | Where-Object { $_.op -eq 'dpi' -and $_.percent -eq 125 } | Select-Object -First 1
        $scale = if ($dpiStep -and $dpiStep.effectiveDpi) { $dpiStep.effectiveDpi / 96 } else { 0 }
        if ([math]::Abs($scale - 1.25) -gt 0.01) { $problems += "the display scale did not change to 125% (effective DPI $(if ($dpiStep) { $dpiStep.effectiveDpi } else { 'unread' })), so the case proves nothing" }
        $probeAt = { param([int] $Ctrl, [double] $From, [double] $To) $steps | Where-Object { $_.op -eq 'probe' -and $_.ctrl -eq $Ctrl -and $_.at -ge $From -and $_.at -lt $To -and $_.found } | Select-Object -First 1 }
        $ok0 = & $probeAt 1 0 4; $ok1 = & $probeAt 1 5 9; $ok2 = & $probeAt 1 9.5 11
        $list1 = & $probeAt 11160 5 9; $list2 = & $probeAt 11160 9.5 11
        if (-not $ok0 -or -not $ok1 -or -not $ok2 -or -not $list1 -or -not $list2) {
            $problems += 'Pan&Scan presets, its OK button or its preset list was not found at every step'
        } else {
            $w = { param($r) $r[2] - $r[0] }; $h = { param($r) $r[3] - $r[1] }
            Note Gray ("      dialog {0}x{1} -> {2}x{3} -> {4}x{5}, OK {6}x{7} -> {8}x{9}, list {10}x{11} -> {12}x{13}" -f `
                (& $w $ok0.dialogRect), (& $h $ok0.dialogRect), (& $w $ok1.dialogRect), (& $h $ok1.dialogRect), (& $w $ok2.dialogRect), (& $h $ok2.dialogRect),
                (& $w $ok0.rect), (& $h $ok0.rect), (& $w $ok1.rect), (& $h $ok1.rect), (& $w $list1.rect), (& $h $list1.rect), (& $w $list2.rect), (& $h $list2.rect))
            $hRatio = (& $h $ok1.rect) / (& $h $ok0.rect); $wRatio = (& $w $ok1.rect) / (& $w $ok0.rect)
            if ($scale -gt 1 -and ($hRatio -lt 1 + ($scale - 1) / 2 -or $wRatio -lt 1 + ($scale - 1) / 5)) { $problems += ("the OK button changed x{0:N2} wide, x{1:N2} tall for a 100%->{2:N0}% change: the controls were not laid out again at the new DPI" -f $wRatio, $hRatio, ($scale * 100)) }
            $d = $ok1.dialogRect; $r = $ok1.rect
            if ($r[2] -gt $d[2] -or $r[3] -gt $d[3]) { $problems += "after the change the OK button ($($r -join ',')) reaches outside the dialog ($($d -join ','))" }
            $gap1 = @(($ok1.dialogRect[2] - $ok1.rect[2]), ($ok1.dialogRect[3] - $ok1.rect[3]))
            $gap2 = @(($ok2.dialogRect[2] - $ok2.rect[2]), ($ok2.dialogRect[3] - $ok2.rect[3]))
            if ((& $w $ok2.dialogRect) - (& $w $ok1.dialogRect) -lt 70) { $problems += 'the dialog did not grow when resized, so the anchors were not exercised' }
            elseif ([math]::Abs($gap2[0] - $gap1[0]) -gt 2 -or [math]::Abs($gap2[1] - $gap1[1]) -gt 2) { $problems += "after the resize the OK button is $($gap2 -join ',') px from the dialog's bottom-right corner, $($gap1 -join ',') before: it lost its anchor" }
            elseif ((& $w $list2.rect) - (& $w $list1.rect) -lt 70 -or (& $h $list2.rect) - (& $h $list1.rect) -lt 70) { $problems += ("the preset list went from {0}x{1} to {2}x{3} for an 80 px resize: it lost its anchor" -f (& $w $list1.rect), (& $h $list1.rect), (& $w $list2.rect), (& $h $list2.rect)) }
        }
        Complete-Case 'templateless-dialog-follows-dpi-change' $problems
    }

    # 74. The Properties sheet follows a display scale change (patch869). It is a CResizableSheet whose pages anchor
    #    every control: Windows scaled the fonts on a DPI change, and the next layout put every control back at
    #    its old pixel size, so the sheet's Close button and the Details page's fields kept their 100% size around
    #    125% text. Opened (File > Properties, 814) at 100%, the primary goes live to 125%, then the sheet grows
    #    by 80 px each way. Close (IDOK 1, anchored bottom right) and the Details page's Type field (IDC_EDIT2
    #    11063, anchored top left) are measured. Asserted: both laid out again at the new DPI, by the rule case 47
    #    uses, and Close inside the sheet; after the resize Close keeps its distance from the sheet's bottom-right
    #    corner (2 px).
    if (Test-CaseSelected 'property-sheet-follows-dpi-change') {
        $c = Invoke-PlayerCase -Name 'property-sheet-follows-dpi-change' -Clip 'long.mkv' -Switches '/play' -PostCommands '2:814' `
            -ControlAt '3:probe:1,3.2:probe:11063,4:dpi:0:125,8:probe:1,8.2:probe:11063,9:size:1:80,10:probe:1,11:cmd:1:1,12:dpi:0:100' -CloseAtSec 14
        $problems = @(Get-ProcessProblem $c.Run)
        $steps = @($c.Run.controls)
        $dpiStep = $steps | Where-Object { $_.op -eq 'dpi' -and $_.percent -eq 125 } | Select-Object -First 1
        $scale = if ($dpiStep -and $dpiStep.effectiveDpi) { $dpiStep.effectiveDpi / 96 } else { 0 }
        if ([math]::Abs($scale - 1.25) -gt 0.01) { $problems += "the display scale did not change to 125% (effective DPI $(if ($dpiStep) { $dpiStep.effectiveDpi } else { 'unread' })), so the case proves nothing" }
        $probeAt = { param([int] $Ctrl, [double] $From, [double] $To) $steps | Where-Object { $_.op -eq 'probe' -and $_.ctrl -eq $Ctrl -and $_.at -ge $From -and $_.at -lt $To -and $_.found } | Select-Object -First 1 }
        $ok0 = & $probeAt 1 0 4; $ok1 = & $probeAt 1 5 9; $ok2 = & $probeAt 1 9.5 11
        $type0 = & $probeAt 11063 0 4; $type1 = & $probeAt 11063 5 9
        if (-not $ok0 -or -not $ok1 -or -not $ok2 -or -not $type0 -or -not $type1) {
            $problems += 'Properties, its Close button or the Details page Type field was not found at every step'
        } else {
            $w = { param($r) $r[2] - $r[0] }; $h = { param($r) $r[3] - $r[1] }
            Note Gray ("      sheet {0}x{1} -> {2}x{3} -> {4}x{5}, Close {6}x{7} -> {8}x{9}, Type field {10}x{11} -> {12}x{13}" -f `
                (& $w $ok0.dialogRect), (& $h $ok0.dialogRect), (& $w $ok1.dialogRect), (& $h $ok1.dialogRect), (& $w $ok2.dialogRect), (& $h $ok2.dialogRect),
                (& $w $ok0.rect), (& $h $ok0.rect), (& $w $ok1.rect), (& $h $ok1.rect), (& $w $type0.rect), (& $h $type0.rect), (& $w $type1.rect), (& $h $type1.rect))
            foreach ($pair in @(@('the Close button', $ok0, $ok1), @('the Type field', $type0, $type1))) {
                $hRatio = (& $h $pair[2].rect) / (& $h $pair[1].rect); $wRatio = (& $w $pair[2].rect) / (& $w $pair[1].rect)
                if ($scale -gt 1 -and ($hRatio -lt 1 + ($scale - 1) / 2 -or $wRatio -lt 1 + ($scale - 1) / 5)) { $problems += ("{0} changed x{1:N2} wide, x{2:N2} tall for a 100%->{3:N0}% change: it was not laid out again at the new DPI" -f $pair[0], $wRatio, $hRatio, ($scale * 100)) }
            }
            $d = $ok1.dialogRect; $r = $ok1.rect
            if ($r[2] -gt $d[2] -or $r[3] -gt $d[3]) { $problems += "after the change the Close button ($($r -join ',')) reaches outside the sheet ($($d -join ','))" }
            $gap1 = @(($ok1.dialogRect[2] - $ok1.rect[2]), ($ok1.dialogRect[3] - $ok1.rect[3]))
            $gap2 = @(($ok2.dialogRect[2] - $ok2.rect[2]), ($ok2.dialogRect[3] - $ok2.rect[3]))
            if ((& $w $ok2.dialogRect) - (& $w $ok1.dialogRect) -lt 70) { $problems += 'the sheet did not grow when resized, so the anchors were not exercised' }
            elseif ([math]::Abs($gap2[0] - $gap1[0]) -gt 2 -or [math]::Abs($gap2[1] - $gap1[1]) -gt 2) { $problems += "after the resize the Close button is $($gap2 -join ',') px from the sheet's bottom-right corner, $($gap1 -join ',') before: it lost its anchor" }
        }
        Complete-Case 'property-sheet-follows-dpi-change' $problems
    }

    # 75. Auto-copy subtitle text (ID_SUBTITLES_AUTOCOPY, 958, a toggle that is not saved, so it is posted) copies
    #    the line on screen, without its override tags, for every renderer and source. autocopy.mkv's one ASS line
    #    is up from 1 s to 15 s; the runner seeds the clipboard with a sentinel, the toggle goes at 3 s and the
    #    clipboard is read at 5.5 s. With RenderSSAUsingLibass=1 an embedded track is fed to libass only, and
    #    auto-copy read the internal renderer's parse, which is empty for it (ledger S18; unfixed 99f6619212: the
    #    sentinel comes back). The same line as a sidecar file, and the embedded track with libass off, were
    #    copied before the fix too and must still be.
    $autocopyCases = @(
        @{ Name = 'autocopy-libass-embedded'; Clip = 'autocopy.mkv'; Libass = 1 }
        @{ Name = 'autocopy-libass-external'; Clip = 'autocopy-ext.mkv'; Libass = 1 }
        @{ Name = 'autocopy-internal-embedded'; Clip = 'autocopy.mkv'; Libass = 0 }
    )
    foreach ($ac in $autocopyCases) {
        if (-not (Test-CaseSelected $ac.Name)) { continue }
        $c = Invoke-PlayerCase -Name $ac.Name -Clip $ac.Clip -Switches '/play /new' `
            -Settings @{ RenderSSAUsingLibass = $ac.Libass; AfterPlayback = 0 } -PostCommands '3:958' -ControlAt '5.5:clip:0' -CloseAtSec 7
        $expected = $clips.clips.($ac.Clip).autocopy
        $problems = @((Get-ProcessProblem $c.Run))
        $clip = @($(if ($c.Run.PSObject.Properties['controls']) { $c.Run.controls }) | Where-Object { $_.op -eq 'clip' })[0]
        if (-not $c.Run.PSObject.Properties['clipboardSeeded'] -or -not $c.Run.clipboardSeeded) { $problems += 'the runner could not seed the clipboard' }
        if (@($c.Run.posts | Where-Object { -not $_.delivered }).Count) { $problems += 'the auto-copy toggle did not reach the player' }
        if (-not $clip) { $problems += 'no clipboard reading' }
        elseif ($clip.error) { $problems += "the clipboard could not be read: $($clip.error)" }
        elseif ($clip.text -ne $expected) { $problems += "the clipboard holds '$($clip.text -replace "`r`n", '\r\n')', expected '$($expected -replace "`r`n", '\r\n')'" }
        Complete-Case $ac.Name $problems
    }

    # 76. The information and statistics bars drop their tooltips when a file closes (patch874).
    #    CPlayerInfoBar::RemoveAllLines destroyed the line windows without the DelTool that RemoveLine does, so
    #    every open added one tool per line to the bar's tooltip and none ever went away. Four files on the
    #    command line, both bars shown (ControlState 31), the next file at 4, 6.5 and 9 s. The tool count of each
    #    tooltip of the process is read at 3 s and at 11 s; none may hold more than one tool more at the end.
    #    The statistics bar has about six lines while playing, so the unfixed player's grows by about 18.
    if (Test-CaseSelected 'info-bar-tooltips-removed-on-close') {
        $c = Invoke-PlayerCase -Name 'info-bar-tooltips-removed-on-close' -Clip 'stereo.mkv' `
            -Switches '"C:\mpc-test\media\third.mkv" "C:\mpc-test\media\folder\a.mkv" "C:\mpc-test\media\folder\b.mkv" /play' `
            -Settings @{ ControlState = 31 } -PostCommands '4:920,6.5:920,9:920' -ControlAt '3:tips:0,11:tips:0' -CloseAtSec 12
        $problems = @(Get-ProcessProblem $c.Run)
        $steps = @($c.Run.controls | Where-Object { $_.op -eq 'tips' })
        if ($steps.Count -ne 2) { $problems += "$($steps.Count) tooltip reading(s), expected 2" }
        else {
            $before = @{}; foreach ($t in @($steps[0].tips)) { $before[[string] $t.hwnd] = [long] $t.count }
            $most = (@($steps[0].tips) | Measure-Object -Property count -Maximum).Maximum
            if ($most -lt 3) { $problems += "no tooltip held 3 tools or more after the first open (most $most): the statistics bar has no lines, so the case proves nothing" }
            foreach ($t in @($steps[1].tips)) {
                $key = [string] $t.hwnd
                if (-not $before.ContainsKey($key)) { continue }
                if ($t.count -gt 1 -or $before[$key] -gt 1) { Note Gray ("      tooltip {0:X}: {1} -> {2} tools" -f [long] $t.hwnd, $before[$key], $t.count) }
                if ($t.count - $before[$key] -gt 1) { $problems += ("tooltip {0:X} went from {1} to {2} tools over three file changes: tools are not removed when a file closes" -f [long] $t.hwnd, $before[$key], $t.count) }
            }
        }
        Complete-Case 'info-bar-tooltips-removed-on-close' $problems
    }

    # 77. Options > Playback > Vertical alignment takes effect when the sheet is OKed, not at the next resize: #4440.
    #    long.mkv (16:9, every quadrant brighter than the bars, 20 s) playing in a seeded tall window (480x710,
    #    AutoZoom off), so the picture is letterboxed above and below. The pane's picture rows are read before
    #    Options opens (centred, the control that the window is tall enough to tell), after the alignment combo
    #    (IDC_COMBO4 11003, items Middle, Top, Bottom) is set to Top and the sheet OKed, and again after Bottom.
    #    The sheet's OK only closes it; nothing after it lays the video out again, so unfixed patch845^ (develop
    #    cd72cbace3) leaves the picture centred both times. Measured on the host first: Top 0, Bottom 506 of a
    #    1014 px client against 253 unfixed. The reads are from the screen, so each comes after the sheet closed.
    if (Test-CaseSelected 'vertical-align-applies-at-once') {
        $seed = Get-RectIniBinary 60 10 540 720
        $c = Invoke-PlayerCase -Name 'vertical-align-applies-at-once' -Clip 'long.mkv' -Switches '/play' `
            -Settings @{ DSVidRen = 11; LastGPUCheck = 500000; RememberWindowPos = 1; RememberWindowSize = 1; AutoZoom = 0; LastWindowRect = $seed; VerticalAlignVideo = 0; LastUsedPage = 10023 } `
            -IniSections $rendererLav -PostCommands '3:815,10:815' `
            -ControlAt '2:vrows:59648,6:cbindex:11003:1,7:cmd:11003:1,9:vrows:59648,13:cbindex:11003:2,14:cmd:11003:1,16:vrows:59648' -CloseAtSec 18
        $problems = @(Get-ProcessProblem $c.Run)
        $combos = @($c.Run.controls) | Where-Object { $_.op -eq 'cbindex' }
        $rows = @($c.Run.controls) | Where-Object { $_.op -eq 'vrows' }
        if (@($combos | Where-Object { $_.found -and $_.index -ge 1 }).Count -ne 2) { $problems += 'the alignment combo was not found on the Options page both times' }
        elseif ($rows.Count -ne 3 -or @($rows | Where-Object { -not $_.found -or $_.top -lt 0 }).Count) { $problems += 'the video pane or its picture was not found at every read' }
        else {
            foreach ($r in $rows) { Note Gray ("      at {0} s: picture rows {1}..{2} of {3}" -f $r.at, $r.top, $r.bottom, $r.height) }
            $m = $rows[0]; $t = $rows[1]; $b = $rows[2]
            $gapM = $m.height - 1 - $m.bottom
            if ($m.top -lt 40 -or [math]::Abs($m.top - $gapM) -gt 4) { $problems += "before the change the picture is not centred with bars to spare (bars $($m.top) above, $gapM below), so the case cannot tell the alignments apart" }
            else {
                $hM = $m.bottom - $m.top
                foreach ($x in @(@{ r = $t; what = 'Top' }, @{ r = $b; what = 'Bottom' })) {
                    if ([math]::Abs(($x.r.bottom - $x.r.top) - $hM) -gt 4) { $problems += "the picture is $($x.r.bottom - $x.r.top) rows high after $($x.what), $hM before: it was resized, not moved" }
                }
                if ($t.top -gt 4) { $problems += "after Top was applied the picture starts $($t.top) rows down (centred: $($m.top)): the alignment did not take effect" }
                $gapB = $b.height - 1 - $b.bottom
                if ($gapB -gt 4) { $problems += "after Bottom was applied the picture ends $gapB rows above the pane's bottom (centred: $gapM): the alignment did not take effect" }
            }
        }
        Complete-Case 'vertical-align-applies-at-once' $problems
    }

    # 78. The album tag in the information bar and in Windows' media overlay: #4497. IAMMediaContent has no album,
    #    so the player read none; the fix asks the splitter's IPropertyBag for "album", which LAV Splitter answers
    #    from ffmpeg's container metadata (ID3v2 TALB, FLAC ALBUM, MP4 (c)alb). Each clip plays with the
    #    information bar shown (ControlState 23) and SMTC on; at 4 s the bar's lines and the overlay's sessions are
    #    read. The three tagged clips must have an Album line saying "Sine Sessions" right after Author, and the
    #    overlay's AlbumTitle the same; noalbum.mp3 (title and artist, no album) must have neither. Unfixed
    #    (develop 760caa2541): Title and Author but no Album line, and an empty AlbumTitle.
    #    The overlay part skips, with the reason, when the session manager cannot be read on the guest or holds
    #    no session for the player, since that says nothing about the player's album.
    $albumBar = Test-CaseSelected 'album-in-info-bar'
    $albumSmtc = Test-CaseSelected 'album-in-media-overlay'
    if ($albumBar -or $albumSmtc) {
        $barProblems = @(); $smtcProblems = @(); $smtcSkip = $null
        foreach ($clip in 'album.mp3', 'album.flac', 'album.m4a', 'noalbum.mp3') {
            $tags = $clips.clips.$clip.tags
            $c = Invoke-PlayerCase -Name "album-$($clip -replace '\.', '-')" -Clip $clip -Switches '/play' `
                -Settings @{ ControlState = 23; UseSMTC = 1 } -ControlAt '4:ibar:10020,4.2:smtc:0' -CloseAtSec 6
            $exitProblem = Get-ProcessProblem $c.Run
            if ($exitProblem) { $barProblems += "${clip}: $exitProblem" }
            $bar = @($c.Run.controls) | Where-Object { $_.op -eq 'ibar' } | Select-Object -First 1
            $smtc = @($c.Run.controls) | Where-Object { $_.op -eq 'smtc' } | Select-Object -First 1
            if (-not $bar -or -not $bar.found) { $barProblems += "${clip}: the information bar was not found" }
            else {
                $labels = @($bar.lines | ForEach-Object { $_.label })
                Note Gray ("      {0}: {1}" -f $clip, (($bar.lines | ForEach-Object { "$($_.label)='$($_.info)'" }) -join ', '))
                $author = [array]::IndexOf($labels, 'Author')
                $album = [array]::IndexOf($labels, 'Album')
                if ($author -lt 0) { $barProblems += "${clip}: no Author line, so the bar did not get the tags at all" }
                elseif ($tags.album) {
                    if ($album -lt 0) { $barProblems += "${clip}: no Album line" }
                    elseif ($album -ne $author + 1) { $barProblems += "${clip}: the Album line is line $album, not right after Author (line $author)" }
                    elseif ($bar.lines[$album].info -ne $tags.album) { $barProblems += "${clip}: the Album line says '$($bar.lines[$album].info)', expected '$($tags.album)'" }
                } elseif ($album -ge 0) { $barProblems += "${clip}: an Album line ('$($bar.lines[$album].info)') for a file with no album tag" }
            }
            if (-not $smtc) { $smtcSkip = "${clip}: no overlay reading was taken" }
            elseif ($smtc.error) { $smtcSkip = "the media session manager could not be read on this guest: $($smtc.error)" }
            else {
                $mine = @($smtc.sessions | Where-Object { $_.app -like '*mpc-hc64*' -and $_.title -eq $tags.title })
                if ($mine.Count -eq 0) { $smtcSkip = "${clip}: the overlay holds no session for the player with its title ($(@($smtc.sessions).Count) session(s) in all)" }
                else {
                    Note Gray ("      {0} overlay: title='{1}' artist='{2}' album='{3}'" -f $clip, $mine[0].title, $mine[0].artist, $mine[0].album)
                    if ($mine[0].album -ne $tags.album) { $smtcProblems += "${clip}: the overlay's AlbumTitle is '$($mine[0].album)', expected '$($tags.album)'" }
                }
            }
        }
        if ($albumBar) { Complete-Case 'album-in-info-bar' $barProblems }
        if ($albumSmtc) {
            if ($smtcSkip -and -not $smtcProblems) { $skipped++; Note Yellow "skipped album-in-media-overlay: $smtcSkip" }
            else { Complete-Case 'album-in-media-overlay' $smtcProblems }
        }
    }

    # 79. An MP4 subtitle track is named from its trak/udta/name when the hdlr name is broken: #634.
    #    tracknames.mp4's one subtitle track has the hdlr name cut short by a byte, as the muxer behind #634
    #    wrote it (e6 96 00 for the last character), and the whole name in udta/name. LAV's ffmpeg maps
    #    udta/name to the stream title (558f7eaa6e, 2023) and LAV Splitter prefers the title to handler_name.
    #    Upstream ffmpeg (e59d964a3c) keys it "name" instead, so a LAV update that took upstream's line would
    #    name the track from the hdlr name again, decoded as CP-1252. The track is switched on with
    #    ID_STREAM_SUB_NEXT (954) and /variables.html's subtitletrack paragraph must carry the whole name.
    if (Test-CaseSelected 'mp4-track-name-from-udta') {
        $trackName = [string]::new([char[]]@(0x7B80, 0x4F53, 0x4E2D, 0x6587))
        $c = Invoke-PlayerCase -Name 'mp4-track-name-from-udta' -Clip 'tracknames.mp4' -Settings $web `
            -HttpAt '1.5|POST|/command.html|wm_command=954', '2.5|GET|/variables.html|'
        $answers = @($c.Run.http)
        $problems = @((Get-ProcessProblem $c.Run))
        if ($answers.Count -lt 2 -or $answers[1].status -ne 200) {
            $problems += "the web requests got status $(($answers | ForEach-Object { $_.status }) -join ', '), expected 200, 200"
        } else {
            $line = @($answers[1].bodyText -split "`n" | Where-Object { $_ -match 'id="subtitletrack"' })[0]
            if (-not $line) { $problems += '/variables.html has no subtitletrack paragraph' }
            elseif ($line -notmatch [regex]::Escape($trackName)) { $problems += "the subtitle track is not named from udta/name: $($line.Trim())" }
            else { Note Gray "      $($line.Trim())" }
        }
        Complete-Case 'mp4-track-name-from-udta' $problems
    }

    # 80. SMTC keeps following the player after the first file: #4450. e21c9fcfff gave MediaTransControls an
    #    m_active flag that Init set once and CloseMedia cleared on every file change, so from the second file
    #    on the state and timeline updates returned early: Windows kept the first file's end and a frozen
    #    position, and the status stayed Playing through a pause, so a head unit's play/pause sent Pause to a
    #    paused player. Read from outside the player with the smtc control step, as the head unit sees it:
    #    stereo.mkv (4 s) is skipped to long.mkv (20 s) at 3 s; the session must then report long.mkv's end
    #    and a moving position, show a pause posted at 10 s as Paused, and resume on a play/pause sent through
    #    SMTC at 12 s (smtc:0:1). The timeline is sent at most every 2 s while playing, so reads 3 s apart see
    #    at least one update between them.
    if (Test-CaseSelected 'smtc-follows-next-file') {
        $c = Invoke-PlayerCase -Name 'smtc-follows-next-file' -Clip 'stereo.mkv' `
            -Switches '"C:\mpc-test\media\long.mkv" /play' -Settings @{ UseSMTC = 1 } `
            -PostCommands '3:922,10:888' -ControlAt '2.5:smtc:0,6:smtc:0,9:smtc:0,11.5:smtc:0,12:smtc:0:1,15:smtc:0' -CloseAtSec 16
        $problems = @((Get-ProcessProblem $c.Run))
        $posts = @($c.Run.posts)
        $steps = @($c.Run.controls | Where-Object { $_.op -eq 'smtc' })
        # the player's own session in each reading; a reading without one stays $null
        # a toggle step carries toggleAccepted and a reading does not (the suite runs strict, so test for the name)
        $reads = @($steps | Where-Object { -not $_.PSObject.Properties['toggleAccepted'] } | ForEach-Object {
            $s = @($_.sessions | Where-Object { $_.app -like '*mpc-hc64*' })[0]
            if ($s) { $s | Add-Member -NotePropertyName at -NotePropertyValue $_.at -PassThru } else { $null } })
        $toggle = @($steps | Where-Object { $_.PSObject.Properties['toggleAccepted'] })[0]
        if (@($posts | Where-Object delivered).Count -ne 2) { $problems += 'the posted skip or pause did not reach a window' }
        if ($reads.Count -ne 5 -or @($reads | Where-Object { $_ }).Count -ne 5) {
            $problems += "the player's SMTC session was not found at every read: $(($steps | ConvertTo-Json -Compress -Depth 4))"
        } else {
            $first, $second, $third, $paused, $resumed = $reads
            if ([math]::Abs($first.end - 4) -gt 1) { $problems += "first file: SMTC end $($first.end) s, expected about 4" }
            foreach ($r in $second, $third) {
                if ([math]::Abs($r.end - 20) -gt 1) { $problems += "at $($r.at) s, after the skip: SMTC end $($r.end) s, expected about 20 (the second file's)" }
            }
            if ($third.position - $second.position -lt 1) { $problems += "after the skip the SMTC position did not move: $($second.position) s at $($second.at) s, $($third.position) s at $($third.at) s" }
            if ($paused.status -ne 'Paused') { $problems += "after the posted pause SMTC reports $($paused.status), expected Paused" }
            if (-not $toggle -or -not $toggle.toggleAccepted) { $problems += 'the play/pause sent through SMTC was not accepted' }
            if ($resumed.status -ne 'Playing') { $problems += "after the play/pause sent through SMTC it reports $($resumed.status), expected Playing" }
            if ($resumed.position - $paused.position -lt 1) { $problems += "after the play/pause sent through SMTC the position did not move: $($paused.position) s, then $($resumed.position) s" }
        }
        Complete-Case 'smtc-follows-next-file' $problems
    }
}
finally {
    Remove-PSSession $session -ErrorAction SilentlyContinue
}

Finish
