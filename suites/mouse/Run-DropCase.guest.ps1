# Runs on the target, in the console session. Drags files onto the player with a real OLE drag (Invoke-FileDrag
# in MouseInput.guest.ps1) and records what the player did; the host does the asserting. One JSON object goes
# to <OutDir>\result.json, with captures beside it.
#
# What is driven (ledger S9): CDropTarget::OnDrop takes the CF_HDROP list and hands it to the window under the
# drop. Over the video that is CMainFrame::OnDropFiles, which opens the list, appends it with Ctrl held, loads a
# dropped subtitle into the playing file and expands a dropped folder. Over the docked playlist it is
# CPlayerPlaylistBar::OnDropFiles, which appends. With the main frame disabled by a modal it owns, ole32 gives
# every drop over the player to the frame, which hands one over the playlist on to the playlist (#4265).
#
# Job fields: Case, Exe, OutDir, Open (files on the command line, may be empty), Drops (each: Files, Ctrl,
# Target 'video' | 'playlist' | 'off'), Modal (open Options before the drops and keep it open), WaitMs (how
# long each drop is watched), Ids (PlaylistList, ViewPlaylist, PlayerStatus, Options).
param([Parameter(Mandatory)] [string] $Job)

$ErrorActionPreference = 'Stop'
$j = Get-Content -Raw $Job | ConvertFrom-Json
$outDir = $j.OutDir
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory $outDir | Out-Null }
$result = [ordered]@{ case = $j.Case; error = $null; notes = @(); before = $null; drops = @(); screen = $null; foreground = $false }
$sw = [Diagnostics.Stopwatch]::StartNew()
$proc = $null
$main = [IntPtr]::Zero
function T { [int]$sw.ElapsedMilliseconds }
function Note([string] $s) { $result.notes += ('{0,6} {1}' -f (T), $s) }
function RectOf([IntPtr] $h) { $r = New-Object MouseRig+RECT; [void][MouseRig]::GetWindowRect($h, [ref]$r); @{ L = $r.L; T = $r.T; R = $r.R; B = $r.B } }

function Get-List { [MouseRig]::FindDescendant($script:main, [int]$j.Ids.PlaylistList) }
function Get-StatusText {
    $s = [MouseRig]::FindDescendant($script:main, [int]$j.Ids.PlayerStatus)
    if ($s -eq [IntPtr]::Zero) { return '' }
    Get-WindowTextOf $s
}
# The status bar's time label, "0:03 / 1:00": whether it moves is whether the file is playing.
function Get-TimeText {
    $s = [MouseRig]::FindDescendant($script:main, [int]$j.Ids.PlayerTime)
    if ($s -eq [IntPtr]::Zero) { return '' }
    Get-WindowTextOf $s
}
# What the host judges a moment by: the title (the open file's name), the playlist's rows, the status text.
function Get-Snapshot([switch] $Items) {
    $l = Get-List
    $s = [ordered]@{
        t = (T); title = (Get-WindowTextOf $script:main); status = (Get-StatusText); time = (Get-TimeText)
        count = $(if ($l -ne [IntPtr]::Zero) { [MouseRig]::SendMessage($l, 0x1004, [IntPtr]0, [IntPtr]0).ToInt32() } else { -1 })
        enabled = [MouseRig]::IsWindowEnabled($script:main)
    }
    if ($Items -and $l -ne [IntPtr]::Zero) { $s.items = @([MouseRig]::ListItems($l)) }
    $s
}

function Get-ClientScreenRect {
    $c = New-Object MouseRig+RECT; [void][MouseRig]::GetClientRect($script:main, [ref]$c)
    $a = New-Object MouseRig+POINT; [void][MouseRig]::ClientToScreen($script:main, [ref]$a)
    @{ L = $a.X; T = $a.Y; R = $a.X + $c.R; B = $a.Y + $c.B }
}
# Where each target is. The video: the middle of the client area left of (or above) the playlist. The
# playlist: inside its list below the last row. Off: the drag source itself, clear of the player.
function Get-TargetPoint([string] $Target) {
    $c = Get-ClientScreenRect
    $l = Get-List
    $lr = $(if ($l -ne [IntPtr]::Zero -and [MouseRig]::IsWindowVisible($l)) { RectOf $l } else { $null })
    switch ($Target) {
        'video' {
            $right = $c.R; $bottom = $c.B - 80
            if ($lr) { if ($lr.L -gt $c.L + 150) { $right = $lr.L - 10 } elseif ($lr.T -gt $c.T + 150) { $bottom = $lr.T - 10 } }
            return @{ X = [int](($c.L + $right) / 2); Y = [int](($c.T + $bottom) / 2) }
        }
        'playlist' {
            if (-not $lr) { throw 'the playlist is not visible to drop on' }
            return @{ X = [int](($lr.L + $lr.R) / 2); Y = [int]($lr.B - 30) }
        }
        # Back onto the drag source, which accepts nothing. Not the desktop: Explorer would take the files.
        'off' { return @{ X = $script:srcX + 30; Y = $script:srcY + 10 } }
    }
    throw "unknown target '$Target'"
}

