# Dot-sourced on the target by a mouse case script. Real mouse input through SendInput, and the small set of
# window helpers a case needs to aim it and to record what happened. Windows PowerShell 5.1, which is what a
# guest has; it must run in the console session (an interactive scheduled task), because SendInput reaches the
# desktop of the session it is called from and nothing else.
#
# Why real input and not posted messages: a posted WM_MOUSEMOVE goes to whichever window it is addressed to,
# whatever holds the capture, and it is queued wherever the sender happened to put it. Capture, leave tracking
# and the order input and paint messages arrive in are exactly what hover bugs depend on, and all three are only
# what Windows really does when the input comes from the input queue.

Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Text;
using System.Collections.Generic;
using System.Runtime.InteropServices;
public class MouseRig {
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
  [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
  [StructLayout(LayoutKind.Sequential)] public struct COMBOBOXINFO {
    public int cbSize; public RECT rcItem; public RECT rcButton; public int stateButton;
    public IntPtr hwndCombo, hwndItem, hwndList;
  }
  [StructLayout(LayoutKind.Sequential)] public struct GUITHREADINFO {
    public int cbSize; public int flags;
    public IntPtr hwndActive, hwndFocus, hwndCapture, hwndMenuOwner, hwndMoveSize, hwndCaret;
    public RECT rcCaret;
  }
  [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT {
    public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr dwExtraInfo;
  }
  // 40 bytes on x64. SendInput rejects the call outright if the size is wrong, and moves nothing.
  [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public MOUSEINPUT mi; }
  [StructLayout(LayoutKind.Sequential)] public struct KEYBDINPUT {
    public ushort wVk, wScan; public uint dwFlags, time; public IntPtr dwExtraInfo;
  }
  // The keyboard arm of the INPUT union is smaller than the mouse arm, but SendInput still wants
  // sizeof(INPUT), so the size is pinned to the same 40 bytes.
  [StructLayout(LayoutKind.Sequential, Size=40)] public struct KEYINPUT { public uint type; public KEYBDINPUT ki; }

  [DllImport("user32.dll")] public static extern uint SendInput(uint n, INPUT[] inputs, int size);
  [DllImport("user32.dll")] public static extern uint SendInput(uint n, KEYINPUT[] inputs, int size);
  [DllImport("user32.dll")] public static extern uint MapVirtualKey(uint vk, uint mapType);
  [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);
  [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr h);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern IntPtr SendMessageW(IntPtr h, uint m, IntPtr w, StringBuilder l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern bool GetComboBoxInfo(IntPtr h, ref COMBOBOXINFO i);
  [DllImport("user32.dll")] public static extern bool GetGUIThreadInfo(uint tid, ref GUITHREADINFO g);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] public static extern IntPtr GetParent(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindowEnabled(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool GetClientRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr h, ref POINT p);
  [DllImport("user32.dll")] public static extern bool RedrawWindow(IntPtr h, IntPtr r, IntPtr rgn, uint flags);
  [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT p);
  [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
  [DllImport("kernel32.dll")] static extern IntPtr VirtualAllocEx(IntPtr p, IntPtr a, IntPtr size, uint type, uint protect);
  [DllImport("kernel32.dll")] static extern bool VirtualFreeEx(IntPtr p, IntPtr a, IntPtr size, uint type);
  [DllImport("kernel32.dll")] static extern bool WriteProcessMemory(IntPtr p, IntPtr a, int[] b, IntPtr n, out IntPtr w);
  [DllImport("kernel32.dll")] static extern bool ReadProcessMemory(IntPtr p, IntPtr a, int[] b, IntPtr n, out IntPtr r);
  [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
  public delegate bool EnumProc(IntPtr h, IntPtr p);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr p);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr parent, EnumProc cb, IntPtr p);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);

  public static string ClassOf(IntPtr h) { StringBuilder sb = new StringBuilder(256); GetClassName(h, sb, 256); return sb.ToString(); }
  public static string TitleOf(IntPtr h) { StringBuilder sb = new StringBuilder(256); GetWindowText(h, sb, 256); return sb.ToString(); }

  // First visible top-level window of the process matching class and/or title ("" = any). Every lookup is by
  // process id: more than one player can be on a desktop.
  public static IntPtr FindTop(uint pid, string cls, string title) {
    IntPtr found = IntPtr.Zero;
    EnumWindows(delegate(IntPtr h, IntPtr l) {
      uint wp; GetWindowThreadProcessId(h, out wp);
      if (wp != pid || !IsWindowVisible(h)) return true;
      if (!string.IsNullOrEmpty(cls) && ClassOf(h) != cls) return true;
      if (!string.IsNullOrEmpty(title) && TitleOf(h) != title) return true;
      found = h; return false;
    }, IntPtr.Zero);
    return found;
  }
  // A visible descendant with the given control id.
  public static IntPtr FindChild(IntPtr root, int id) {
    IntPtr found = IntPtr.Zero;
    EnumChildWindows(root, delegate(IntPtr h, IntPtr l) {
      if (GetDlgCtrlID(h) == id && IsWindowVisible(h)) { found = h; return false; }
      return true;
    }, IntPtr.Zero);
    return found;
  }
  // A descendant with the given control id, visible or not. Some cases assert that a control is
  // hidden, so visibility must not be part of the lookup.
  public static IntPtr FindDescendant(IntPtr root, int id) {
    IntPtr found = IntPtr.Zero;
    EnumChildWindows(root, delegate(IntPtr h, IntPtr l) {
      if (GetDlgCtrlID(h) == id) { found = h; return false; }
      return true;
    }, IntPtr.Zero);
    return found;
  }
  // A descendant of the given window class, visible or not.
  public static IntPtr FindChildByClass(IntPtr root, string cls) {
    IntPtr found = IntPtr.Zero;
    EnumChildWindows(root, delegate(IntPtr h, IntPtr l) {
      if (ClassOf(h) == cls) { found = h; return false; }
      return true;
    }, IntPtr.Zero);
    return found;
  }
  // The class of the window under a screen point. Not where input goes (see the README), but what a
  // record needs to show the pointer was where the case meant it to be.
  public static string ClassAt(int x, int y) {
    POINT p = new POINT(); p.X = x; p.Y = y;
    IntPtr h = WindowFromPoint(p);
    return h == IntPtr.Zero ? "" : ClassOf(h);
  }
  // A list view row of another process, in screen coordinates: LVM_GETITEMRECT takes a pointer, so the
  // RECT is allocated in the list's process for the call. code is LVIR_BOUNDS (0), LVIR_ICON (1) or
  // LVIR_LABEL (2). An empty rect when the row does not exist.
  public static RECT ListItemRect(IntPtr list, int item, int code) {
    RECT r = new RECT();
    uint pid; GetWindowThreadProcessId(list, out pid);
    IntPtr hp = OpenProcess(0x0008 | 0x0010 | 0x0020 | 0x0400, false, pid);   // VM_OPERATION|VM_READ|VM_WRITE|QUERY_INFORMATION
    if (hp == IntPtr.Zero) return r;
    IntPtr mem = VirtualAllocEx(hp, IntPtr.Zero, (IntPtr)16, 0x3000, 4);      // MEM_COMMIT|MEM_RESERVE, PAGE_READWRITE
    int[] buf = new int[] { code, 0, 0, 0 }; IntPtr n;
    IntPtr ok = IntPtr.Zero;
    if (mem != IntPtr.Zero) {
      WriteProcessMemory(hp, mem, buf, (IntPtr)16, out n);
      ok = SendMessage(list, 0x100E, (IntPtr)item, mem);                           // LVM_GETITEMRECT
      ReadProcessMemory(hp, mem, buf, (IntPtr)16, out n);
      VirtualFreeEx(hp, mem, IntPtr.Zero, 0x8000);
    }
    CloseHandle(hp);
    if (ok == IntPtr.Zero) return r;
    POINT a = new POINT(); a.X = buf[0]; a.Y = buf[1]; POINT b = new POINT(); b.X = buf[2]; b.Y = buf[3];
    ClientToScreen(list, ref a); ClientToScreen(list, ref b);
    r.L = a.X; r.T = a.Y; r.R = b.X; r.B = b.Y;
    return r;
  }
  // A list view cell's text from another process: LVM_GETITEMTEXTW fills a buffer the LVITEMW points at, so
  // both are allocated in the list's process. Works for an owner-data list too, whose parent copies the text
  // into that buffer on LVN_GETDISPINFO. null when the process cannot be opened.
  [DllImport("kernel32.dll")] static extern bool WriteProcessMemory(IntPtr p, IntPtr a, byte[] b, IntPtr n, out IntPtr w);
  [DllImport("kernel32.dll")] static extern bool ReadProcessMemory(IntPtr p, IntPtr a, byte[] b, IntPtr n, out IntPtr r);
  public static string ListItemText(IntPtr list, int item, int sub) {
    uint pid; GetWindowThreadProcessId(list, out pid);
    IntPtr hp = OpenProcess(0x0008 | 0x0010 | 0x0020 | 0x0400, false, pid);
    if (hp == IntPtr.Zero) return null;
    const int itemSize = 88, chars = 520;                                           // sizeof(LVITEMW) on x64
    IntPtr mem = VirtualAllocEx(hp, IntPtr.Zero, (IntPtr)(itemSize + chars * 2), 0x3000, 4);
    string s = null;
    if (mem != IntPtr.Zero) {
      byte[] lv = new byte[itemSize]; IntPtr n;
      BitConverter.GetBytes(1).CopyTo(lv, 0);                                       // mask = LVIF_TEXT
      BitConverter.GetBytes(item).CopyTo(lv, 4);
      BitConverter.GetBytes(sub).CopyTo(lv, 8);
      BitConverter.GetBytes(mem.ToInt64() + itemSize).CopyTo(lv, 24);              // pszText
      BitConverter.GetBytes(chars).CopyTo(lv, 32);                                  // cchTextMax
      WriteProcessMemory(hp, mem, lv, (IntPtr)itemSize, out n);
      int len = SendMessage(list, 0x1073, (IntPtr)item, mem).ToInt32();             // LVM_GETITEMTEXTW
      byte[] text = new byte[chars * 2];
      ReadProcessMemory(hp, (IntPtr)(mem.ToInt64() + itemSize), text, (IntPtr)text.Length, out n);
      s = Encoding.Unicode.GetString(text, 0, Math.Max(0, Math.Min(len, chars - 1)) * 2);
      VirtualFreeEx(hp, mem, IntPtr.Zero, 0x8000);
    }
    CloseHandle(hp);
    return s;
  }
  // Every row's first column, in order.
  public static string[] ListItems(IntPtr list) {
    int count = SendMessage(list, 0x1004, IntPtr.Zero, IntPtr.Zero).ToInt32();    // LVM_GETITEMCOUNT
    List<string> l = new List<string>();
    for (int i = 0; i < count; i++) l.Add(ListItemText(list, i, 0));
    return l.ToArray();
  }
  // A RECT another process's control fills in for a message that takes a pointer to one in lParam, such
  // as TBM_GETTHUMBRECT (0x0419) or TBM_GETCHANNELRECT (0x041A). In the control's client coordinates, as
  // the message returns it; an empty rect when the process cannot be opened.
  public static RECT RemoteRect(IntPtr h, uint msg, IntPtr wParam) {
    RECT r = new RECT();
    uint pid; GetWindowThreadProcessId(h, out pid);
    IntPtr hp = OpenProcess(0x0008 | 0x0010 | 0x0020 | 0x0400, false, pid);   // VM_OPERATION|VM_READ|VM_WRITE|QUERY_INFORMATION
    if (hp == IntPtr.Zero) return r;
    IntPtr mem = VirtualAllocEx(hp, IntPtr.Zero, (IntPtr)16, 0x3000, 4);      // MEM_COMMIT|MEM_RESERVE, PAGE_READWRITE
    int[] buf = new int[4]; IntPtr n;
    if (mem != IntPtr.Zero) {
      WriteProcessMemory(hp, mem, buf, (IntPtr)16, out n);
      SendMessage(h, msg, wParam, mem);
      ReadProcessMemory(hp, mem, buf, (IntPtr)16, out n);
      VirtualFreeEx(hp, mem, IntPtr.Zero, 0x8000);
    }
    CloseHandle(hp);
    r.L = buf[0]; r.T = buf[1]; r.R = buf[2]; r.B = buf[3];
    return r;
  }
  // Which window holds the mouse capture on the thread that owns h.
  public static IntPtr CaptureOf(IntPtr h) {
    uint pid; uint tid = GetWindowThreadProcessId(h, out pid);
    GUITHREADINFO g = new GUITHREADINFO(); g.cbSize = Marshal.SizeOf(typeof(GUITHREADINFO));
    return GetGUIThreadInfo(tid, ref g) ? g.hwndCapture : IntPtr.Zero;
  }
  // Which window holds the keyboard focus on the thread that owns h.
  public static IntPtr FocusOf(IntPtr h) {
    uint pid; uint tid = GetWindowThreadProcessId(h, out pid);
    GUITHREADINFO g = new GUITHREADINFO(); g.cbSize = Marshal.SizeOf(typeof(GUITHREADINFO));
    return GetGUIThreadInfo(tid, ref g) ? g.hwndFocus : IntPtr.Zero;
  }

  const uint MOVE = 0x0001, LDOWN = 0x0002, LUP = 0x0004, RDOWN = 0x0008, RUP = 0x0010, WHEEL = 0x0800, ABSOLUTE = 0x8000;
  static INPUT Ev(uint flags, int x, int y) {
    INPUT i = new INPUT(); i.type = 0;
    i.mi.dwFlags = flags;
    if ((flags & MOVE) != 0) {
      int cx = GetSystemMetrics(0), cy = GetSystemMetrics(1);
      i.mi.dx = (int)(((long)x * 65535) / (cx - 1));
      i.mi.dy = (int)(((long)y * 65535) / (cy - 1));
    }
    return i;
  }
  static uint Send(List<INPUT> l) { INPUT[] a = l.ToArray(); return SendInput((uint)a.Length, a, Marshal.SizeOf(typeof(INPUT))); }
  public static uint MoveTo(int x, int y) { List<INPUT> l = new List<INPUT>(); l.Add(Ev(MOVE | ABSOLUTE, x, y)); return Send(l); }
  public static uint Click() { List<INPUT> l = new List<INPUT>(); l.Add(Ev(LDOWN, 0, 0)); l.Add(Ev(LUP, 0, 0)); return Send(l); }
  public static uint ClickRight() { List<INPUT> l = new List<INPUT>(); l.Add(Ev(RDOWN, 0, 0)); l.Add(Ev(RUP, 0, 0)); return Send(l); }
  // The left button's two halves on their own, for a drag or a press held while the pointer moves.
  public static uint ButtonDown() { List<INPUT> l = new List<INPUT>(); l.Add(Ev(LDOWN, 0, 0)); return Send(l); }
  public static uint ButtonUp() { List<INPUT> l = new List<INPUT>(); l.Add(Ev(LUP, 0, 0)); return Send(l); }
  // One wheel event at the pointer; 120 is one notch, negative is towards the user. It arrives through the
  // input queue, so a WH_MOUSE hook in the target sees it, which a posted WM_MOUSEWHEEL never passes.
  public static uint Wheel(int delta) {
    INPUT i = new INPUT(); i.type = 0; i.mi.dwFlags = WHEEL; i.mi.mouseData = unchecked((uint)delta);
    List<INPUT> l = new List<INPUT>(); l.Add(i); return Send(l);
  }
  // One real key press (down, up) with the scan code the layout would produce, as a hand would type it.
  public static uint KeyPress(ushort vk) {
    KEYINPUT d = new KEYINPUT(); d.type = 1; d.ki.wVk = vk; d.ki.wScan = (ushort)MapVirtualKey(vk, 0);
    KEYINPUT u = d; u.ki.dwFlags = 0x0002;   // KEYEVENTF_KEYUP
    KEYINPUT[] a = new KEYINPUT[] { d, u };
    return SendInput(2, a, Marshal.SizeOf(typeof(KEYINPUT)));
  }
  // A key pressed with a modifier held (0x10 Shift, 0x11 Ctrl, 0x12 Alt), all four halves in one call so
  // nothing runs between them: Shift+C gives the focused window WM_KEYDOWN VK_SHIFT, then 'C' and WM_CHAR 'C',
  // as a hand typing a capital does. KeyText sends VK_PACKET instead and never touches the shift state.
  public static uint KeyPressWith(ushort modVk, ushort vk) {
    KEYINPUT md = new KEYINPUT(); md.type = 1; md.ki.wVk = modVk; md.ki.wScan = (ushort)MapVirtualKey(modVk, 0);
    KEYINPUT mu = md; mu.ki.dwFlags = 0x0002;
    KEYINPUT d = new KEYINPUT(); d.type = 1; d.ki.wVk = vk; d.ki.wScan = (ushort)MapVirtualKey(vk, 0);
    KEYINPUT u = d; u.ki.dwFlags = 0x0002;
    KEYINPUT[] a = new KEYINPUT[] { md, d, u, mu };
    return SendInput(4, a, Marshal.SizeOf(typeof(KEYINPUT)));
  }
  // Text typed as real key presses, one character at a time with KEYEVENTF_UNICODE, so punctuation such as
  // braces and dashes needs no layout or shift state. The focused window gets WM_KEYDOWN VK_PACKET and the
  // WM_CHAR from the input queue, as it would from an IME.
  public static uint KeyText(string s) {
    uint sent = 0;
    foreach (char c in s) {
      KEYINPUT d = new KEYINPUT(); d.type = 1; d.ki.wVk = 0; d.ki.wScan = c; d.ki.dwFlags = 0x0004;   // KEYEVENTF_UNICODE
      KEYINPUT u = d; u.ki.dwFlags = 0x0004 | 0x0002;                                                   // | KEYEVENTF_KEYUP
      sent += SendInput(2, new KEYINPUT[] { d, u }, Marshal.SizeOf(typeof(KEYINPUT)));
      System.Threading.Thread.Sleep(30);
    }
    return sent;
  }
  // The click and the move after it injected in one call, so nothing can run in between.
  public static uint ClickThenMove(int x, int y) {
    List<INPUT> l = new List<INPUT>(); l.Add(Ev(LDOWN, 0, 0)); l.Add(Ev(LUP, 0, 0)); l.Add(Ev(MOVE | ABSOLUTE, x, y)); return Send(l);
  }
}
'@
[void][MouseRig]::SetProcessDPIAware()

# Glide rather than teleport: the pointer crosses the pixels a hand would, and windows on the way see it pass.
function Move-PointerGlide {
    param([int] $X, [int] $Y, [int] $Steps = 6, [int] $StepMs = 15)
    $p = New-Object MouseRig+POINT
    [void][MouseRig]::GetCursorPos([ref]$p)
    for ($i = 1; $i -le $Steps; $i++) {
        [void][MouseRig]::MoveTo([int]($p.X + ($X - $p.X) * $i / $Steps), [int]($p.Y + ($Y - $p.Y) * $i / $Steps))
        if ($StepMs -gt 0) { Start-Sleep -Milliseconds $StepMs }
    }
}

function Get-PointerPosition {
    $p = New-Object MouseRig+POINT
    [void][MouseRig]::GetCursorPos([ref]$p)
    $p
}

# The screen itself, not the window's own drawing: what a person would see, including popups over it.
function Save-ScreenRegion {
    param([string] $Path, [int] $Left, [int] $Top, [int] $Right, [int] $Bottom)
    $w = $Right - $Left; $h = $Bottom - $Top
    $bmp = New-Object System.Drawing.Bitmap $w, $h
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($Left, $Top, 0, 0, (New-Object System.Drawing.Size $w, $h))
    $g.Dispose()
    $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
}

# A window's part of the screen, clipped to the screen; the whole screen when too little of the window is on
# it (a panel auto-hidden off the edge, or a window dragged off). Returns the region captured, which is what
# maps a screen point to a pixel of the capture.
function Save-WindowShot {
    param([string] $Path, [IntPtr] $Hwnd)
    $sw = [MouseRig]::GetSystemMetrics(0); $sh = [MouseRig]::GetSystemMetrics(1)
    $r = New-Object MouseRig+RECT
    [void][MouseRig]::GetWindowRect($Hwnd, [ref]$r)
    $L = [Math]::Max(0, $r.L); $T = [Math]::Max(0, $r.T); $R = [Math]::Min($sw, $r.R); $B = [Math]::Min($sh, $r.B)
    if ($R - $L -lt 50 -or $B - $T -lt 50) { $L = 0; $T = 0; $R = $sw; $B = $sh }
    Save-ScreenRegion $Path $L $T $R $B
    @{ L = $L; T = $T; R = $R; B = $B }
}

function Get-WindowTextOf {
    param([IntPtr] $Hwnd)
    $sb = New-Object System.Text.StringBuilder 512
    [void][MouseRig]::SendMessageW($Hwnd, 0x000D, [IntPtr]512, $sb)      # WM_GETTEXT
    $sb.ToString()
}

# Start the program and return the window to work in: its top-level window of the given class, or, when
# -PostCommand is given, the dialog with -DialogTitle that the command opens (MPC-HC: 815 opens Options).
function Start-TargetWindow {
    param([string] $Exe, [string] $ArgumentLine, [string] $TopClass, [int] $PostCommand = 0, [string] $DialogTitle = '')
    if ($ArgumentLine) { $proc = Start-Process -FilePath $Exe -ArgumentList $ArgumentLine -PassThru }
    else { $proc = Start-Process -FilePath $Exe -PassThru }
    $procId = [uint32]$proc.Id
    $top = [IntPtr]::Zero
    for ($i = 0; $i -lt 80 -and $top -eq [IntPtr]::Zero; $i++) {
        Start-Sleep -Milliseconds 250
        $top = [MouseRig]::FindTop($procId, $TopClass, '')
    }
    if ($top -eq [IntPtr]::Zero) { throw "no top-level window of class '$TopClass' appeared" }
    Start-Sleep -Milliseconds 1500
    $root = $top
    if ($PostCommand) {
        # Re-posting until the dialog appears doubles as the wait for the program to be ready for commands.
        for ($i = 0; $i -lt 25 -and $root -eq $top; $i++) {
            [void][MouseRig]::PostMessage($top, 0x0111, [IntPtr]$PostCommand, [IntPtr]0)
            Start-Sleep -Milliseconds 800
            $dlg = [MouseRig]::FindTop($procId, '', $DialogTitle)
            if ($dlg -ne [IntPtr]::Zero) { $root = $dlg }
        }
        if ($root -eq $top) { throw "dialog '$DialogTitle' never appeared" }
        Start-Sleep -Milliseconds 1200
    }
    # Near the top-left, so a list drops downward and stays on a small guest screen.
    [void][MouseRig]::SetWindowPos($root, [IntPtr]::Zero, 40, 40, 0, 0, 0x0001 -bor 0x0004 -bor 0x0010)
    Start-Sleep -Milliseconds 400
    $wr = New-Object MouseRig+RECT
    [void][MouseRig]::GetWindowRect($root, [ref]$wr)
    # A real click on the caption makes it the foreground window the way a user would.
    [void][MouseRig]::MoveTo($wr.L + 120, $wr.T + 12); Start-Sleep -Milliseconds 200
    [void][MouseRig]::Click(); Start-Sleep -Milliseconds 400
    [pscustomobject]@{ Process = $proc; Root = $root; Rect = $wr; Foreground = ([MouseRig]::GetForegroundWindow() -eq $root) }
}

# A real OLE drag of files (CF_HDROP) from a window of our own to a point on the screen: what Explorer does
# when a user drags files onto the player. The player's drop targets are COleDropTargets, which a posted
# WM_DROPFILES never reaches, so this is the only way to drive them.
#
# ole32's drag loop runs on the thread that calls DoDragDrop and reads the mouse through a window it captures
# with; capture only works for the foreground thread, and the loop only sees input that window is sent. So the
# source is a small topmost form on an STA thread of its own: it is brought to the foreground, the real left
# button goes down on it, and DoDragDrop starts from there, while a background thread glides the pointer to the
# target, hovers so the target sees DragOver, and lets the button go. Pressing the button over the target
# instead activates the target and the drag never starts. With -Ctrl, Ctrl goes down before the button and up
# after the drop, since the source's QueryContinueDrag and the target's dwKeyState both read the live state.
#
# The result counts the source's own callbacks: a drag that ole32 never ran has QueryContinue 0, which is the
# difference between "the player ignored the drop" and "nothing was dropped".
Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing @'
using System;
using System.Threading;
using System.Drawing;
using System.Windows.Forms;
using System.Runtime.InteropServices;
public class DragResult {
  public bool Foreground; public bool MouseDown; public bool Finished; public int Effect = -1;
  public int QueryContinue; public int Feedback; public string UnderTarget = ""; public string Error = "";
}
public static class DragRig {
  [StructLayout(LayoutKind.Sequential)] struct MI { public int dx, dy; public uint data, flags, time; public IntPtr extra; }
  [StructLayout(LayoutKind.Sequential)] struct IN { public uint type; public MI mi; }
  [StructLayout(LayoutKind.Sequential)] struct KI { public ushort vk, scan; public uint flags, time; public IntPtr extra; }
  [StructLayout(LayoutKind.Sequential, Size=40)] struct KIN { public uint type; public KI ki; }
  [StructLayout(LayoutKind.Sequential)] struct PT { public int X, Y; }
  [DllImport("user32.dll")] static extern uint SendInput(uint n, IN[] i, int size);
  [DllImport("user32.dll")] static extern uint SendInput(uint n, KIN[] i, int size);
  [DllImport("user32.dll")] static extern uint MapVirtualKey(uint vk, uint t);
  [DllImport("user32.dll")] static extern int GetSystemMetrics(int i);
  [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr h);
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(PT p);
  [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr h, System.Text.StringBuilder s, int n);

  static void Mouse(uint flags, int x, int y) {
    IN i = new IN(); i.mi.flags = flags;
    if ((flags & 0x8000) != 0) {
      i.mi.dx = (int)(((long)x * 65535) / (GetSystemMetrics(0) - 1));
      i.mi.dy = (int)(((long)y * 65535) / (GetSystemMetrics(1) - 1));
    }
    SendInput(1, new IN[] { i }, Marshal.SizeOf(typeof(IN)));
  }
  static void MoveTo(int x, int y) { Mouse(0x0001 | 0x8000, x, y); }
  static void Key(ushort vk, bool up) {
    KIN k = new KIN(); k.type = 1; k.ki.vk = vk; k.ki.scan = (ushort)MapVirtualKey(vk, 0); k.ki.flags = up ? 2u : 0u;
    SendInput(1, new KIN[] { k }, Marshal.SizeOf(typeof(KIN)));
  }
  static void Pump(int ms) { DateTime end = DateTime.Now.AddMilliseconds(ms); while (DateTime.Now < end) { Application.DoEvents(); Thread.Sleep(10); } }
  static string ClassAt(int x, int y) {
    PT p = new PT(); p.X = x; p.Y = y; System.Text.StringBuilder sb = new System.Text.StringBuilder(256);
    GetClassName(WindowFromPoint(p), sb, 256); return sb.ToString();
  }

  // files: absolute paths. (sx, sy): where the source window sits, away from the target. (tx, ty): the drop
  // point. hoverMs: how long the pointer moves about over the target before the button goes up.
  public static DragResult DragFiles(string[] files, int sx, int sy, int tx, int ty, bool ctrl, int hoverMs, int timeoutMs) {
    DragResult r = new DragResult();
    Thread t = new Thread(delegate() {
      try { Run(r, files, sx, sy, tx, ty, ctrl, hoverMs); } catch (Exception e) { r.Error = e.Message; }
    });
    t.SetApartmentState(ApartmentState.STA); t.IsBackground = true; t.Start();
    if (!t.Join(timeoutMs)) {
      r.Error = "DoDragDrop did not return within " + timeoutMs + " ms";
      Mouse(0x0004, 0, 0); if (ctrl) Key(0x11, true);
    }
    return r;
  }

  static void Run(DragResult r, string[] files, int sx, int sy, int tx, int ty, bool ctrl, int hoverMs) {
    Form f = new Form();
    f.FormBorderStyle = FormBorderStyle.None; f.StartPosition = FormStartPosition.Manual; f.ShowInTaskbar = false;
    f.TopMost = true; f.BackColor = Color.DarkOrange; f.Bounds = new Rectangle(sx - 60, sy - 40, 120, 80);
    f.MouseDown += delegate { r.MouseDown = true; };
    f.QueryContinueDrag += delegate { r.QueryContinue++; };
    f.GiveFeedback += delegate { r.Feedback++; };
    f.Show(); Pump(300);
    SetForegroundWindow(f.Handle); Pump(300);
    r.Foreground = GetForegroundWindow() == f.Handle;
    MoveTo(sx, sy); Pump(200);
    if (ctrl) { Key(0x11, false); Pump(100); }
    Mouse(0x0002, 0, 0);
    for (int i = 0; i < 100 && !r.MouseDown; i++) Pump(10);

    Thread glide = new Thread(delegate() {
      Thread.Sleep(250);
      // the first few pixels are what tells ole32 a drag has begun
      for (int i = 1; i <= 30; i++) { MoveTo(sx + (tx - sx) * i / 30, sy + (ty - sy) * i / 30); Thread.Sleep(25); }
      for (int i = 0; i < hoverMs / 100; i++) { MoveTo(tx + (i % 2), ty + (i % 2)); Thread.Sleep(100); }
      MoveTo(tx, ty); Thread.Sleep(100);
      r.UnderTarget = ClassAt(tx, ty);
      Mouse(0x0004, 0, 0);
    });
    glide.IsBackground = true; glide.Start();

    DataObject data = new DataObject();
    data.SetData(DataFormats.FileDrop, files);
    r.Effect = (int)f.DoDragDrop(data, DragDropEffects.Copy | DragDropEffects.Move | DragDropEffects.Link);
    r.Finished = true;
    glide.Join(2000);
    if (ctrl) Key(0x11, true);
    f.Close(); f.Dispose();
  }
}
'@

# One drag of -Files from a source window at (-FromX, -FromY) to (-ToX, -ToY). Returns the DragResult.
function Invoke-FileDrag {
    param([string[]] $Files, [int] $FromX, [int] $FromY, [int] $ToX, [int] $ToY, [switch] $Ctrl, [int] $HoverMs = 800, [int] $TimeoutMs = 20000)
    [DragRig]::DragFiles($Files, $FromX, $FromY, $ToX, $ToY, [bool]$Ctrl, $HoverMs, $TimeoutMs)
}
