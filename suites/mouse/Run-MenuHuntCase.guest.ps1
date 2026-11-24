# Runs on the target, in the console session. Exercises the theme menu's ownership paths and then closes the
# player, so that under full page heap a write into a freed block faults at the writer (#4257, the
# CMPCThemeMenu destructor crash at exit). One JSON object goes to <OutDir>\result.json; the host asserts.
#
# In the field the File submenu of IDR_POPUPMAIN had 8 zero bytes written at offset 0x64 of its
# allocatedItems buffer, a block that had been freed and reused. With the menu bar hidden a right click shows
# that menu (GetShortMenu), so each round walks into File and through its Open Disc and Recent Files items,
# which OnInitMenuPopup rebuilds. Every round then rebuilds all menus through a system metrics change
# (OnSettingChange -> ReloadMenus), and some rounds open another file, which tears a graph down.
param([Parameter(Mandatory)] [string] $Job)

$ErrorActionPreference = 'Stop'
$j = Get-Content -Raw $Job | ConvertFrom-Json
$outDir = $j.OutDir
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory $outDir | Out-Null }
$result = [ordered]@{ case = $j.Case; error = $null; notes = @(); rounds = 0; reloads = 0; opens = 0; popups = 0; wide = 0; trays = 0; web = 0; explorers = 0; system = 0; modes = 0; suspends = 0; drops = 0; playlistDrops = 0; dragNotes = @(); dialogs = 0; dlgPages = 0; bars = 0; ctxMenus = 0; osd = 0; renderers = @(); exitMode = ''; exited = $false; exitCode = $null; diedInRound = $null }
$sw = [Diagnostics.Stopwatch]::StartNew()
function Note([string] $s) { $result.notes += ('{0,6} {1}' -f [int]$sw.ElapsedMilliseconds, $s) }