try {
    . (Join-Path $PSScriptRoot 'MouseInput.guest.ps1')
    $result.screen = @{ W = [MouseRig]::GetSystemMetrics(0); H = [MouseRig]::GetSystemMetrics(1) }

    $argLine = '/new'
    if (@($j.Open).Count) { $argLine += ' ' + ((@($j.Open) | ForEach-Object { '"' + $_ + '"' }) -join ' ') }
    $t = Start-TargetWindow -Exe $j.Exe -ArgumentLine $argLine -TopClass 'MediaPlayerClassicW'
    $proc = $t.Process; $main = $t.Root
    # A guest renders with WARP on four vCPUs and a playing player takes all of them otherwise.
    try { $proc.PriorityClass = 'BelowNormal' } catch {}
    [void][MouseRig]::SetWindowPos($main, [IntPtr]::Zero, 40, 40, 760, 520, 0x0004 -bor 0x0010)
    Start-Sleep -Milliseconds 600
    if (@($j.Open).Count) {
        $want = [IO.Path]::GetFileNameWithoutExtension(@($j.Open)[0])
        $ok = $false
        for ($i = 0; $i -lt 100; $i++) { if ((Get-WindowTextOf $main) -like "*$want*") { $ok = $true; break }; Start-Sleep -Milliseconds 250 }
        if (-not $ok) { throw "the file on the command line never loaded (title '$(Get-WindowTextOf $main)')" }
        Start-Sleep -Milliseconds 1500
    }
    $l = Get-List
    if ($l -eq [IntPtr]::Zero -or -not [MouseRig]::IsWindowVisible($l)) {
        [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr][int]$j.Ids.ViewPlaylist, [IntPtr]0)
        Start-Sleep -Milliseconds 1200
    }
    $l = Get-List
    $result.playlistVisible = ($l -ne [IntPtr]::Zero -and [MouseRig]::IsWindowVisible($l))
    $result.playlistRect = $(if ($l -ne [IntPtr]::Zero) { RectOf $l } else { $null })
    $result.main = RectOf $main

    if ($j.Modal) {
        # Options is modal and owned by the frame, which it disables: the state #4265 was about. It is moved
        # mostly off the right of the screen so the playlist and the drag source stay uncovered.
        [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr][int]$j.Ids.Options, [IntPtr]0)
        $dlg = [IntPtr]::Zero
        for ($i = 0; $i -lt 40 -and $dlg -eq [IntPtr]::Zero; $i++) { Start-Sleep -Milliseconds 250; $dlg = [MouseRig]::FindTop([uint32]$proc.Id, '#32770', 'Options') }
        if ($dlg -eq [IntPtr]::Zero) { throw 'the Options dialog did not open' }
        Start-Sleep -Milliseconds 800
        [void][MouseRig]::SetWindowPos($dlg, [IntPtr]::Zero, $result.screen.W - 120, 60, 0, 0, 0x0001 -bor 0x0004 -bor 0x0010)
        Start-Sleep -Milliseconds 400
        $result.modal = @{ rect = (RectOf $dlg); mainEnabled = [MouseRig]::IsWindowEnabled($main) }
    }

    $result.before = Get-Snapshot -Items
    Save-WindowShot (Join-Path $outDir 'before.png') $main | Out-Null

    # The source sits below the player, clear of it and of the taskbar.
    $script:srcX = 140; $script:srcY = [Math]::Min($result.main.B + 90, $result.screen.H - 110)
    $n = 0
    foreach ($d in @($j.Drops)) {
        $n++
        $pt = Get-TargetPoint $d.Target
        Note "drop $n of $(@($d.Files).Count) file(s) at $($pt.X),$($pt.Y) ($($d.Target), ctrl $([bool]$d.Ctrl)) from $srcX,$srcY"
        $r = Invoke-FileDrag -Files @($d.Files) -FromX $srcX -FromY $srcY -ToX $pt.X -ToY $pt.Y -Ctrl:([bool]$d.Ctrl)
        $rec = [ordered]@{
            n = $n; target = $d.Target; point = $pt; ctrl = [bool]$d.Ctrl; files = @($d.Files)
            drag = @{ foreground = $r.Foreground; mouseDown = $r.MouseDown; finished = $r.Finished; effect = $r.Effect
                      queryContinue = $r.QueryContinue; feedback = $r.Feedback; under = $r.UnderTarget; error = $r.Error }
            samples = @()
        }
        # Watched for WaitMs: the status message a subtitle drop raises lasts three seconds.
        $end = (T) + [int]$j.WaitMs
        while ((T) -lt $end) { $rec.samples += Get-Snapshot; Start-Sleep -Milliseconds 250 }
        $rec.after = Get-Snapshot -Items
        Save-WindowShot (Join-Path $outDir ('after-{0}.png' -f $n)) $main | Out-Null
        $result.drops += $rec
    }

    if ($j.Modal) {
        [void][MouseRig]::PostMessage($dlg, 0x0111, [IntPtr]2, [IntPtr]0)   # IDCANCEL: the drag left the foreground elsewhere
        Start-Sleep -Milliseconds 1200
        $result.afterModal = Get-Snapshot -Items
    }
} catch {
    $result.error = "$_ at line $($_.InvocationInfo.ScriptLineNumber)"
    try { if ($main -ne [IntPtr]::Zero) { Save-WindowShot (Join-Path $outDir 'error.png') $main | Out-Null } } catch {}
}
if ($proc) { try { $proc.Kill() } catch {} }
$result | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $outDir 'result.json')
