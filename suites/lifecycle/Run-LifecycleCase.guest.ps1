# Runs on the target, in the console session. One case about how the player's frame comes down while
# the Options dialog is up; the host does the asserting. One JSON object goes to <OutDir>\result.json.
#
#   exit      The Options sheet is opened (ID_VIEW_OPTIONS posted), then an exit is requested the way
#             the web interface, "exit after playback" and /close do it (ID_FILE_EXIT posted to the
#             frame), or the way the taskbar does (WM_SYSCOMMAND SC_CLOSE). Which one is the job's How.
#             Recorded: the hide and destroy events of the frame and the sheet, in the order Windows
#             queued them (an out-of-context WinEvent hook, so nothing is sampled), and the exit code.
#             Before the fix the exit ran inside the sheet's modal pump: OnClose hid the frame and
#             deleted it with the sheet still up, and ShowOptions returned into the deleted frame
#             (#4257, crash dump 1000443). After it the sheet is cancelled first and the exit runs once
#             ShowOptions has returned, so the sheet is gone before the frame is even hidden.
#   reset     Options opens at Miscellaneous (LastUsedPage in the ini), Reset is clicked (BM_CLICK
#             posted) and the confirmation answered Yes. Recorded: whether the first instance exited and
#             with what code, whether a new one started, how many are running a few seconds later, and
#             the ini afterwards. A guard that a settings reset still restarts the player, on any build.
#   reentry   The Options sheet is opened, then ID_VIEW_OPTIONS is posted again with it up. Recorded: how
#             many sheets the player shows two and a half seconds later, whether the one there is the
#             first, then the exit code after ID_FILE_EXIT. Before the fix ShowOptions ran again inside
#             the first sheet's pump and stacked a second sheet on it (#4257, DrDump 147417607).
#   update    Help > Check for updates (ID_HELP_CHECKFORUPDATE posted). The dialog appears whatever the
#             network does: a guest without one gets the error text after the timeouts. Recorded: whether
#             the dialog runs on the frame's thread, whether the frame stays enabled, then the exit code
#             after ID_FILE_EXIT is posted with the dialog still up. Before the fix the dialog ran modal
#             on the check thread and opened during exit if the check finished late, reading settings
#             ExitInstance had already released (#4257, DrDump 1082769). The frame's and the dialog's
#             window rects are recorded too: once modeless with an enabled owner, MFC stopped centring
#             it and it opened at the frame's top left corner (#4400).
#   firstrun  The ini has no UpdaterAutoCheck, so InitInstance stops on the first-run "check for updates
#             automatically?" prompt with the frame already shown. With the prompt up, the frame is
#             closed (How: 'sysclose' posts WM_SYSCOMMAND SC_CLOSE as the taskbar does, 'exit' posts
#             ID_FILE_EXIT as /close does). Recorded: that the prompt was up and owned by the frame, then
#             whether and how the player exited. Before the fix MFC's ShowAppMessageBox wrote the frame's
#             help prompt context back through a pointer into the deleted CMainFrame once the prompt
#             returned (#4257, DrDump 147447113). The host turns on page heap for the exe so that write
#             faults on every run rather than only when the heap happens to decommit the page.
#   close     Options opens at the page LastUsedPage names, is cancelled, and the frame is closed with
#             WM_CLOSE. Recorded: the exit code and the ini afterwards, so the host can check what the
#             player saved from the ini it was given. With libass on, GetRenderersSettings() (which
#             the Subtitles page calls) wrote 0 over the user's subtitle buffer size, and SaveSettings
#             then wrote that back as SPCSize2.
#   idle      The frame is closed with WM_CLOSE and nothing opened. Recorded: the exit code and the ini
#             afterwards. The Organize Favorites and Download Subtitles dialogs are created hidden at
#             startup; ResizableLib restored their placement only on first show but saved it on every
#             destroy, so a session that never opened them overwrote the stored position (#4488).
#   favorites Organize Favorites is opened (ID_FAVORITES_ORGANIZE posted) and its window rect
#             recorded, then WM_CLOSE. A guard that the stored placement is still restored on show.
#   destroy   The job's Media plays (the title shows its name), then the frame is destroyed without a
#             WM_CLOSE. How 'reparent': a window this process owns becomes the frame's parent
#             (SetParent, as launchers that embed the player do) and is then destroyed, which destroys
#             the frame as its child. How 'post': WM_DESTROY and WM_NCDESTROY are posted to the frame.
#             Recorded: the exit code and the player log. Before the fix the frame threw on the destroy
#             message, or in 2.8.7 exited with the graph still running and crashed in the subtitle
#             queue (#4257, DrDump 148007015).
param([Parameter(Mandatory)] [string] $Job)