. (Join-Path $PSScriptRoot 'MouseInput.guest.ps1')

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class HuntProbe {
  [DllImport("user32.dll")] public static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, IntPtr l, uint f, uint t, out IntPtr r);
  [DllImport("user32.dll")] static extern bool GetGUIThreadInfo(uint tid, byte[] g);
  [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
  [DllImport("user32.dll")] static extern uint MapVirtualKey(uint code, uint type);
  // a modifier held while a key is pressed: real input through the queue, like a hand would type it
  public static void Chord(byte mod, byte vk) {
    keybd_event(mod, (byte)MapVirtualKey(mod, 0), 0, UIntPtr.Zero);
    keybd_event(vk, (byte)MapVirtualKey(vk, 0), 0, UIntPtr.Zero);
    keybd_event(vk, (byte)MapVirtualKey(vk, 0), 2, UIntPtr.Zero);
    keybd_event(mod, (byte)MapVirtualKey(mod, 0), 2, UIntPtr.Zero);
  }
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern uint RegisterWindowMessage(string s);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr SendMessageTimeoutW(IntPtr h, uint m, IntPtr w, string l, uint f, uint t, out IntPtr r);
  // a WM_SETTINGCHANGE with a section string, to every top-level window, as Windows sends it
  public static void BroadcastSetting(string section) {
    IntPtr r; SendMessageTimeoutW((IntPtr)0xFFFF, 0x001A, IntPtr.Zero, section, 2, 5000, out r);
  }
  [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
  public struct DEVMODE {
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
    public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra; public int dmFields;
    public int dmPositionX, dmPositionY, dmDisplayOrientation, dmDisplayFixedOutput;
    public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
    [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
    public short dmLogPixels; public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
    public int dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight;
  }
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsW(ref DEVMODE dm, uint flags);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsW(IntPtr dm, uint flags);
  // a real mode change on the primary display, not saved; Restore goes back to the registry mode
  public static int SetResolution(int w, int h) {
    DEVMODE d = new DEVMODE(); d.dmSize = (short)Marshal.SizeOf(typeof(DEVMODE));
    d.dmPelsWidth = w; d.dmPelsHeight = h; d.dmFields = 0x80000 | 0x100000;   // DM_PELSWIDTH | DM_PELSHEIGHT
    return ChangeDisplaySettingsW(ref d, 0);
  }
  public static int RestoreResolution() { return ChangeDisplaySettingsW(IntPtr.Zero, 0); }
  public static void Key(byte vk) {
    keybd_event(vk, 0, 1, UIntPtr.Zero);              // KEYEVENTF_EXTENDEDKEY, for the media keys
    keybd_event(vk, 0, 3, UIntPtr.Zero);
  }
  delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr p);
  [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, EnumProc cb, IntPtr p);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, System.Text.StringBuilder s, int n);
  // a visible window of the class anywhere in the process, docked or floating; and what was looked at, for the record
  public static IntPtr FindVisible(uint pid, string cls, out string seen) {
    IntPtr found = IntPtr.Zero; System.Text.StringBuilder log = new System.Text.StringBuilder();
    EnumWindows(delegate(IntPtr top, IntPtr l) {
      uint p; GetWindowThreadProcessId(top, out p);
      if (p != pid) { return true; }
      EnumChildWindows(top, delegate(IntPtr h, IntPtr l2) {
        System.Text.StringBuilder sb = new System.Text.StringBuilder(256); GetClassName(h, sb, 256);
        if (sb.ToString() == cls) {
          log.Append(IsWindowVisible(h) ? "visible " : "hidden ");
          if (IsWindowVisible(h) && found == IntPtr.Zero) { found = h; }
        }
        return true;
      }, IntPtr.Zero);
      return true;
    }, IntPtr.Zero);
    seen = log.ToString();
    return found;
  }
  // every visible top-level window of the process, as a baseline for spotting the window a command opens
  public static IntPtr[] VisibleTops(uint pid) {
    System.Collections.Generic.List<IntPtr> list = new System.Collections.Generic.List<IntPtr>();
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      uint p; GetWindowThreadProcessId(h, out p);
      if (p == pid && IsWindowVisible(h)) { list.Add(h); }
      return true;
    }, IntPtr.Zero);
    return list.ToArray();
  }
  // a visible top-level window of the process that is not in the known set; how a dialog opened by a posted
  // WM_COMMAND is found. Everything is looked up by process id, never by class alone.
  public static IntPtr FindNewTop(uint pid, IntPtr[] known) {
    IntPtr found = IntPtr.Zero;
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      uint p; GetWindowThreadProcessId(h, out p);
      if (p != pid || !IsWindowVisible(h) || System.Array.IndexOf(known, h) >= 0) { return true; }
      found = h; return false;
    }, IntPtr.Zero);
    return found;
  }
  // a visible top-level window of the process whose own class matches; a popup menu (#32768) is top-level,
  // so FindVisible (which looks at children) never sees it
  public static IntPtr FindTopByClass(uint pid, string cls) {
    IntPtr found = IntPtr.Zero;
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      uint p; GetWindowThreadProcessId(h, out p);
      if (p != pid || !IsWindowVisible(h)) { return true; }
      System.Text.StringBuilder sb = new System.Text.StringBuilder(256); GetClassName(h, sb, 256);
      if (sb.ToString() == cls) { found = h; return false; }
      return true;
    }, IntPtr.Zero);
    return found;
  }
  public static bool InMenu(IntPtr main) {          // GUI_INMENUMODE
    uint pid; uint tid = GetWindowThreadProcessId(main, out pid);
    byte[] g = new byte[72]; g[0] = 72;
    return GetGUIThreadInfo(tid, g) && (BitConverter.ToInt32(g, 4) & 4) != 0;
  }
}
'@

$proc = $null
$main = [IntPtr]::Zero
$notifyIcon = [HuntProbe]::RegisterWindowMessage('MYWM_NOTIFYICON')
function Test-Dead { $proc.Refresh(); return $proc.HasExited }
function Send-Metrics {
    $r = [IntPtr]::Zero
    # SPI_SETNONCLIENTMETRICS, no section string. Sent, not posted: WM_SETTINGCHANGE carries a string.
    [void][HuntProbe]::SendMessageTimeout($main, 0x001A, [IntPtr]0x2A, [IntPtr]::Zero, 0, 15000, [ref]$r)
}
function Key([uint16] $vk, [int] $wait = 90) { [void][MouseRig]::KeyPress($vk); Start-Sleep -Milliseconds $wait }

# A top-level window that was not there before the command, i.e. the dialog it opened. The known set is
# snapshotted before the command is posted, so a slow dialog from the previous command is not mistaken for
# this one's.
function Wait-NewTop([int] $timeoutMs = 8000) {
    for ($i = 0; $i -lt [int]($timeoutMs / 200); $i++) {
        Start-Sleep -Milliseconds 200
        $dlg = [HuntProbe]::FindNewTop([uint32]$proc.Id, $script:knownTops)
        if ($dlg -ne [IntPtr]::Zero) { return $dlg }
    }
    return [IntPtr]::Zero
}
function Open-CommandDialog([int] $id, [string] $name) {
    $script:knownTops = [HuntProbe]::VisibleTops([uint32]$proc.Id)
    [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]$id, [IntPtr]0)   # WM_COMMAND
    $dlg = Wait-NewTop
    if ($dlg -eq [IntPtr]::Zero) { Note "$name ($id): no dialog appeared" }
    else { Note "$name ($id): opened" }
    return $dlg
}
# IDCANCEL first, then a posted WM_CLOSE, then a posted Escape. A modeless dialog answers all three by
# hiding itself rather than being destroyed, so "closed" here means no longer visible.
function Close-Dialog([IntPtr] $dlg, [string] $name) {
    if ($dlg -eq [IntPtr]::Zero) { return $false }
    [void][MouseRig]::PostMessage($dlg, 0x0111, [IntPtr]2, [IntPtr]0)      # WM_COMMAND IDCANCEL
    Start-Sleep -Milliseconds 600
    if ([MouseRig]::IsWindow($dlg) -and [MouseRig]::IsWindowVisible($dlg)) {
        [void][MouseRig]::PostMessage($dlg, 0x0010, [IntPtr]0, [IntPtr]0)  # WM_CLOSE
        Start-Sleep -Milliseconds 600
    }
    if ([MouseRig]::IsWindow($dlg) -and [MouseRig]::IsWindowVisible($dlg)) {
        [void][MouseRig]::PostMessage($dlg, 0x0100, [IntPtr]0x1B, [IntPtr]0x00010001)   # WM_KEYDOWN VK_ESCAPE
        [void][MouseRig]::PostMessage($dlg, 0x0101, [IntPtr]0x1B, [IntPtr]0xC0010001)   # WM_KEYUP
        Start-Sleep -Milliseconds 600
    }
    if ([MouseRig]::IsWindow($dlg) -and [MouseRig]::IsWindowVisible($dlg)) { Note "${name}: still open after IDCANCEL, WM_CLOSE and Escape"; return $false }
    $result.dialogs++
    return $true
}
# WM_CONTEXTMENU at a screen point inside the window ($fromRight < 0 measures the point from the right edge,
# for the status bar's timer and the seekbar's time section), dismissed with a real Escape, with a posted one
# to the popup as the fallback. Everything after the popup is up runs on the player's own queue either way.
function Send-ContextAt([IntPtr] $h, [string] $name, [int] $fromRight = 0) {
    $r = New-Object MouseRig+RECT
    if (-not [MouseRig]::GetWindowRect($h, [ref]$r)) { Note "$name context: no rect"; return }
    $x = [int](($r.L + $r.R) / 2); $y = [int](($r.T + $r.B) / 2)
    if ($fromRight -lt 0) { $x = $r.R + $fromRight }
    [void][MouseRig]::PostMessage($h, 0x007B, $h, [IntPtr](($y -shl 16) -bor ($x -band 0xFFFF)))   # WM_CONTEXTMENU
    Start-Sleep -Milliseconds 600
    if (-not [HuntProbe]::InMenu($main)) { Note "$name context: no menu"; return }
    Key 0x1B 300                                                            # a real Escape
    if ([HuntProbe]::InMenu($main)) {
        $popup = [HuntProbe]::FindTopByClass([uint32]$proc.Id, '#32768')
        if ($popup -ne [IntPtr]::Zero) {
            [void][MouseRig]::PostMessage($popup, 0x0100, [IntPtr]0x1B, [IntPtr]0x00010001)   # WM_KEYDOWN VK_ESCAPE
            [void][MouseRig]::PostMessage($popup, 0x0101, [IntPtr]0x1B, [IntPtr]0xC0010001)   # WM_KEYUP
            Start-Sleep -Milliseconds 700
        }
    }
    if ([HuntProbe]::InMenu($main)) { Note "$name context: still in menu after Escape"; return }
    $result.ctxMenus++
    Note "$name context: shown and dismissed"
}