$ErrorActionPreference = 'Stop'
$j = Get-Content -Raw $Job | ConvertFrom-Json
$outDir = $j.OutDir
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory $outDir | Out-Null }
$result = [ordered]@{ started = (Get-Date).ToString('o'); case = $j.Case; how = $j.How; error = $null }
$script:proc = $null

# Message numbers from winuser.h: WM_COMMAND 0x0111, WM_SYSCOMMAND 0x0112, SC_CLOSE 0xF060,
# BM_CLICK 0x00F5, IDYES 6, EVENT_OBJECT_DESTROY 0x8001, EVENT_OBJECT_HIDE 0x8003, OBJID_WINDOW 0.

Add-Type @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
public static class Life {
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    delegate void WinEventProc(IntPtr hook, uint ev, IntPtr hwnd, int idObject, int idChild, uint thread, uint time);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr p, EnumProc f, IntPtr l);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr h, uint cmd);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr h, out RECT r);
    public static int[] Rect(IntPtr h) { RECT r; GetWindowRect(h, out r); return new int[] { r.Left, r.Top, r.Right, r.Bottom }; }
    public static uint ThreadOf(IntPtr h) { uint p; return GetWindowThreadProcessId(h, out p); }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern int GetDlgCtrlID(IntPtr h);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    public static string Title(IntPtr h) { var sb = new StringBuilder(512); GetWindowText(h, sb, 512); return sb.ToString(); }
    [DllImport("user32.dll")] public static extern IntPtr SetParent(IntPtr child, IntPtr parent);
    [DllImport("user32.dll")] public static extern bool DestroyWindow(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern IntPtr CreateWindowEx(int ex, string cls, string name, int style, int x, int y, int w, int h, IntPtr parent, IntPtr menu, IntPtr inst, IntPtr p);
    [DllImport("user32.dll")] static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr mod, WinEventProc f, uint pid, uint tid, uint flags);
    [DllImport("user32.dll")] static extern bool UnhookWinEvent(IntPtr h);
    [DllImport("user32.dll")] static extern int GetMessage(out MSG m, IntPtr h, uint a, uint b);
    [DllImport("user32.dll")] static extern bool PostThreadMessage(uint tid, uint m, IntPtr w, IntPtr l);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [StructLayout(LayoutKind.Sequential)] struct MSG { public IntPtr h; public uint m; public IntPtr w; public IntPtr l; public uint t; public int x; public int y; }

    // visible top-level windows of a process with the given class
    public static List<IntPtr> TopLevel(uint pid, string cls) {
        var r = new List<IntPtr>();
        EnumWindows((h, l) => {
            uint p; GetWindowThreadProcessId(h, out p);
            if (p != pid || !IsWindowVisible(h)) return true;
            var sb = new StringBuilder(256); GetClassName(h, sb, 256);
            if (sb.ToString() == cls) r.Add(h);
            return true;
        }, IntPtr.Zero);
        return r;
    }
    public static IntPtr Child(IntPtr parent, int id) {
        IntPtr found = IntPtr.Zero;
        EnumChildWindows(parent, (h, l) => {
            if (GetDlgCtrlID(h) == id && IsWindowVisible(h)) { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }

    // hide and destroy events of the two windows, in the order the system queued them
    public static List<string> Events = new List<string>();
    static IntPtr frame, sheet;
    static uint hookThread;
    static WinEventProc proc;
    public static void StartHook(uint pid, IntPtr f, IntPtr s) {
        frame = f; sheet = s;
        var ready = new ManualResetEvent(false);
        var t = new Thread(() => {
            hookThread = GetCurrentThreadId();
            proc = (hook, ev, hwnd, idObject, idChild, thread, time) => {
                if (idObject != 0) return;
                string who = hwnd == frame ? "frame" : hwnd == sheet ? "sheet" : null;
                if (who == null) return;
                lock (Events) Events.Add(who + (ev == 0x8001 ? " destroy" : " hide"));
            };
            IntPtr h = SetWinEventHook(0x8001, 0x8003, IntPtr.Zero, proc, pid, 0, 0); // WINEVENT_OUTOFCONTEXT
            ready.Set();
            MSG m;
            while (GetMessage(out m, IntPtr.Zero, 0, 0) > 0) { }
            UnhookWinEvent(h);
        });
        t.IsBackground = true;
        t.Start();
        ready.WaitOne();
    }
    public static void StopHook() { PostThreadMessage(hookThread, 0x0012, IntPtr.Zero, IntPtr.Zero); } // WM_QUIT
}
'@

function Wait-For {
    param([scriptblock] $Get, [int] $Ms = 5000)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $Ms) { $v = & $Get; if ($v) { return $v }; Start-Sleep -Milliseconds 100 }
    $null
}

try {
    $exeName = [IO.Path]::GetFileNameWithoutExtension($j.Exe)
    $launchArgs = if ($j.Media) { "`"$($j.Media)`" /new" } else { '/new' }
    $script:proc = Start-Process $j.Exe -ArgumentList $launchArgs -PassThru
    $pid0 = [uint32]$script:proc.Id
    $frame = Wait-For { [Life]::TopLevel($pid0, 'MediaPlayerClassicW') | Select-Object -First 1 } 15000
    if (-not $frame) { throw 'the player window did not appear' }
    if ($j.Case -eq 'firstrun') {
        # The frame is shown before InitInstance asks, so the prompt is the frame's owned #32770.
        $prompt = Wait-For {
            foreach ($w in [Life]::TopLevel($pid0, '#32770')) { if ([Life]::GetWindow($w, 4) -eq $frame) { return $w } } # GW_OWNER
        } 15000
        $result.promptUp = [bool]$prompt
        if (-not $prompt) { throw 'the first-run update prompt did not appear over the frame' }
        Start-Sleep -Milliseconds 800
        $result.frameEnabled = [Life]::IsWindowEnabled($frame)
        if ($j.How -eq 'sysclose') { [void][Life]::PostMessage($frame, 0x0112, [IntPtr]0xF060, [IntPtr]::Zero) }
        else { [void][Life]::PostMessage($frame, 0x0111, [IntPtr][int]$j.Ids.FileExit, [IntPtr]::Zero) }
        $result.exited = $script:proc.WaitForExit(20000)
        $result.exitCode = if ($result.exited) { $script:proc.ExitCode } else { $null }
        return
    }

    if ($j.Case -eq 'destroy') {
        $name = [IO.Path]::GetFileNameWithoutExtension($j.Media)
        $result.playing = [bool](Wait-For { if ([Life]::Title($frame) -like "*$name*") { $true } } 20000)
        if (-not $result.playing) { throw "the title never showed $name" }
        Start-Sleep -Seconds 3   # a few subtitle lines through the queue
        if ($j.How -eq 'reparent') {
            # WS_OVERLAPPEDWINDOW | WS_VISIBLE, owned by this process's thread
            $hostWnd = [Life]::CreateWindowEx(0, 'STATIC', 'lifecycle host', 0x10CF0000, 100, 100, 800, 600, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero, [IntPtr]::Zero)
            if ($hostWnd -eq [IntPtr]::Zero) { throw 'could not create the host window' }
            [void][Life]::SetParent($frame, $hostWnd)
            Start-Sleep -Milliseconds 1500
            $result.hostDestroyed = [Life]::DestroyWindow($hostWnd)
        } else {
            [void][Life]::PostMessage($frame, 0x0002, [IntPtr]::Zero, [IntPtr]::Zero) # WM_DESTROY
            [void][Life]::PostMessage($frame, 0x0082, [IntPtr]::Zero, [IntPtr]::Zero) # WM_NCDESTROY
        }
        $result.exited = $script:proc.WaitForExit(30000)
        $result.exitCode = if ($result.exited) { $script:proc.ExitCode } else { $null }
        $log = Join-Path (Split-Path $j.Exe -Parent) 'player.log'
        $result.log = if (Test-Path $log) { [IO.File]::ReadAllText($log) } else { '' }
        return
    }

    Start-Sleep -Milliseconds 1500

    if ($j.Case -eq 'idle' -or $j.Case -eq 'favorites') {
        if ($j.Case -eq 'favorites') {
            [void][Life]::PostMessage($frame, 0x0111, [IntPtr][int]$j.Ids.FavoritesOrganize, [IntPtr]::Zero)
            $dlg = Wait-For {
                foreach ($w in [Life]::TopLevel($pid0, '#32770')) { if ([Life]::GetWindow($w, 4) -eq $frame) { return $w } } # GW_OWNER
            } 10000
            if (-not $dlg) { throw 'Organize Favorites did not open' }
            Start-Sleep -Milliseconds 500
            $result.dialogRect = [Life]::Rect($dlg)
        }
        [void][Life]::PostMessage($frame, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) # WM_CLOSE
        $result.exited = $script:proc.WaitForExit(20000)
        $result.exitCode = if ($result.exited) { $script:proc.ExitCode } else { $null }
        $ini = [IO.Path]::ChangeExtension($j.Exe, 'ini')
        $result.iniAfter = if (Test-Path $ini) { [IO.File]::ReadAllText($ini) } else { '' }
        return
    }

    if ($j.Case -eq 'update') {
        [void][Life]::PostMessage($frame, 0x0111, [IntPtr][int]$j.Ids.CheckForUpdate, [IntPtr]::Zero)
        $dlg = Wait-For {
            foreach ($w in [Life]::TopLevel($pid0, '#32770')) { if ([Life]::Child($w, [int]$j.Ids.UpdateText) -ne [IntPtr]::Zero) { return $w } }
        } 60000
        if (-not $dlg) { throw 'the update dialog did not appear' }
        Start-Sleep -Milliseconds 500
        $result.sameThread = ([Life]::ThreadOf($dlg) -eq [Life]::ThreadOf($frame))
        $result.frameEnabled = [Life]::IsWindowEnabled($frame)
        $result.frameRect = [Life]::Rect($frame)
        $result.dialogRect = [Life]::Rect($dlg)
        [void][Life]::PostMessage($frame, 0x0111, [IntPtr][int]$j.Ids.FileExit, [IntPtr]::Zero)
        $result.exited = $script:proc.WaitForExit(20000)
        $result.exitCode = if ($result.exited) { $script:proc.ExitCode } else { $null }
        return
    }

    [void][Life]::PostMessage($frame, 0x0111, [IntPtr][int]$j.Ids.ViewOptions, [IntPtr]::Zero)
    $sheet = Wait-For { [Life]::TopLevel($pid0, '#32770') | Select-Object -First 1 } 10000
    if (-not $sheet) { throw 'Options did not open' }
    $result.optionsOpened = $true
    Start-Sleep -Milliseconds 800

    if ($j.Case -eq 'exit') {
        [Life]::StartHook($pid0, $frame, $sheet)
        if ($j.How -eq 'sysclose') { [void][Life]::PostMessage($frame, 0x0112, [IntPtr]0xF060, [IntPtr]::Zero) }
        else { [void][Life]::PostMessage($frame, 0x0111, [IntPtr][int]$j.Ids.FileExit, [IntPtr]::Zero) }
        $result.exited = $script:proc.WaitForExit(20000)
        Start-Sleep -Milliseconds 300
        [Life]::StopHook()
        $result.exitCode = if ($result.exited) { $script:proc.ExitCode } else { $null }
        $result.events = @([Life]::Events)
    } elseif ($j.Case -eq 'reentry') {
        # a second Options command while the sheet is up, the way a global hotkey, a remote or the web
        # interface delivers one: the frame is disabled, but a message sent or posted to it still runs
        [void][Life]::PostMessage($frame, 0x0111, [IntPtr][int]$j.Ids.ViewOptions, [IntPtr]::Zero)
        Start-Sleep -Milliseconds 2500
        $sheets = @([Life]::TopLevel($pid0, '#32770'))
        $result.sheets = $sheets.Count
        $result.sameSheet = ($sheets.Count -eq 1 -and $sheets[0] -eq $sheet)
        $result.crashed = $script:proc.HasExited
        if (-not $result.crashed) {
            [void][Life]::PostMessage($frame, 0x0111, [IntPtr][int]$j.Ids.FileExit, [IntPtr]::Zero)
            $result.exited = $script:proc.WaitForExit(20000)
            $result.exitCode = if ($result.exited) { $script:proc.ExitCode } else { $null }
        } else {
            $result.exited = $true
            $result.exitCode = $script:proc.ExitCode
        }
    } elseif ($j.Case -eq 'close') {
        # Options opens at the page LastUsedPage names; Cancel, then WM_CLOSE to the frame
        $cancel = Wait-For { $b = [Life]::Child($sheet, 2); if ($b -ne [IntPtr]::Zero) { $b } }   # IDCANCEL
        if (-not $cancel) { throw 'no Cancel button on Options' }
        [void][Life]::PostMessage($cancel, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)
        $closed = Wait-For { if (@([Life]::TopLevel($pid0, '#32770')).Count -eq 0) { $true } }
        if (-not $closed) { throw 'Options did not close on Cancel' }
        Start-Sleep -Milliseconds 500
        [void][Life]::PostMessage($frame, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero) # WM_CLOSE
        $result.exited = $script:proc.WaitForExit(20000)
        $result.exitCode = if ($result.exited) { $script:proc.ExitCode } else { $null }
        $ini = [IO.Path]::ChangeExtension($j.Exe, 'ini')
        $result.iniAfter = if (Test-Path $ini) { [IO.File]::ReadAllText($ini) } else { '' }
    } elseif ($j.Case -eq 'reset') {
        $button = Wait-For { $b = [Life]::Child($sheet, [int]$j.Ids.ResetButton); if ($b -ne [IntPtr]::Zero) { $b } }
        if (-not $button) { throw 'no Reset button on the page Options opened at' }
        Start-Sleep -Milliseconds 500
        [void][Life]::PostMessage($button, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)
        $yes = Wait-For {
            foreach ($w in [Life]::TopLevel($pid0, '#32770')) {
                if ($w -ne $sheet) { $y = [Life]::Child($w, 6); if ($y -ne [IntPtr]::Zero) { return $y } }
            }
        }
        if (-not $yes) { throw 'no reset confirmation' }
        Start-Sleep -Milliseconds 300
        [void][Life]::PostMessage($yes, 0x00F5, [IntPtr]::Zero, [IntPtr]::Zero)

        $result.exited = $script:proc.WaitForExit(20000)
        $result.exitCode = if ($result.exited) { $script:proc.ExitCode } else { $null }
        # the new instance comes up behind its first-run prompt, since its settings are gone
        $new = Wait-For { Get-Process $exeName -ErrorAction SilentlyContinue | Where-Object Id -ne $pid0 } 15000
        $result.relaunched = [bool]$new
        Start-Sleep -Seconds 3
        $result.instancesLeft = @(Get-Process $exeName -ErrorAction SilentlyContinue).Count
        $ini = [IO.Path]::ChangeExtension($j.Exe, 'ini')
        $result.iniAfter = if (Test-Path $ini) { [IO.File]::ReadAllText($ini) } else { '' }
    } else {
        throw "unknown case $($j.Case)"
    }
} catch {
    $result.error = "$_"
} finally {
    Get-Process ([IO.Path]::GetFileNameWithoutExtension($j.Exe)) -ErrorAction SilentlyContinue | Stop-Process -Force
    $result.finished = (Get-Date).ToString('o')
    [IO.File]::WriteAllText((Join-Path $outDir 'result.json'), ($result | ConvertTo-Json -Depth 4))
}