try {
    $clips = @($j.Clips)
    $t = Start-TargetWindow -Exe $j.Exe -ArgumentLine "/new `"$($clips[0])`"" -TopClass 'MediaPlayerClassicW'
    $proc = $t.Process; $main = $t.Root
    Start-Sleep -Seconds 4
    $wr = New-Object MouseRig+RECT
    [void][MouseRig]::GetWindowRect($main, [ref]$wr)
    $cx = [int](($wr.L + $wr.R) / 2); $cy = [int](($wr.T + $wr.B) / 2)
    $proc.Refresh()
    $result.renderers = @($proc.Modules | Where-Object { $_.ModuleName -match 'VideoRenderer|evr|quartz|crashrpt' } | ForEach-Object ModuleName)

    foreach ($round in 1..[int]$j.Rounds) {
        $result.diedInRound = $round
        # right click on the video: the full popup, because the menu bar is hidden
        [void][MouseRig]::MoveTo($cx, $cy); Start-Sleep -Milliseconds 150
        [void][MouseRig]::ClickRight(); Start-Sleep -Milliseconds 500
        if ([HuntProbe]::InMenu($main)) { $result.popups++ }
        if ($round -eq 1 -and -not $j.NoScreen) { Save-ScreenRegion (Join-Path $outDir 'popup.png') 0 0 1024 768 | Out-Null }
        # File, opened. Its WM_INITMENUPOPUP is what rebuilds the Open Disc and Recent Files items; entering
        # them is not needed, and Left from a grayed one would close File instead.
        Key 0x28; Key 0x27 300
        foreach ($i in 1..16) { Key 0x28 60 }        # down the whole of File, past Save Thumbnails
        if ($round -eq 1 -and -not $j.NoScreen) { Save-ScreenRegion (Join-Path $outDir 'file-submenu.png') 0 0 1024 768 | Out-Null }
        foreach ($k in 1..4) { Key 0x1B 80 }
        Start-Sleep -Milliseconds 300
        if (Test-Dead) { Note "died in round $round after the popup"; break }

        if ($j.Wide) {
            # focus changes and edit controls, where the text services do their work
            [void][MouseRig]::MoveTo($cx, $cy); [void][MouseRig]::Click(); Start-Sleep -Milliseconds 300
            [HuntProbe]::Chord(0x11, 0x4F); Start-Sleep -Milliseconds 1500                  # Ctrl+O, Open dialog
            foreach ($c in 0x41, 0x42, 0x43, 0x08, 0x08) { Key $c 80 }                     # type into its combo
            Key 0x1B 600
            if (Test-Dead) { Note "died in round $round after the open dialog"; break }
            Key 0x4F 1500                                                                    # O, Options
            Key 0x09 150; Key 0x09 150; Key 0x1B 800
            if (Test-Dead) { Note "died in round $round after options"; break }
            [HuntProbe]::Chord(0x11, 0x37); Start-Sleep -Milliseconds 600                  # Ctrl+7, playlist
            [HuntProbe]::Chord(0x11, 0x37); Start-Sleep -Milliseconds 600
            [HuntProbe]::Chord(0x12, 0x0D); Start-Sleep -Milliseconds 1200                 # Alt+Enter, fullscreen
            [HuntProbe]::Chord(0x12, 0x0D); Start-Sleep -Milliseconds 1200
            if (Test-Dead) { Note "died in round $round after playlist/fullscreen"; break }
            $result.wide++
        }

        if ($j.Features) {
            # the optional startup features on (tray icon, web server, SMTC), and the events that reach them
            $xy = [IntPtr](($cy -shl 16) -bor $cx)
            [void][MouseRig]::PostMessage($main, $notifyIcon, $xy, [IntPtr]((128 -shl 16) -bor 0x7B))  # tray WM_CONTEXTMENU
            Start-Sleep -Milliseconds 700
            if ([HuntProbe]::InMenu($main)) { $result.trays++ }
            Key 0x28; Key 0x28; Key 0x27 300                                                # into a submenu
            foreach ($k in 1..4) { Key 0x1B 80 }
            foreach ($page in 'status.html', 'variables.html', 'controls.html', 'info.html', 'browser.html') {
                try { [void](Invoke-WebRequest -UseBasicParsing -TimeoutSec 5 "http://127.0.0.1:13579/$page"); $result.web++ } catch { }
            }
            [HuntProbe]::Key(0xB3); Start-Sleep -Milliseconds 500; [HuntProbe]::Key(0xB3)  # media play/pause, for SMTC
            Start-Sleep -Milliseconds 300
            [void][MouseRig]::PostMessage($main, 0x0112, [IntPtr]0xF020, [IntPtr]0)       # SC_MINIMIZE
            Start-Sleep -Milliseconds 600
            [void][MouseRig]::PostMessage($main, 0x0112, [IntPtr]0xF120, [IntPtr]0)       # SC_RESTORE
            Start-Sleep -Milliseconds 600
            if (($round % 5) -eq 0) {
                # explorer restarts, and TaskbarCreated makes the player add its tray icon again
                Get-Process explorer -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $proc.SessionId } | Stop-Process -Force
                Start-Sleep -Seconds 3
                if (-not (Get-Process explorer -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq $proc.SessionId })) { Start-Process explorer.exe }
                Start-Sleep -Seconds 4
                $result.explorers++
            }
            if (Test-Dead) { Note "died in round $round after the feature events"; break }
        }

        if ($j.System) {
            # system events the player handles: a mode change while playing, suspend and resume, session lock and
            # unlock, colour and theme notifications, a device change
            $rc = [HuntProbe]::SetResolution(800, 600); Start-Sleep -Milliseconds 2500
            $rc2 = [HuntProbe]::RestoreResolution(); Start-Sleep -Milliseconds 2500
            if ($rc -eq 0 -and $rc2 -eq 0) { $result.modes++ } elseif ($round -eq 1) { Note "mode change returned $rc / $rc2" }
            if (Test-Dead) { Note "died in round $round after the mode change"; break }
            [void][MouseRig]::PostMessage($main, 0x02B1, [IntPtr]7, [IntPtr]1)            # WM_WTSSESSION_CHANGE lock
            Start-Sleep -Milliseconds 800
            [void][MouseRig]::PostMessage($main, 0x02B1, [IntPtr]8, [IntPtr]1)            # unlock
            Start-Sleep -Milliseconds 800
            [HuntProbe]::BroadcastSetting('ImmersiveColorSet'); Start-Sleep -Milliseconds 400
            [void][MouseRig]::PostMessage($main, 0x0015, [IntPtr]0, [IntPtr]0)            # WM_SYSCOLORCHANGE
            [void][MouseRig]::PostMessage($main, 0x031A, [IntPtr]0, [IntPtr]0)            # WM_THEMECHANGED
            [void][MouseRig]::PostMessage($main, 0x0219, [IntPtr]7, [IntPtr]0)            # WM_DEVICECHANGE DBT_DEVNODES_CHANGED
            Start-Sleep -Milliseconds 600
            if (($round % 3) -eq 0) {
                [void][MouseRig]::PostMessage($main, 0x0218, [IntPtr]4, [IntPtr]0)        # PBT_APMSUSPEND
                Start-Sleep -Milliseconds 1500
                [void][MouseRig]::PostMessage($main, 0x0218, [IntPtr]7, [IntPtr]0)        # PBT_APMRESUMESUSPEND
                Start-Sleep -Milliseconds 1500
                $result.suspends++
            }
            $result.system++
            if (Test-Dead) { Note "died in round $round after the system events"; break }
        }

        if ($j.Drag) {
            # real OLE drops from another process, as from Explorer: onto the video, which opens the file, and
            # every other round onto the playlist, which adds it
            $sx = [MouseRig]::GetSystemMetrics(0) - 60; $sy = [MouseRig]::GetSystemMetrics(1) - 120
            $file = $clips[$round % $clips.Count]
            $r = [FileDrag]::Drop(@($file), $sx, $sy, $cx, $cy)
            if ($r -like 'Copy*' -or $r -like 'Link*' -or $r -like 'Move*') { $result.drops++ } elseif ($result.dragNotes.Count -lt 5) { $result.dragNotes += "video: $r" }
            Start-Sleep -Milliseconds ([int]$j.OpenWaitMs)
            if (Test-Dead) { Note "died in round $round after a drop on the video"; break }
            if (($round % 2) -eq 0) {
                $seen = ''
                $list = [HuntProbe]::FindVisible([uint32]$proc.Id, 'SysListView32', [ref]$seen)
                $shown = $list -ne [IntPtr]::Zero
                if (-not $shown) {
                    [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]824, [IntPtr]0)   # ID_VIEW_PLAYLIST
                    Start-Sleep -Milliseconds 1200
                    $list = [HuntProbe]::FindVisible([uint32]$proc.Id, 'SysListView32', [ref]$seen)
                }
                $lr = New-Object MouseRig+RECT
                if ($list -ne [IntPtr]::Zero -and [MouseRig]::GetWindowRect($list, [ref]$lr)) {
                    if ($round -eq 2) { Save-ScreenRegion (Join-Path $outDir 'playlist.png') 0 0 1024 768 | Out-Null }
                    $r = [FileDrag]::Drop(@($clips), $sx, $sy, [int](($lr.L + $lr.R) / 2), [int](($lr.T + $lr.B) / 2))
                    if ($r -like 'Copy*' -or $r -like 'Link*' -or $r -like 'Move*') { $result.playlistDrops++ } elseif ($result.dragNotes.Count -lt 5) { $result.dragNotes += "playlist: $r" }
                    Start-Sleep -Milliseconds 800
                } elseif ($result.dragNotes.Count -lt 5) { $result.dragNotes += "round ${round}: no visible playlist list (lists seen: $seen)" }
                if (-not $shown) { [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]824, [IntPtr]0) }
                Start-Sleep -Milliseconds 500
                if (Test-Dead) { Note "died in round $round after a drop on the playlist"; break }
            }
        }

        if ($j.Dialogs) {
            # the translated UI that window messages alone can drive: the Options sheet page by page, the
            # dialogs a WM_COMMAND opens from the main frame, the bar toggles, three context menus, the OSD
            $dlg = Open-CommandDialog 815 'options'                                     # ID_VIEW_OPTIONS
            if ($dlg -ne [IntPtr]::Zero) {
                $tree = [MouseRig]::FindChildByClass($dlg, 'SysTreeView32')
                if ($tree -eq [IntPtr]::Zero) {
                    Note 'options: no SysTreeView32 found'
                } else {
                    $pages = 0; $guard = 0
                    $item = [MouseRig]::SendMessage($tree, 0x110A, [IntPtr]0, [IntPtr]0)    # TVM_GETNEXTITEM TVGN_ROOT
                    while ($item -ne [IntPtr]::Zero -and $guard++ -lt 200) {
                        [void][MouseRig]::SendMessage($tree, 0x1102, [IntPtr]2, $item)      # TVM_EXPAND TVE_EXPAND
                        [void][MouseRig]::SendMessage($tree, 0x110B, [IntPtr]9, $item)      # TVM_SELECTITEM TVGN_CARET
                        Start-Sleep -Milliseconds 300
                        $pages++
                        # IDC_VIDRND_COMBO is only on the Output page; when it is up, so is its renderer settings
                        if ([MouseRig]::FindChild($dlg, 22060) -ne [IntPtr]::Zero) {
                            $btn = [MouseRig]::FindChild($dlg, 11120)                       # IDC_BUTTON1
                            if ($btn -ne [IntPtr]::Zero -and [MouseRig]::IsWindowEnabled($btn)) {
                                $script:knownTops = [HuntProbe]::VisibleTops([uint32]$proc.Id)
                                [void][MouseRig]::PostMessage($btn, 0x00F5, [IntPtr]0, [IntPtr]0)   # BM_CLICK
                                $sub = Wait-NewTop
                                if ($sub -ne [IntPtr]::Zero) { [void](Close-Dialog $sub 'renderer settings') }
                                else { Note 'renderer settings: no dialog appeared' }
                            } else { Note 'renderer settings button missing or disabled' }
                        }
                        $item = [MouseRig]::SendMessage($tree, 0x110A, [IntPtr]6, $item)    # TVGN_NEXTVISIBLE
                    }
                    $result.dlgPages += $pages
                    Note "options: walked $pages pages"
                }
                [void](Close-Dialog $dlg 'options')
            }
            # the other WM_COMMAND dialogs that close cleanly, in one pass each (ids from resource.h)
            foreach ($d in @(@(814, 'properties'), @(893, 'go to'), @(800, 'open file/url'), @(943, 'about'))) {
                $dlg = Open-CommandDialog $d[0] $d[1]
                [void](Close-Dialog $dlg $d[1])
                if (Test-Dead) { Note "died in round $round after $($d[1])"; break }
            }
            # add to favorites committed with IDOK, because organize favorites stays disabled (and MFC drops
            # a posted command for a disabled item) while the favorites list is empty
            $dlg = Open-CommandDialog 938 'add to favorites'
            if ($dlg -ne [IntPtr]::Zero) {
                [void][MouseRig]::PostMessage($dlg, 0x0111, [IntPtr]1, [IntPtr]0)      # WM_COMMAND IDOK
                Start-Sleep -Milliseconds 800
                if ([MouseRig]::IsWindow($dlg)) { [void](Close-Dialog $dlg 'add to favorites') }
                else { $result.dialogs++; Note 'add to favorites: committed with IDOK' }
            }
            $dlg = Open-CommandDialog 937 'organize favorites'
            [void](Close-Dialog $dlg 'organize favorites')
            if (Test-Dead) { Note "died in round $round after the favorites dialogs"; break }
            # the modeless debug shaders dialog: the command toggles it, so once to open and once to close
            $dlg = Open-CommandDialog 826 'debug shaders'                                 # ID_VIEW_DEBUGSHADERS
            if ($dlg -ne [IntPtr]::Zero) {
                [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]826, [IntPtr]0)
                Start-Sleep -Milliseconds 1200
                if ([MouseRig]::IsWindow($dlg) -and [MouseRig]::IsWindowVisible($dlg)) {
                    [void][MouseRig]::PostMessage($dlg, 0x0010, [IntPtr]0, [IntPtr]0)     # WM_CLOSE
                    Start-Sleep -Milliseconds 800
                }
                if ([MouseRig]::IsWindow($dlg) -and [MouseRig]::IsWindowVisible($dlg)) { Note 'debug shaders: still open after toggle and WM_CLOSE' }
                else { $result.dialogs++; Note 'debug shaders: closed' }
            }
            # the bars, on and off
            foreach ($b in @(@(824, 'playlist'), @(33415, 'navigation'), @(823, 'subresync'), @(825, 'capture'))) {
                [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]$b[0], [IntPtr]0)    # ID_VIEW_*
                Start-Sleep -Milliseconds 800
                [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]$b[0], [IntPtr]0)
                Start-Sleep -Milliseconds 500
                $result.bars++
                Note "bar toggled: $($b[1])"
            }
            if (Test-Dead) { Note "died in round $round after the bar toggles"; break }
            # the context menus of the playlist, the status bar timer and the seekbar
            $seen = ''
            $list = [HuntProbe]::FindVisible([uint32]$proc.Id, 'SysListView32', [ref]$seen)
            $shown = $list -ne [IntPtr]::Zero
            if (-not $shown) {
                [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]824, [IntPtr]0)      # ID_VIEW_PLAYLIST
                Start-Sleep -Milliseconds 1000
                $list = [HuntProbe]::FindVisible([uint32]$proc.Id, 'SysListView32', [ref]$seen)
            }
            if ($list -ne [IntPtr]::Zero) { Send-ContextAt $list 'playlist' }
            else { Note "playlist context: no visible list (lists seen: $seen)" }
            if (-not $shown) {
                [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]824, [IntPtr]0)
                Start-Sleep -Milliseconds 500
            }
            $statusBar = [MouseRig]::FindDescendant($main, 10021)                         # IDD_PLAYERSTATUSBAR
            if ($statusBar -ne [IntPtr]::Zero) { Send-ContextAt $statusBar 'status bar timer' -40 }
            else { Note 'status bar timer context: bar not found' }
            # the seekbar time section only shows when the status bar's does not
            # (TimeOnSeekBar=2 = when the status bar is hidden), so hide the bar first
            [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]822, [IntPtr]0)          # ID_VIEW_STATUS
            Start-Sleep -Milliseconds 800
            $seekBar = [MouseRig]::FindDescendant($main, 10022)                           # IDD_PLAYERSEEKBAR
            if ($seekBar -ne [IntPtr]::Zero) { Send-ContextAt $seekBar 'seekbar' -40 }
            else { Note 'seekbar context: bar not found' }
            [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]822, [IntPtr]0)
            Start-Sleep -Milliseconds 500
            # a few OSD messages: volume and a seek
            [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]907, [IntPtr]0)          # ID_VOLUME_UP
            Start-Sleep -Milliseconds 300
            [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]908, [IntPtr]0)          # ID_VOLUME_DOWN
            Start-Sleep -Milliseconds 300
            [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]902, [IntPtr]0)          # ID_PLAY_SEEKFORWARDMED
            Start-Sleep -Milliseconds 300
            $result.osd++
            if (Test-Dead) { Note "died in round $round after the dialogs sweep"; break }
        }

        if (-not $j.NoReload) {
            Send-Metrics; $result.reloads++
            Start-Sleep -Milliseconds 400
            if (Test-Dead) { Note "died in round $round after the reload"; break }
        }

        if ($clips.Count -gt 1 -and ($round % [int]$j.OpenEvery) -eq 0) {
            # handed to the running instance, which closes the current graph and builds the next
            $next = $clips[$round % $clips.Count]
            Start-Process -FilePath $j.Exe -ArgumentList "`"$next`"" | Out-Null
            $result.opens++
            Start-Sleep -Milliseconds ([int]$j.OpenWaitMs)
            if (Test-Dead) { Note "died in round $round after opening $next"; break }
        }
        $result.rounds = $round
    }

    if (-not (Test-Dead)) {
        $result.diedInRound = 'exit'
        $result.exitMode = "$($j.ExitMode)"
        switch ("$($j.ExitMode)") {
            'fullscreen' {   # Alt+Enter, then close from fullscreen
                [void][MouseRig]::MoveTo($cx, $cy); [void][MouseRig]::Click(); Start-Sleep -Milliseconds 300
                [HuntProbe]::Chord(0x12, 0x0D); Start-Sleep -Milliseconds 2000
                [void][MouseRig]::PostMessage($main, 0x0010, [IntPtr]0, [IntPtr]0)
            }
            'menu' {         # the popup open, then WM_CLOSE arrives inside its modal loop
                [void][MouseRig]::MoveTo($cx, $cy); Start-Sleep -Milliseconds 150
                [void][MouseRig]::ClickRight(); Start-Sleep -Milliseconds 500
                Key 0x28; Key 0x27 400                                                   # File open as well
                [void][MouseRig]::PostMessage($main, 0x0010, [IntPtr]0, [IntPtr]0)
            }
            'altf4' {
                [void][MouseRig]::MoveTo($cx, $cy); [void][MouseRig]::Click(); Start-Sleep -Milliseconds 300
                [HuntProbe]::Chord(0x12, 0x73)
            }
            'command' {      # File > Exit
                [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]816, [IntPtr]0)                    # ID_FILE_EXIT
            }
            'stopped' {      # stop and close the file first, then exit
                [void][MouseRig]::PostMessage($main, 0x0111, [IntPtr]803, [IntPtr]0)      # ID_FILE_CLOSEMEDIA
                Start-Sleep -Milliseconds 1500
                [void][MouseRig]::PostMessage($main, 0x0010, [IntPtr]0, [IntPtr]0)
            }
            default { [void][MouseRig]::PostMessage($main, 0x0010, [IntPtr]0, [IntPtr]0) }
        }
        for ($i = 0; $i -lt 120; $i++) { Start-Sleep -Milliseconds 500; if (Test-Dead) { break } }
        if (-not (Test-Dead)) { $result.error = 'the player did not close' }
    }
    $proc.Refresh()
    if ($proc.HasExited) { $result.exited = $true; $result.exitCode = $proc.ExitCode }
    if ($result.exited -and $result.exitCode -eq 0) { $result.diedInRound = $null }
} catch {
    $result.error = "$_ at line $($_.InvocationInfo.ScriptLineNumber)"
}
$result | ConvertTo-Json -Depth 4 | Set-Content (Join-Path $outDir 'result.json')
