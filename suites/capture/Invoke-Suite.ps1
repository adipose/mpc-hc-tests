<#
.SYNOPSIS
    The capture suite: analog capture (File > Open Device) driven through the
    capture bar, with the result read back from the file it recorded.

.DESCRIPTION
    Opens the first DirectShow video capture device and an audio capture device
    on the machine the suite runs on, then drives the capture bar the way a user
    does: Record, wait, Stop; or change the video dimension repeatedly. The
    assertions read the AVI header the recording produced and the player's
    responsiveness, not pixels.

    Cases:

      record-with-previews   Record Video + Record Audio with both previews on,
                             AVI, 6 s. The AVI must carry exactly one video and
                             one audio stream and its video must run most of
                             the 6 s. Guards clsid2/mpc-hc#4285: the audio
                             preview pin used to be rendered after the mux was
                             in the graph, got attached to the mux's spare
                             input, and the mux then waited on that phantom
                             stream forever (0.48 s file, two audio streams).

      resolution-changes     Select the next video dimension four times while
                             previewing. Each change rebuilds the graph; the
                             player must answer every one and close cleanly.
                             The rebuild path of clsid2/mpc-hc#4280.

      record-camera-audio    record-with-previews with no audio device
                             configured, so the player takes audio from the
                             video device's own audio pin (CMainFrame::
                             OpenCapture's m_pAudCap = m_pVidCap, a capture
                             card such as the #4280 reporter's HVR-2250).
                             Both streams must run most of the 6 s. Skipped
                             when the video device has no audio output pin.

      preview-with-mpcvr     Preview with MPC Video Renderer as the output
                             renderer. Since clsid2/mpc-hc#4494 capture uses
                             it from MPCVR 0.11.3 (270018c359 had replaced it
                             with EVR-CP): then it must connect, and with an
                             older MPCVR it must not be in the graph. Either
                             way no crash, and the player must close (unfixed
                             2.8.2 hung, #4280). The two cases below expect
                             MPCVR the same way. Skipped without MPCVR\ beside
                             the player.

      preview-mpcvr-sd       The #2424/#2737 crash: open the device at YUY2
                             720x576 with MPCVR. MPCVR must connect to the
                             Smart Tee, report no crash, and the frame number
                             must advance. Fails with MPCVR before 0.8 only on
                             a GPU that pads the row pitch (not the Hyper-V
                             guests). Skipped without MPCVR\ beside the
                             player or without that format on the device.

      preview-mpcvr-cropalign  The kswdmcap.ax divide-by-zero (DrDump problem
                             793646): set the camera's format table to YUY2
                             704x576 with CropAlign 0 and an empty rcSource,
                             like the devices that hit it, and open it there
                             with MPCVR; as preview-mpcvr-sd. MPCVR 0.11.1
                             fails it on a GPU that pads the row. Skipped
                             without MPCVR, or without vcamprobe (VCameraProbe,
                             default C:\vcamera\vcamprobe.exe) or a camera
                             that takes a format table.

      mpcvr-capture-pin-cropalign  The same crash with MPCVR straight on the
                             capture pin, as for a device with its own preview
                             pin. The player can't build that graph with
                             avs-vcamera, so vcamprobe does, with the MPCVR the
                             player would use. MPCVR from 0.11.3 must not
                             crash; an older one crashes, which passes, since
                             the player refuses it in capture. Skipped as
                             preview-mpcvr-cropalign.

      bar-float-redock      Float and re-dock the capture bar, the last time
                             with no queued message reaching the bar between
                             dock and float, then close its floating frame.
                             The hide flag must reach the ini and the player
                             must close cleanly. Up to 652dfb716f the new frame
                             was never subclassed in that sequence, so its
                             close was not remembered (state the code relied
                             on, not a crash; see the case).

      record-mkv             Record to Matroska for -MkvSeconds and walk the
                             Segment: one Info, one Tracks, every SeekHead
                             entry on an element of its ID. Guards ledger
                             149, where a SeekHead too big for its reserved
                             Void was written over Info and Tracks, and the
                             gap after a SeekHead that fitted could be left
                             as bare filler; README says how to reach both
                             with a test build.

      saved-type-stale-punk  Open the device once so the capture dialog saves
                             its media type, plant a pUnk in the saved raw
                             AM_MEDIA_TYPE, and open again: the player must
                             survive. Guards ledger 52, where LoadMediaType
                             kept the pointer and DeleteMediaType called
                             Release on it.

    No rig: NeedsRig = $false. The suite needs a video capture source where it
    runs. On the host that is whatever camera is installed (e2eSoft VCam); the
    audio source is the first audio capture device, or the one whose friendly
    name contains CaptureAudioDevice from testbed.config.psd1. CaptureVideoDevice
    likewise picks the camera when the first one is not the one to test.

    -VMName runs the same cases on a test guest instead, against the
    avs-vcamera virtual camera (tests\vcamera; ..\playback\Install-OutputDevices.ps1
    provisions it). The player and this script are copied to the guest and the
    script runs there, in host mode, as the console user from an interactive
    scheduled task, because the capture bar is driven with window messages and
    those only reach windows on the caller's desktop. Results come back to
    -OutDir as they would from a host run.
#>
[CmdletBinding()]
param(
    [switch] $Probe,
    [string] $VMName = '',
    [string] $OutDir = (Join-Path $PSScriptRoot 'results'),
    [string] $PlayerBinary,
    [string[]] $Case,
    [int] $MkvSeconds = 8
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$description = 'Analog capture through the capture bar: record with previews, resolution changes, audio from the camera; needs a capture device where it runs (-VMName: the guest''s virtual camera), no rig'
$testsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$repoRoot = Split-Path $testsRoot -Parent

if (-not $PlayerBinary) {
    $cand = Join-Path $repoRoot 'bin\mpc-hc_x64\mpc-hc64.exe'
    if (Test-Path $cand) { $PlayerBinary = $cand }
}

# --- DirectShow device enumeration ------------------------------------------------

if (-not ('MpcCapture.DevEnum' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
namespace MpcCapture {
[ComImport, Guid("29840822-5B84-11D0-BD3B-00A0C911CE86"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface ICreateDevEnum { [PreserveSig] int CreateClassEnumerator([In] ref Guid clsid, out IEnumMoniker ppEnum, int flags); }
[ComImport, Guid("55272A00-42CB-11CE-8135-00AA004BB851"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IPropertyBag {
    [PreserveSig] int Read([MarshalAs(UnmanagedType.LPWStr)] string name, ref object v, IntPtr log);
    [PreserveSig] int Write([MarshalAs(UnmanagedType.LPWStr)] string name, ref object v);
}
// Just enough of IBaseFilter, IPin and IEnumMediaTypes to ask whether a filter has an audio output pin.
// Methods are declared in vtable order up to the last one used.
[ComImport, Guid("56A86895-0AD4-11CE-B03A-0020AF0BA770"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IBaseFilter {
    [PreserveSig] int GetClassID(out Guid c); [PreserveSig] int Stop(); [PreserveSig] int Pause(); [PreserveSig] int Run(long t);
    [PreserveSig] int GetState(int ms, out int s); [PreserveSig] int SetSyncSource(IntPtr c); [PreserveSig] int GetSyncSource(out IntPtr c);
    [PreserveSig] int EnumPins(out IEnumPins e);
}
[ComImport, Guid("56A86892-0AD4-11CE-B03A-0020AF0BA770"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IEnumPins { [PreserveSig] int Next(int n, [Out, MarshalAs(UnmanagedType.LPArray, SizeParamIndex = 0)] IPin[] p, IntPtr fetched); }
[ComImport, Guid("56A86891-0AD4-11CE-B03A-0020AF0BA770"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IPin {
    [PreserveSig] int Connect(IntPtr p, IntPtr mt); [PreserveSig] int ReceiveConnection(IntPtr p, IntPtr mt); [PreserveSig] int Disconnect();
    [PreserveSig] int ConnectedTo(out IntPtr p); [PreserveSig] int ConnectionMediaType(IntPtr mt); [PreserveSig] int QueryPinInfo(IntPtr info);
    [PreserveSig] int QueryDirection(out int dir); [PreserveSig] int QueryId(out IntPtr id); [PreserveSig] int QueryAccept(IntPtr mt);
    [PreserveSig] int EnumMediaTypes(out IEnumMediaTypes e);
}
[ComImport, Guid("89C31040-846B-11CE-97D3-00AA0055595A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IEnumMediaTypes { [PreserveSig] int Next(int n, out IntPtr mt, IntPtr fetched); }
public class Device { public string FriendlyName; public string DisplayName; }
public static class DevEnum {
    [DllImport("ole32.dll")] static extern int CreateBindCtx(int r, out IBindCtx ctx);
    [DllImport("ole32.dll")] static extern int MkParseDisplayName(IBindCtx ctx, [MarshalAs(UnmanagedType.LPWStr)] string name, out int eaten, out IMoniker m);
    static readonly Guid MEDIATYPE_Audio = new Guid("73647561-0000-0010-8000-00AA00389B71");
    public static bool HasAudioOutput(string displayName) {
        IBindCtx ctx; CreateBindCtx(0, out ctx);
        int eaten; IMoniker m;
        if (MkParseDisplayName(ctx, displayName, out eaten, out m) != 0 || m == null) return false;
        object o; Guid ibf = typeof(IBaseFilter).GUID;
        m.BindToObject(ctx, null, ref ibf, out o);
        var f = (IBaseFilter)o;
        IEnumPins ep; f.EnumPins(out ep);
        var p = new IPin[1];
        bool found = false;
        while (!found && ep.Next(1, p, IntPtr.Zero) == 0) {
            int dir; p[0].QueryDirection(out dir);
            IEnumMediaTypes et;
            if (dir == 1 && p[0].EnumMediaTypes(out et) == 0) {   // PINDIR_OUTPUT
                IntPtr mt;
                while (!found && et.Next(1, out mt, IntPtr.Zero) == 0) {
                    found = ((Guid)Marshal.PtrToStructure(mt, typeof(Guid))) == MEDIATYPE_Audio;   // AM_MEDIA_TYPE.majortype
                    Marshal.FreeCoTaskMem(mt);   // the format block leaks; this runs once
                }
                Marshal.ReleaseComObject(et);
            }
            Marshal.ReleaseComObject(p[0]);
        }
        Marshal.ReleaseComObject(ep); Marshal.ReleaseComObject(f);
        return found;
    }
    public static List<Device> List(string category) {
        var result = new List<Device>();
        Guid g = new Guid(category);
        var de = (ICreateDevEnum)Activator.CreateInstance(Type.GetTypeFromCLSID(new Guid("62BE5D10-60EB-11D0-BD3B-00A0C911CE86")));
        IEnumMoniker e;
        if (de.CreateClassEnumerator(ref g, out e, 0) != 0 || e == null) return result;
        var m = new IMoniker[1];
        while (e.Next(1, m, IntPtr.Zero) == 0) {
            IBindCtx ctx; CreateBindCtx(0, out ctx);
            string dn; m[0].GetDisplayName(ctx, null, out dn);
            object bag; Guid ipb = typeof(IPropertyBag).GUID;
            m[0].BindToStorage(ctx, null, ref ipb, out bag);
            object v = null; ((IPropertyBag)bag).Read("FriendlyName", ref v, IntPtr.Zero);
            result.Add(new Device { FriendlyName = Convert.ToString(v), DisplayName = dn });
        }
        return result;
    }
}
}
'@
}
$videoDevices = [MpcCapture.DevEnum]::List('860BB310-5D01-11d0-BD3B-00A0C911CE86')
$audioDevices = [MpcCapture.DevEnum]::List('33D9A762-90C8-11d0-BD43-00A0C911CE86')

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
$audioPref = if ($cfg.ContainsKey('CaptureAudioDevice')) { $cfg.CaptureAudioDevice } else { '' }
# CaptureVideoDevice picks the camera by a friendly-name substring, as CaptureAudioDevice does the audio
# source, for a machine whose first video device is not the one to test (a host with several cameras).
$videoPref = if ($cfg.ContainsKey('CaptureVideoDevice')) { $cfg.CaptureVideoDevice } else { '' }
$video = $null
if ($videoPref) { $video = $videoDevices | Where-Object { $_.FriendlyName -like "*$videoPref*" } | Select-Object -First 1 }
if (-not $video) { $video = $videoDevices | Select-Object -First 1 }
$audio = $null
if ($audioPref) { $audio = $audioDevices | Where-Object { $_.FriendlyName -like "*$audioPref*" } | Select-Object -First 1 }
if (-not $audio) { $audio = $audioDevices | Select-Object -First 1 }

if ($Probe) {
    $ready = $true; $reason = ''
    if (-not $PlayerBinary -or -not (Test-Path $PlayerBinary)) { $ready = $false; $reason = 'no player binary (bin\mpc-hc_x64\mpc-hc64.exe or -PlayerBinary)' }
    elseif (-not $video) { $ready = $false; $reason = 'no DirectShow video capture device on this machine' }
    elseif (-not $audio) { $ready = $false; $reason = 'no DirectShow audio capture device on this machine' }
    return [pscustomobject]@{ Suite = 'capture'; Description = $description; Ready = $ready; Reason = $reason; NeedsRig = $false }
}

if (-not $PlayerBinary -or -not (Test-Path $PlayerBinary)) { throw 'no player binary' }

# --- on a test guest -------------------------------------------------------------
#
# Everything below this block runs where the devices are. With -VMName that is the guest: this script and the
# player go there, the script runs in its host mode as the console user, and its result comes back.

if ($VMName) {
    $transport = Join-Path $testsRoot 'emulator\tools\GuestTransport.ps1'
    if (-not (Test-Path $transport)) { throw 'emulator submodule not initialised (git submodule update --init emulator)' }
    . $transport
    $cfg = Get-TestBedConfig -Guest $VMName

    New-Item -ItemType Directory -Force $OutDir | Out-Null
    $OutDir = (Resolve-Path $OutDir).Path

    # The player as the guest needs it: the exe, its icon library, and D3DX9_43.dll, without which EVR-CP (the
    # renderer capture uses) stops on a "missing d3dx9_43.dll" box on a clean guest. The installer ships that
    # from distrib\x64, two levels above bin\mpc-hc_x64.
    $playerDir = Split-Path (Resolve-Path $PlayerBinary).Path -Parent
    $stage = Join-Path $OutDir 'player-stage'
    if (Test-Path $stage) { Get-ChildItem $stage -File -Recurse | ForEach-Object { [IO.File]::Delete($_.FullName) } }
    New-Item -ItemType Directory -Force $stage | Out-Null
    Copy-Item $PlayerBinary (Join-Path $stage 'mpc-hc64.exe')
    foreach ($dep in (Join-Path $playerDir 'mpciconlib.dll'), (Join-Path $playerDir 'D3DX9_43.dll'), (Join-Path $playerDir '..\..\distrib\x64\D3DX9_43.dll')) {
        $leaf = Split-Path $dep -Leaf
        if ((Test-Path $dep) -and -not (Test-Path (Join-Path $stage $leaf))) { Copy-Item $dep $stage }
    }
    # MPC Video Renderer, for preview-with-mpcvr: the player loads it from MPCVR\ beside the exe, which only
    # the installer and the release zips have.
    if (Test-Path (Join-Path $playerDir 'MPCVR\MpcVideoRenderer64.ax')) {
        New-Item -ItemType Directory -Force (Join-Path $stage 'MPCVR') | Out-Null
        Copy-Item (Join-Path $playerDir 'MPCVR\*.ax') (Join-Path $stage 'MPCVR')
    }

    $guestRoot = 'C:\mpc-test\capture'
    $session = Connect-TestGuest -Guest $VMName
    try {
        if ($cfg.RequireRigId) {
            $rigId = Invoke-Command -Session $session { if (Test-Path 'C:\vtuner\rig-id.txt') { (Get-Content 'C:\vtuner\rig-id.txt' -Raw).Trim() } }
            if ($rigId -ne $VMName) { throw "rig-id.txt says '$rigId', expected '$VMName': not sure which guest this is" }
        }
        $console = Invoke-Command -Session $session { (Get-CimInstance Win32_ComputerSystem).UserName }
        $consoleUser = if ($cfg.GuestConsoleUser) { $cfg.GuestConsoleUser } else { ("$console" -split '\\')[-1] }
        if (-not $consoleUser) { throw "Nobody is logged on at the console of $VMName; the capture bar needs a desktop." }

        Invoke-Command -Session $session -ArgumentList $guestRoot {
            param($root)
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path $root) { Remove-Item $root -Recurse -Force }
            foreach ($d in $root, "$root\suites\capture", "$root\player", "$root\out") { New-Item -ItemType Directory -Force $d | Out-Null }
        }
        Copy-Item -ToSession $session (Join-Path $stage '*') "$guestRoot\player\" -Recurse -Force
        Copy-Item -ToSession $session $PSCommandPath "$guestRoot\suites\capture\Invoke-Suite.ps1" -Force
        $version = Invoke-Command -Session $session -ArgumentList $guestRoot {
            param($root)
            # The task runs as the console user, who has to be able to write the results and the player's copies.
            & icacls $root /grant 'Users:(OI)(CI)M' /T | Out-Null
            (Get-Item "$root\player\mpc-hc64.exe").VersionInfo.ProductVersion
        }
        Write-Host "  player under test on ${VMName}: $version from $playerDir" -ForegroundColor Gray

        $caseArg = if ($Case) { " -Case $($Case -join ',')" } else { '' }
        $runner = @"
`$ErrorActionPreference = 'Stop'
try {
    `$r = & '$guestRoot\suites\capture\Invoke-Suite.ps1' -PlayerBinary '$guestRoot\player\mpc-hc64.exe' -OutDir '$guestRoot\out'$caseArg
    `$r | ConvertTo-Json -Depth 4 | Set-Content '$guestRoot\out\result.json' -Encoding UTF8
} catch {
    @{ error = "`$_" } | ConvertTo-Json | Set-Content '$guestRoot\out\result.json' -Encoding UTF8
}
"@
        $json = Invoke-Command -Session $session -ArgumentList $guestRoot, $runner, $consoleUser {
            param($root, $runner, $user)
            [IO.File]::WriteAllText("$root\run.ps1", $runner)
            $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $root\run.ps1"
            $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive
            Register-ScheduledTask -TaskName 'MpcCaptureSuite' -Action $action -Principal $principal -Force | Out-Null
            Start-ScheduledTask -TaskName 'MpcCaptureSuite'
            $deadline = (Get-Date).AddMinutes(8)
            while (-not (Test-Path "$root\out\result.json") -and (Get-Date) -lt $deadline) { Start-Sleep -Seconds 2 }
            Start-Sleep -Seconds 1
            Unregister-ScheduledTask -TaskName 'MpcCaptureSuite' -Confirm:$false
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Stop-Process -Force
            if (Test-Path "$root\out\result.json") { Get-Content "$root\out\result.json" -Raw } else { $null }
        }
        Copy-Item -FromSession $session "$guestRoot\out\*" -Destination $OutDir -Recurse -Force
    } finally {
        Remove-PSSession $session -ErrorAction SilentlyContinue
    }
    if (-not $json) { throw "the suite produced no result on $VMName within 8 minutes" }
    $r = $json | ConvertFrom-Json
    if ($r.PSObject.Properties['error']) { throw "the suite failed on ${VMName}: $($r.error)" }
    foreach ($n in $r.Notes) { Write-Host "  $n" }
    return [pscustomobject]@{ Suite = 'capture'; Passed = $r.Passed; Failed = $r.Failed; Skipped = $r.Skipped; Notes = @($r.Notes) }
}

if (-not $video -or -not $audio) { throw 'no capture devices' }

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
Note Gray "video: $($video.FriendlyName); audio: $($audio.FriendlyName); player: $PlayerBinary"

# --- window plumbing ----------------------------------------------------------------

if (-not ('MpcCapture.W' -as [type])) {
    Add-Type -TypeDefinition @'
using System; using System.Text; using System.Collections.Generic; using System.Runtime.InteropServices;
namespace MpcCapture {
public static class W {
  public delegate bool EnumProc(IntPtr h, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc p, IntPtr l);
  [DllImport("user32.dll")] public static extern bool EnumChildWindows(IntPtr h, EnumProc p, IntPtr l);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
  [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern int GetDlgCtrlID(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr GetParent(IntPtr h);
  [DllImport("user32.dll")] public static extern IntPtr SendMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
  [DllImport("user32.dll")] public static extern IntPtr SendMessageTimeout(IntPtr h, uint m, IntPtr w, IntPtr l, uint f, uint t, out IntPtr r);
  public static List<IntPtr> TopWindows(uint pid) { var r = new List<IntPtr>(); EnumWindows((h,l)=>{ uint p; GetWindowThreadProcessId(h, out p); if (p==pid) r.Add(h); return true; }, IntPtr.Zero); return r; }
  public static List<IntPtr> Children(IntPtr h) { var r = new List<IntPtr>(); EnumChildWindows(h, (c,l)=>{ r.Add(c); return true; }, IntPtr.Zero); return r; }
  public static string Cls(IntPtr h) { var s = new StringBuilder(256); GetClassName(h, s, 256); return s.ToString(); }
  public static string Txt(IntPtr h) { var s = new StringBuilder(1024); GetWindowText(h, s, 1024); return s.ToString(); }
  public static bool Answers(IntPtr h, uint ms) { IntPtr r; return SendMessageTimeout(h, 0, IntPtr.Zero, IntPtr.Zero, 2, ms, out r) != IntPtr.Zero; }
  // GetWindowText reads another process's controls from a cache, often empty; WM_GETTEXT is marshalled.
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern IntPtr SendMessage(IntPtr h, uint m, IntPtr w, StringBuilder l);
  public static string Text(IntPtr h) { var s = new StringBuilder(1024); SendMessage(h, 0x000D, (IntPtr)1024, s); return s.ToString(); }
  // WM_GETTEXT with a time limit, for a player that may be stopped behind its crash box: null if no answer.
  [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "SendMessageTimeoutW")] static extern IntPtr SendMessageTimeoutText(IntPtr h, uint m, IntPtr w, StringBuilder l, uint f, uint t, out IntPtr r);
  public static string TextWithin(IntPtr h, uint ms) { var s = new StringBuilder(1024); IntPtr r; return SendMessageTimeoutText(h, 0x000D, (IntPtr)1024, s, 2, ms, out r) == IntPtr.Zero ? null : s.ToString(); }
  // Per-monitor DPI awareness, so window rectangles and PrintWindow agree in physical pixels on a scaled display.
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
  [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr dc, uint flags);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr h);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
  [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
  // Dock from the floating frame's caption and float again from the bar, back to back, so the player's thread
  // has no time to pull a queued message between the two.
  public static void DockAndFloat(IntPtr frame, IntPtr bar) { SendMessage(frame, 0xA3, (IntPtr)2, IntPtr.Zero); SendMessage(bar, 0x203, IntPtr.Zero, IntPtr.Zero); }
  [StructLayout(LayoutKind.Sequential)] public struct RECT { public int L, T, R, B; }
}
}
'@
}
$W = [MpcCapture.W]
# Per-monitor aware (DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2). Unaware, the suite gets scaled-down window
# rectangles on a scaled display while PrintWindow captures a renderer's surface at full size, so the frame
# strip is sampled in the wrong place. No effect at 100%. Fails harmlessly if the process is already set.
try { [void]$W::SetProcessDpiAwarenessContext([IntPtr](-4)) } catch { }

# Capture bar dialog (IDD_CAPTURE_DLG) control ids from src\mpc-hc\resource.h.
$IDC_COMBO5  = 11004   # video dimension
$IDC_BUTTON2 = 11121   # Record / Stop
$WM_CLOSE = 0x10; $WM_COMMAND = 0x111; $BN_CLICKED = 0; $CBN_SELCHANGE = 1
$CB_GETCOUNT = 0x146; $CB_GETCURSEL = 0x147; $CB_SETCURSEL = 0x14E

function Control($dlg, $id) { foreach ($c in $W::Children($dlg)) { if ($W::GetDlgCtrlID($c) -eq $id) { return $c } } }

function Start-CapturePlayer {
    # A private copy of the exe with a portable ini beside it: the settings
    # (device, output flags, file name) are the test's, not the machine's.
    # An empty -AudioDisplayName configures no audio device: the player then takes audio from the video device.
    # -Settings adds [Settings] keys (the renderer, for preview-with-mpcvr).
    # -FileFormat is the capture bar's container: 0 AVI, 2 Matroska.
    # -KeepIni reopens with the ini the previous run of the same name left, for what the player saved.
    param([string] $Name, [string] $AviPath, [string] $AudioDisplayName = $audio.DisplayName, [hashtable] $Settings = @{}, [int] $FileFormat = 0, [switch] $KeepIni)
    $dir = Join-Path $OutDir "$Name\player"
    New-Item -ItemType Directory -Force $dir | Out-Null
    Copy-Item $PlayerBinary (Join-Path $dir 'mpc-hc64.exe') -Force
    $mpcvr = Join-Path (Split-Path $PlayerBinary -Parent) 'MPCVR'
    if (Test-Path $mpcvr) { Copy-Item $mpcvr $dir -Recurse -Force }
    # EVR-CP needs D3DX9_43.dll beside the exe. The Windows 10 pool guests also carry one in System32, which hid
    # this; a clean Windows 11 guest does not, and the player stopped on a "missing d3dx9_43.dll" box with the
    # capture graph half built, so every case timed out.
    $d3dx = Join-Path (Split-Path $PlayerBinary -Parent) 'D3DX9_43.dll'
    if (Test-Path $d3dx) { Copy-Item $d3dx $dir -Force }
    $extra = ($Settings.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)`r`n" }) -join ''
    if (-not $KeepIni) { @"
[Settings]
UpdaterAutoCheck=0
DefaultCapture=0
DebugLogMask=3
$extra[Capture]
VidDispName=$($video.DisplayName)
AudDispName=$AudioDisplayName
VidOutput=1
AudOutput=1
VidPreview=1
AudPreview=1
FileFormat=$FileFormat
SepAudio=0
FileName=$AviPath
"@ | Set-Content (Join-Path $dir 'mpc-hc64.ini') -Encoding ascii }
    $p = Start-Process (Join-Path $dir 'mpc-hc64.exe') -ArgumentList '/new', '/device' -PassThru
    $main = $null
    for ($i = 0; $i -lt 60 -and -not $main; $i++) {
        Start-Sleep -Milliseconds 500
        if ($p.HasExited) { throw "player exited during open, code $($p.ExitCode)" }
        foreach ($h in $W::TopWindows([uint32]$p.Id)) { if ($W::Txt($h) -match '^Live') { $main = $h } }
    }
    if (-not $main) { Stop-Process -Id $p.Id -Force; throw 'no Live window within 30 s' }
    Start-Sleep -Seconds 3
    $rec = $null
    foreach ($c in $W::Children($main)) { if ($W::GetDlgCtrlID($c) -eq $IDC_BUTTON2 -and $W::Cls($c) -eq 'Button') { $rec = $c } }
    if (-not $rec) { Stop-Process -Id $p.Id -Force; throw 'capture bar not found' }
    [pscustomobject]@{ Process = $p; Main = $main; Dialog = $W::GetParent($rec); Record = $rec; Dir = $dir }
}

function Stop-CapturePlayer {
    # Returns $true when the player closed on WM_CLOSE, $false when it had to be killed.
    param($Player)
    $W::PostMessage($Player.Main, $WM_CLOSE, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null
    if ($Player.Process.WaitForExit(20000)) { return $true }
    Stop-Process -Id $Player.Process.Id -Force
    $false
}

function Click($dlg, $id, $ctl) {
    $r = [IntPtr]::Zero
    $W::SendMessageTimeout($dlg, $WM_COMMAND, [IntPtr]($id -bor ($BN_CLICKED -shl 16)), $ctl, 2, 15000, [ref]$r) -ne [IntPtr]::Zero
}

function Read-AviStreams {
    # The stream headers of an AVI: one per 'strh' chunk in the hdrl list.
    param([string] $Path)
    $bytes = [IO.File]::ReadAllBytes($Path)
    $limit = [Math]::Min($bytes.Length, 1MB)
    $streams = @()
    for ($i = 0; $i -lt $limit - 44; $i++) {
        if ($bytes[$i] -eq 0x73 -and $bytes[$i+1] -eq 0x74 -and $bytes[$i+2] -eq 0x72 -and $bytes[$i+3] -eq 0x68) {   # 'strh'
            $d = $i + 8
            $type = [Text.Encoding]::ASCII.GetString($bytes, $d, 4)
            if ($type -ne 'vids' -and $type -ne 'auds' -and $type -ne 'txts' -and $type -ne 'mids') { continue }
            $scale = [BitConverter]::ToUInt32($bytes, $d + 20)
            $rate = [BitConverter]::ToUInt32($bytes, $d + 24)
            $length = [BitConverter]::ToUInt32($bytes, $d + 32)
            $seconds = if ($rate) { [double]$length * $scale / $rate } else { 0 }
            $streams += [pscustomobject]@{ type = $type; scale = $scale; rate = $rate; length = $length; seconds = [Math]::Round($seconds, 2) }
        }
    }
    $streams
}

function Read-MkvLayout {
    # The top level of a Matroska file's Segment, and the entries of its SeekHead. Throws on a child it
    # cannot read, which is what an element written over another one looks like.
    param([string] $Path)
    $b = [IO.File]::ReadAllBytes($Path)
    function Vint([int] $at, [switch] $KeepMarker) {
        $first = $b[$at]; $n = 1
        while ($n -le 8 -and -not ($first -band (0x80 -shr ($n - 1)))) { $n++ }
        if ($n -gt 8 -or $at + $n -gt $b.Length) { throw "bad EBML number at $at" }
        [uint64]$v = if ($KeepMarker) { $first } else { $first -band ((0x80 -shr ($n - 1)) - 1) }
        $allOnes = $v -eq ((0x80 -shr ($n - 1)) - 1)
        for ($i = 1; $i -lt $n; $i++) { $v = ($v -shl 8) -bor $b[$at + $i]; if ($b[$at + $i] -ne 0xFF) { $allOnes = $false } }
        [pscustomobject]@{ Value = $v; Length = $n; Unknown = (-not $KeepMarker -and $allOnes) }
    }
    function Element([int] $at) {
        $id = Vint $at -KeepMarker
        if ($id.Length -gt 4) { throw "bad element ID at $at" }
        $size = Vint ($at + $id.Length)
        [pscustomobject]@{ Id = [uint32]$id.Value; Pos = $at; Data = $at + $id.Length + $size.Length; Size = $size.Value; Unknown = $size.Unknown }
    }
    $ebml = Element 0
    if ($ebml.Id -ne 0x1A45DFA3) { throw 'no EBML header' }
    $seg = Element ($ebml.Data + [int]$ebml.Size)
    if ($seg.Id -ne 0x18538067) { throw 'no Segment after the EBML header' }
    $end = if ($seg.Unknown) { $b.Length } else { [Math]::Min($b.Length, $seg.Data + [int64]$seg.Size) }
    $known = 0x114D9B74, 0xEC, 0x1549A966, 0x1654AE6B, 0x1F43B675, 0x1C53BB6B, 0x1254C367, 0x1941A469, 0x1043A770
    $children = @(); $entries = @(); $at = $seg.Data
    while ($at -lt $end) {
        $e = Element $at
        if ($b[$at] -eq 0x80) { throw "bare Void filler (0x80) at $at, with no Void header over it" }
        if ($known -notcontains $e.Id) { throw ("unknown element 0x{0:X} at {1} in the Segment" -f $e.Id, $at) }
        if ($e.Data + [int64]$e.Size -gt $end) { throw ("element 0x{0:X} at {1} runs past the end of the file" -f $e.Id, $at) }
        $children += $e
        if ($e.Id -eq 0x114D9B74) {
            $s = $e.Data
            while ($s -lt $e.Data + $e.Size) {
                $seek = Element $s; $id = $null; $pos = $null; $f = $seek.Data
                while ($f -lt $seek.Data + $seek.Size) {
                    $fe = Element $f
                    [uint64]$v = 0; for ($i = 0; $i -lt $fe.Size; $i++) { $v = ($v -shl 8) -bor $b[$fe.Data + $i] }
                    if ($fe.Id -eq 0x53AB) { $id = [uint32]$v } elseif ($fe.Id -eq 0x53AC) { $pos = $v }
                    $f = $fe.Data + [int]$fe.Size
                }
                $entries += [pscustomobject]@{ Id = $id; Pos = $seg.Data + [int64]$pos }
                $s = $seek.Data + [int]$seek.Size
            }
        }
        $at = $e.Data + [int]$e.Size
    }
    [pscustomobject]@{ Children = $children; SeekEntries = $entries }
}

$cases = @('record-with-previews', 'resolution-changes', 'record-camera-audio', 'preview-with-mpcvr', 'preview-mpcvr-sd', 'preview-mpcvr-cropalign', 'mpcvr-capture-pin-cropalign', 'preview-after-reselect', 'bar-float-redock', 'record-mkv', 'saved-type-stale-punk')
if ($Case) { $cases = $cases | Where-Object { $n = $_; $Case | Where-Object { $n -like $_ } } }

# --- record-with-previews, record-camera-audio --------------------------------------------

function Test-Recording {
    # Record 6 s with both previews on and judge the AVI. -AudioDisplayName '' takes the audio from the video
    # device, and then the audio stream's length is checked as well: from the camera there is nothing else
    # to say the audio pin was really running.
    param([string] $Name, [string] $AudioDisplayName, [switch] $CheckAudioLength)
    $problems = @()
    $avi = Join-Path $OutDir "$Name\test.avi"
    New-Item -ItemType Directory -Force (Split-Path $avi) | Out-Null
    Remove-Item $avi -ErrorAction SilentlyContinue
    $player = Start-CapturePlayer $Name $avi $AudioDisplayName
    try {
        if (-not (Click $player.Dialog $IDC_BUTTON2 $player.Record)) { $problems += 'Record click did not return within 15 s' }
        Start-Sleep -Seconds 6
        if ($W::Txt($player.Record) -ne 'Stop') { $problems += "button reads '$($W::Txt($player.Record))' while recording, expected Stop" }
        if (-not $W::Answers($player.Main, 3000)) { $problems += 'main window not answering while recording' }
        if (-not (Click $player.Dialog $IDC_BUTTON2 $player.Record)) { $problems += 'Stop click did not return within 15 s' }
        Start-Sleep -Seconds 2
    } finally {
        if (-not (Stop-CapturePlayer $player)) { $problems += 'player did not close on WM_CLOSE within 20 s' }
    }
    if (-not (Test-Path $avi)) { $problems += 'no AVI written' }
    else {
        $streams = @(Read-AviStreams $avi)
        $streams | ConvertTo-Json | Set-Content (Join-Path $OutDir "$Name\avi-streams.json")
        $vids = @($streams | Where-Object type -eq 'vids'); $auds = @($streams | Where-Object type -eq 'auds')
        Note Gray ("{0}: {1} bytes, {2} video + {3} audio stream(s), video {4} s" -f $Name, (Get-Item $avi).Length, $vids.Count, $auds.Count, ($(if ($vids) { $vids[0].seconds } else { '-' })))
        if ($vids.Count -ne 1) { $problems += "$($vids.Count) video streams, expected 1" }
        if ($auds.Count -ne 1) { $problems += "$($auds.Count) audio streams, expected 1 (a preview pin attached to the mux adds one)" }
        if ($vids -and $vids[0].seconds -lt 4) { $problems += "video stream is $($vids[0].seconds) s of a 6 s recording (mux stalled)" }
        if ($CheckAudioLength -and $auds -and $auds[0].seconds -lt 4) { $problems += "audio stream is $($auds[0].seconds) s of a 6 s recording" }
    }
    Report $Name $problems
}

if ($cases -contains 'record-with-previews') { Test-Recording 'record-with-previews' $audio.DisplayName }

# --- resolution-changes ----------------------------------------------------------------

if ($cases -contains 'resolution-changes') {
    $name = 'resolution-changes'
    $problems = @()
    New-Item -ItemType Directory -Force (Join-Path $OutDir $name) | Out-Null
    $player = Start-CapturePlayer $name (Join-Path $OutDir "$name\unused.avi")
    try {
        $dim = Control $player.Dialog $IDC_COMBO5
        $count = [int]$W::SendMessage($dim, $CB_GETCOUNT, [IntPtr]::Zero, [IntPtr]::Zero)
        $sel = [int]$W::SendMessage($dim, $CB_GETCURSEL, [IntPtr]::Zero, [IntPtr]::Zero)
        Note Gray "$name`: $count dimension(s) offered, starting at $sel"
        if ($count -lt 2) { $skipped++; Note Yellow "SKIP $name`: the device offers only $count dimension" }
        else {
            for ($n = 1; $n -le 4; $n++) {
                $sel = ($sel + 1) % $count
                $W::SendMessage($dim, $CB_SETCURSEL, [IntPtr]$sel, [IntPtr]::Zero) | Out-Null
                $r = [IntPtr]::Zero
                $ok = $W::SendMessageTimeout($player.Dialog, $WM_COMMAND, [IntPtr]($IDC_COMBO5 -bor ($CBN_SELCHANGE -shl 16)), $dim, 2, 20000, [ref]$r) -ne [IntPtr]::Zero
                Start-Sleep -Seconds 2
                if (-not $ok) { $problems += "change $n (item $sel) did not return within 20 s"; break }
                if (-not $W::Answers($player.Main, 3000)) { $problems += "main window not answering after change $n"; break }
            }
        }
    } finally {
        if (-not (Stop-CapturePlayer $player)) { $problems += 'player did not close on WM_CLOSE within 20 s' }
    }
    if ($count -ge 2) { Report $name $problems }
}

# --- preview-after-reselect ---------------------------------------------------------------
#
# Reselect the current dimension three times, 5 s apart (the #4302 reporter's recipe), then read the camera's
# frame number out of the preview twice, a second apart. Every reselection rebuilds the graph. Before the fix
# CFGManager::m_pUnks kept the previous EVR-CP presenter alive after its EVR had left the graph: it went on
# being painted into the same window (a black rectangle, two statistics overlays) with a dangling pointer to
# its EVR (the 2.8.3.2 crash), and the next FindInterface could hand it, not the live presenter, to the frame.
# A live preview shows the strip advancing; a dead one shows black, or a number that does not move. Needs a
# camera that draws the strip (avs-vcamera): skipped when the picture does not decode before any reselection.

function Get-PreviewFrameNumber {
    # The number in the strip along the top of the picture, read from the screen: the camera's picture is
    # fitted into the view window and centred, the strip is 1/12 of it high, 32 blocks, MSB left, white is 1.
    # Returns -1 when a block is neither black nor white (nothing drawn, or not this camera's picture), -2 when
    # the window could not be captured at all. PrintWindow with PW_RENDERFULLCONTENT sees what EVR-CP drew,
    # and unlike a screen copy it works from a session that has no desktop of its own.
    param($Player, [int] $Width, [int] $Height, [string] $Png)
    # The view is the frame's MFC pane, control id AFX_IDW_PANE_FIRST (59648); the bars are AfxControlBar windows.
    $view = $null; $hwnd = [IntPtr]::Zero
    $windows = [System.Collections.Generic.List[string]]::new()
    foreach ($c in $W::Children($Player.Main)) {
        $r = New-Object MpcCapture.W+RECT; [void] $W::GetWindowRect($c, [ref] $r)
        $windows.Add(('{0} {1} id={2} {3},{4}-{5},{6} children={7}' -f $c, $W::Cls($c), $W::GetDlgCtrlID($c), $r.L, $r.T, $r.R, $r.B, $W::Children($c).Count))
        if ($W::GetDlgCtrlID($c) -eq 59648 -and -not $view) { $view = $r; $hwnd = $c }
    }
    if ($Png) { $windows | Set-Content ($Png -replace '\.png$', '.windows.txt') }   # every child, for when the view is not where expected
    if (-not $view) { return -2 }
    $vw = $view.R - $view.L; $vh = $view.B - $view.T
    $scale = [Math]::Min($vw / $Width, $vh / $Height)
    $pw = [int] ($Width * $scale); $ph = [int] ($Height * $scale)
    $px = $view.L + [int] (($vw - $pw) / 2); $py = $view.T + [int] (($vh - $ph) / 2)
    Add-Type -AssemblyName System.Drawing
    $bmp = New-Object System.Drawing.Bitmap $vw, $vh
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $dc = $gfx.GetHdc()
        $ok = $W::PrintWindow($hwnd, $dc, 2)
        $gfx.ReleaseHdc($dc)
        if (-not $ok) { $gfx.Dispose(); $bmp.Dispose(); return -2 }
    } catch { $gfx.Dispose(); $bmp.Dispose(); return -2 }
    if ($Png) { $bmp.Save($Png, [System.Drawing.Imaging.ImageFormat]::Png) }
    $value = 0; $clean = $true
    $y = ($py - $view.T) + [int] ($ph / 24)
    for ($bit = 0; $bit -lt 32; $bit++) {
        $x = ($px - $view.L) + [int] (($bit + 0.5) * $pw / 32)
        $p = $bmp.GetPixel($x, $y)
        $luma = (0.299 * $p.R + 0.587 * $p.G + 0.114 * $p.B)
        if ($luma -gt 192) { $value = $value * 2 + 1 } elseif ($luma -lt 64) { $value = $value * 2 } else { $clean = $false; break }
    }
    $gfx.Dispose(); $bmp.Dispose()
    if ($clean) { $value } else { -1 }
}

if ($cases -contains 'preview-after-reselect') {
    $name = 'preview-after-reselect'
    $problems = @()
    New-Item -ItemType Directory -Force (Join-Path $OutDir $name) | Out-Null
    $player = Start-CapturePlayer $name (Join-Path $OutDir "$name\unused.avi")
    $skip = ''
    try {
        $dim = Control $player.Dialog $IDC_COMBO5
        $sel = [int]$W::SendMessage($dim, $CB_GETCURSEL, [IntPtr]::Zero, [IntPtr]::Zero)
        $size = $W::Text($dim)   # "640x480 25.00"
        if ($size -notmatch '^(\d+)x(\d+)') { throw "cannot read the dimension from '$size'" }
        $width = [int] $Matches[1]; $height = [int] $Matches[2]
        $before = Get-PreviewFrameNumber $player $width $height (Join-Path $OutDir "$name\before.png")
        Note Gray "$name`: ${width}x${height}, frame $before before any reselection"
        if ($before -eq -2) { $skip = 'the view window could not be captured' }
        elseif ($before -le 0) { $skip = "the preview shows no frame strip (frame $before); needs avs-vcamera" }
        else {
            for ($n = 1; $n -le 3; $n++) {
                $W::SendMessage($dim, $CB_SETCURSEL, [IntPtr]$sel, [IntPtr]::Zero) | Out-Null
                $r = [IntPtr]::Zero
                $ok = $W::SendMessageTimeout($player.Dialog, $WM_COMMAND, [IntPtr]($IDC_COMBO5 -bor ($CBN_SELCHANGE -shl 16)), $dim, 2, 20000, [ref]$r) -ne [IntPtr]::Zero
                if (-not $ok) { $problems += "reselection $n did not return within 20 s"; break }
                Start-Sleep -Seconds 5
                if ($player.Process.HasExited) { $problems += "player exited after reselection $n, code $($player.Process.ExitCode)"; break }
                if (-not $W::Answers($player.Main, 3000)) { $problems += "main window not answering after reselection $n"; break }
            }
            if (-not $problems) {
                $first = Get-PreviewFrameNumber $player $width $height (Join-Path $OutDir "$name\after-1.png")
                Start-Sleep -Seconds 1
                $second = Get-PreviewFrameNumber $player $width $height (Join-Path $OutDir "$name\after-2.png")
                Note Gray "$name`: frames $first and $second a second apart after three reselections"
                if ($first -le 0 -or $second -le 0) { $problems += "preview not showing the camera's picture after the reselections (frames $first, $second)" }
                elseif ($second -le $first) { $problems += "preview frozen at frame $first after the reselections" }
            }
        }
    } finally {
        if (-not (Stop-CapturePlayer $player)) { $problems += 'player did not close on WM_CLOSE within 20 s' }
    }
    if ($skip) { $skipped++; Note Yellow "SKIP $name`: $skip" } else { Report $name $problems }
}

# --- record-camera-audio ----------------------------------------------------------------

if ($cases -contains 'record-camera-audio') {
    if (-not [MpcCapture.DevEnum]::HasAudioOutput($video.DisplayName)) {
        $skipped++; Note Yellow "SKIP record-camera-audio: $($video.FriendlyName) has no audio output pin"
    } else {
        Test-Recording 'record-camera-audio' '' -CheckAudioLength
    }
}

# --- preview-with-mpcvr ------------------------------------------------------------------
#
# Preview with MPC Video Renderer as the output renderer (DSVidRen 14; LastGPUCheck as the playback suite's
# MPCVR cases set it). From 270018c359 capture replaced MPCVR with EVR-CP, after clsid2/mpc-hc#2424 and
# #2737 crashed it; clsid2/mpc-hc#4494 allows it again from MPCVR 0.11.3, which fixes the kswdmcap.ax crash
# (preview-mpcvr-cropalign), as 0.8.1 fixed #2424 (preview-mpcvr-sd). With 0.11.3 or later MPCVR must be tried
# and connected; with an older one it must not be in the graph. Either way the player must keep answering and
# report no crash, and it must close: unfixed 2.8.2 put MPCVR in the graph by accident (#4280, be66b4b8b1)
# and hung on close. No recording, so the case does not depend on the #4285 mux fix. Skipped when the player
# has no MPCVR\ beside it.

function Test-Mpcvr {
    # The player uses MPCVR\ beside it when that is 0.9 or later, and otherwise a registered MPCVR. A
    # registered one is how an MPCVR older than 0.9 gets tested, with no MPCVR\ folder.
    (Test-Path (Join-Path (Split-Path $PlayerBinary -Parent) 'MPCVR\MpcVideoRenderer64.ax')) -or
        (Test-Path 'Registry::HKEY_CLASSES_ROOT\CLSID\{71F080AA-8661-4093-B15E-4F6903E77D0A}\InprocServer32')
}

function Get-PlayerMpcvrVersion {
    # The version of the MPCVR the player will load, by its own rule (MPCVR\ beside it when 0.9 or later, else
    # the registered one), as a [version] of the first three parts; $null if there is none. The fourth part is a
    # commit count that differs between upstream and forks, and the player ignores it too.
    $beside = Join-Path (Split-Path $PlayerBinary -Parent) 'MPCVR\MpcVideoRenderer64.ax'
    $path = $null
    if (Test-Path $beside) {
        $v = (Get-Item $beside).VersionInfo
        if ([version]('{0}.{1}.{2}' -f $v.FileMajorPart, $v.FileMinorPart, $v.FileBuildPart) -ge [version]'0.9.0') { $path = $beside }
    }
    if (-not $path) {
        $key = 'Registry::HKEY_CLASSES_ROOT\CLSID\{71F080AA-8661-4093-B15E-4F6903E77D0A}\InprocServer32'
        if (Test-Path $key) { $path = (Get-ItemProperty $key).'(default)' }
    }
    if (-not $path -or -not (Test-Path $path)) { return $null }
    $v = (Get-Item $path).VersionInfo
    [version]('{0}.{1}.{2}' -f $v.FileMajorPart, $v.FileMinorPart, $v.FileBuildPart)
}

# The player allows MPCVR in capture only from 0.11.3 (clsid2/mpc-hc#4494): older MPCVR crashes kswdmcap.ax with
# some devices (preview-mpcvr-cropalign), so the player puts EVR-CP there instead, as it always did before #4494.
$mpcvrCaptureMin = [version]'0.11.3'
function Test-MpcvrAllowedInCapture { $v = Get-PlayerMpcvrVersion; $v -and $v -ge $mpcvrCaptureMin }

function Get-CrashBox($Player) {
    # The player's own exception handler reports a fault in a dialog titled "Unexpected error" and the process
    # stays up behind it. Returns the dialog's text, or $null.
    Get-CrashBoxOf $Player.Process.Id
}

function Get-CrashBoxOf([int] $ProcessId) {
    foreach ($h in $W::TopWindows([uint32]$ProcessId)) {
        if ($W::Txt($h) -eq 'Unexpected error') {
            return (($W::Children($h) | ForEach-Object { $W::TextWithin($_, 2000) } | Where-Object { $_ -and $_ -ne 'OK' }) -join ' ') -replace '\s+', ' '
        }
    }
    $null
}

function Stop-CasePlayers([string] $Name) {
    # After a throw from Start-CapturePlayer: a fault while the device opens comes before the Live window, so
    # the throw says only that the window never came. Returns the crash box's text if one is up, and ends the
    # case's players either way.
    $crash = $null
    foreach ($p in @(Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$OutDir\$Name\*" })) {
        if (-not $crash) { $crash = Get-CrashBoxOf $p.Id }
        Stop-Process -Id $p.Id -Force
    }
    $crash
}

if ($cases -contains 'preview-with-mpcvr') {
    $name = 'preview-with-mpcvr'
    if (-not (Test-Mpcvr)) {
        $skipped++; Note Yellow "SKIP $name`: no MPCVR\MpcVideoRenderer64.ax beside $PlayerBinary and none registered"
    } else {
        $problems = @()
        New-Item -ItemType Directory -Force (Join-Path $OutDir $name) | Out-Null
        try {
            $player = Start-CapturePlayer $name (Join-Path $OutDir "$name\unused.avi") $audio.DisplayName @{ DSVidRen = 14; LastGPUCheck = 500000 }
            $crash = $null
            try {
                Start-Sleep -Seconds 4
                $crash = Get-CrashBox $player
                if ($crash) { $problems += "the player reported an unexpected error: $crash" }
                elseif ($player.Process.HasExited) { $problems += "player exited while previewing, code 0x$('{0:X8}' -f $player.Process.ExitCode)" }
                elseif (-not $W::Answers($player.Main, 3000)) { $problems += 'main window not answering while previewing' }
            } finally {
                if ($crash) { Stop-Process -Id $player.Process.Id -Force }
                elseif (-not $player.Process.HasExited -and -not (Stop-CapturePlayer $player)) { $problems += 'player did not close on WM_CLOSE within 20 s' }
            }
            $log = Join-Path $player.Dir 'filtergraph.log'
            if (-not (Test-Path $log)) { $problems += 'no filtergraph.log' }
            else {
                $lines = Get-Content $log
                $inGraph = [bool]($lines -match 'MPC Video Renderer connected to')
                if (Test-MpcvrAllowedInCapture) {
                    if (-not $inGraph) {
                        $problems += 'MPC Video Renderer is not in the capture graph: ' + ((($lines -match 'Renderer') | Select-Object -Last 2) -join ' / ')
                    }
                } elseif ($inGraph) {
                    $problems += "MPC Video Renderer $(Get-PlayerMpcvrVersion) is in the capture graph, but the player should refuse it before $mpcvrCaptureMin"
                } else {
                    Note Gray "$name`: MPCVR $(Get-PlayerMpcvrVersion) is older than $mpcvrCaptureMin, the player used another renderer as it should"
                }
            }
        } catch {
            # A player that never shows its Live window throws from Start-CapturePlayer: this case's failure.
            $c = Stop-CasePlayers $name
            if ($c) { $problems += "the player reported an unexpected error while opening: $c" } else { $problems += "$_" }
        }
        Report $name $problems
    }
}

# --- preview-mpcvr-sd ------------------------------------------------------------------------
#
# The clsid2/mpc-hc#2424 and #2737 crash. The card in #2424 sent YUY2 720x576 with a VIDEOINFOHEADER and
# rcSource set to the picture. MPCVR pads the width to the GPU's texture row pitch (720 to 768) and asks
# upstream through QueryAccept; ksproxy says yes but goes on sending 720 wide samples, and the Smart Tee's
# preview pin hands those buffers to the renderer as they are. MPCVR before 0.8 then read 884736 bytes out of
# each 829440 byte buffer: an access violation on the next page, from qcap.dll. MPCVR 0.8.1 and later do not.
#
# The graph has to be built at that format: changing format on a running graph keeps the renderer and never
# offers it the new type. So open once, write the camera's saved type as YUY2 720x576 (the [Capture\<device>]
# Format and MediaType keys, the raw VIDEOINFOHEADER and x64 AM_MEDIA_TYPE in the ini's A-P form), and open
# again. MPCVR must connect to the Smart Tee, the player must report no crash, the frame number in the picture
# must advance, and the player must close.
#
# It only reproduces on a GPU that pads a 1440 byte row. The Hyper-V guests (WARP and the Hyper-V adapter)
# never pad, so there the case runs the same graph and passes whatever MPCVR is beside the player; on a real
# GPU (Radeon 780M) MPCVR 0.7.1 and 0.7.3 fail it and 0.8.1 and 0.11.1 pass. Skipped without MPCVR\ beside
# the player, or when the device does not offer YUY2 720x576 (avs-vcamera does).

function Test-MpcvrAtSavedType {
    # Open the device once so the capture dialog saves its type, write the saved type in the ini as YUY2
    # WidthxHeight 25 fps with a VIDEOINFOHEADER (the raw VIDEOINFOHEADER and x64 AM_MEDIA_TYPE in the ini's A-P
    # form), open it again with MPC Video Renderer, and check what a user would see: no crash box, MPCVR on the
    # Smart Tee, the camera's frame number advancing, the player closing. -EmptyRect leaves rcSource and rcTarget
    # empty, as some devices report them. Reports the case, or skips it when the device does not open at that
    # format.
    param([string] $Name, [int] $Width, [int] $Height, [switch] $EmptyRect)
    $problems = @(); $skip = ''
    New-Item -ItemType Directory -Force (Join-Path $OutDir $Name) | Out-Null
    $avi = Join-Path $OutDir "$Name\unused.avi"
    try {
        $player = Start-CapturePlayer $Name $avi $audio.DisplayName @{ DSVidRen = 14; LastGPUCheck = 500000 }
        Start-Sleep -Seconds 1
        $crash = Get-CrashBox $player
        if ($crash) {
            Stop-Process -Id $player.Process.Id -Force
            [void]$player.Process.WaitForExit(10000)
            throw "first open (the device's default format): the player reported an unexpected error: $crash"
        }
        if (-not (Stop-CapturePlayer $player)) { $problems += 'first open: player did not close on WM_CLOSE within 20 s' }

        function Enc([byte[]] $b) { -join ($b | ForEach-Object { [char](65 + ($_ -band 15)) + [char](65 + ($_ -shr 4)) }) }
        function PutI32([byte[]] $b, [int] $at, [long] $v) { [BitConverter]::GetBytes([int32]$v).CopyTo($b, $at) }
        $size = $Width * $Height * 2
        $mt = New-Object byte[] 88                                                       # AM_MEDIA_TYPE, x64
        ([Guid]'73646976-0000-0010-8000-00AA00389B71').ToByteArray().CopyTo($mt, 0)     # MEDIATYPE_Video
        ([Guid]'32595559-0000-0010-8000-00AA00389B71').ToByteArray().CopyTo($mt, 16)    # MEDIASUBTYPE_YUY2
        PutI32 $mt 32 1; PutI32 $mt 36 0; PutI32 $mt 40 $size                            # fixed size, not temporal
        ([Guid]'05589F80-C356-11CE-BF01-00AA0055595A').ToByteArray().CopyTo($mt, 44)    # FORMAT_VideoInfo
        PutI32 $mt 72 88                                                                 # cbFormat
        $vih = New-Object byte[] 88                                                      # VIDEOINFOHEADER
        if (-not $EmptyRect) { PutI32 $vih 8 $Width; PutI32 $vih 12 $Height; PutI32 $vih 24 $Width; PutI32 $vih 28 $Height }
        PutI32 $vih 32 ($size * 8 * 25)
        [BitConverter]::GetBytes([int64]400000).CopyTo($vih, 40)                        # 25 fps
        PutI32 $vih 48 40; PutI32 $vih 52 $Width; PutI32 $vih 56 $Height
        [BitConverter]::GetBytes([int16]1).CopyTo($vih, 60); [BitConverter]::GetBytes([int16]16).CopyTo($vih, 62)
        [Text.Encoding]::ASCII.GetBytes('YUY2').CopyTo($vih, 64); PutI32 $vih 68 $size

        $ini = Join-Path $player.Dir 'mpc-hc64.ini'
        $section = '[Capture\' + ($video.DisplayName -replace '\\', '/') + ']'
        $lines = [Collections.Generic.List[string]] (Get-Content $ini)
        $at = $lines.IndexOf($section)
        if ($at -ge 0) {
            # Replace the section the first open saved.
            $end = $at + 1; while ($end -lt $lines.Count -and -not $lines[$end].StartsWith('[')) { $end++ }
            $lines.RemoveRange($at, $end - $at)
        }
        $lines.Add($section); $lines.Add('Format=' + (Enc $vih)); $lines.Add('MediaType=' + (Enc $mt))
        $lines | Set-Content $ini -Encoding ascii

        $player = Start-CapturePlayer $Name $avi -KeepIni
        $crash = $null
        try {
            # The crash comes while the graph starts, and the player's UI can stop behind its crash box, so
            # look for the box before sending the controls anything, and read them with a time limit.
            $crash = Get-CrashBox $player
            $type = if ($crash) { $null } else { $W::TextWithin((Control $player.Dialog 11000), 5000) }    # IDC_COMBO1, the video type
            $dim = if ($crash) { $null } else { $W::TextWithin((Control $player.Dialog $IDC_COMBO5), 5000) }
            if (-not $crash) { $crash = Get-CrashBox $player }
            if ($crash) { $problems += "the player reported an unexpected error: $crash" }
            elseif ($null -eq $type -or $null -eq $dim) { $problems += 'the capture bar did not answer within 5 s' }
            elseif ($type -ne 'YUY2' -or $dim -notmatch "^${Width}x${Height}") {
                $skip = "the device did not open at YUY2 ${Width}x${Height} (type '$type', dimension '$dim')"
            } else {
                Start-Sleep -Seconds 3
                $crash = Get-CrashBox $player
                if ($crash) { $problems += "the player reported an unexpected error: $crash" }
                elseif ($player.Process.HasExited) { $problems += "player exited while previewing, code 0x$('{0:X8}' -f $player.Process.ExitCode)" }
                else {
                    $first = Get-PreviewFrameNumber $player $Width $Height (Join-Path $OutDir "$Name\preview-1.png")
                    Start-Sleep -Seconds 1
                    $second = Get-PreviewFrameNumber $player $Width $Height (Join-Path $OutDir "$Name\preview-2.png")
                    $crash = Get-CrashBox $player
                    Note Gray "$Name`: frames $first and $second a second apart"
                    if ($crash) { $problems += "the player reported an unexpected error: $crash" }
                    elseif ($first -le 0 -or $second -le 0) { $problems += "preview not showing the camera's picture (frames $first, $second)" }
                    elseif ($second -le $first) { $problems += "preview frozen at frame $first" }
                }
            }
        } finally {
            if ($crash) { Stop-Process -Id $player.Process.Id -Force }
            elseif (-not $player.Process.HasExited -and -not (Stop-CapturePlayer $player)) { $problems += 'player did not close on WM_CLOSE within 20 s' }
        }
        if (-not $skip) {
            $log = Join-Path $player.Dir 'filtergraph.log'
            if (-not (Test-Path $log)) { $problems += 'no filtergraph.log' }
            elseif (Test-MpcvrAllowedInCapture) {
                if (-not ((Get-Content $log) -match 'MPC Video Renderer connected to Smart Tee')) {
                    $problems += 'MPC Video Renderer did not connect to the Smart Tee: ' + ((((Get-Content $log) -match 'Renderer') | Select-Object -Last 2) -join ' / ')
                }
            } elseif ((Get-Content $log) -match 'MPC Video Renderer connected to') {
                $problems += "MPC Video Renderer $(Get-PlayerMpcvrVersion) is in the capture graph, but the player should refuse it before $mpcvrCaptureMin"
            } else {
                Note Gray "$Name`: MPCVR $(Get-PlayerMpcvrVersion) is older than $mpcvrCaptureMin, the player used another renderer as it should"
            }
        }
    } catch {
        $c = Stop-CasePlayers $Name
        if ($c) { $problems += "the player reported an unexpected error while opening: $c" } else { $problems += "$_" }
    }
    if ($skip) { $script:skipped++; Note Yellow "SKIP $Name`: $skip" } else { Report $Name $problems }
}

if ($cases -contains 'preview-mpcvr-sd') {
    $name = 'preview-mpcvr-sd'
    if (-not (Test-Mpcvr)) {
        $skipped++; Note Yellow "SKIP $name`: no MPCVR\MpcVideoRenderer64.ax beside $PlayerBinary and none registered"
    } else {
        Test-MpcvrAtSavedType $name 720 576
    }
}

# --- preview-mpcvr-cropalign --------------------------------------------------------------------
#
# The kswdmcap.ax divide-by-zero (DrDump problem 793646, raised on clsid2/mpc-hc#4494): MPCVR's padded-stride
# proposal reaches the capture driver's proxy through the Smart Tee, and kswdmcap checks the proposed rcSource's
# alignment by dividing by CropAlignY unchecked. The devices that hit it report CropAlignX and CropAlignY 0 and an
# empty rcSource (with the rectangle filled in, setting the format at all would fail the same way in every
# application). MPCVR fills rcSource in for its proposal, and the player dies in kswdmcap, called from qcap.dll.
#
# avs-vcamera's format table imitates such a device: vcamprobe formats set gives the camera YUY2 704x576 with
# CropAlign 0 and an empty rcSource, then the case opens it there with MPCVR, as preview-mpcvr-sd does at
# 720x576, and puts the camera back to its compiled-in formats afterwards. Like preview-mpcvr-sd it needs a GPU
# that pads the row (704 to 768 on a Radeon 780M); the Hyper-V guests never pad, so there MPCVR makes no
# proposal and the case passes with any MPCVR. On a real GPU MPCVR 0.11.1 fails it; MPCVR with the proposal
# made only to a filter that takes its allocator passes. Skipped without MPCVR, or without vcamprobe or a
# camera driver that takes a format table.

if ($cases -contains 'preview-mpcvr-cropalign') {
    $name = 'preview-mpcvr-cropalign'
    $vcamProbe = if ($cfg.ContainsKey('VCameraProbe')) { $cfg.VCameraProbe } else { 'C:\vcamera\vcamprobe.exe' }
    if (-not (Test-Mpcvr)) {
        $skipped++; Note Yellow "SKIP $name`: no MPCVR\MpcVideoRenderer64.ax beside $PlayerBinary and none registered"
    } elseif (-not (Test-Path $vcamProbe)) {
        $skipped++; Note Yellow "SKIP $name`: no $vcamProbe to set the camera's formats"
    } else {
        New-Item -ItemType Directory -Force (Join-Path $OutDir $name) | Out-Null
        $table = Join-Path $OutDir "$name\formats.txt"
        # The first format is the device's default, which the first open uses: one MPCVR takes only through a
        # converter, so it makes no proposal to the camera. The second is the one under test.
        @(
            'vih UYVY 320x240 30 progressive'
            'vih YUY2 704x576 25 tff rect=none cropalign=0 standard=pal   # like the devices in DrDump problem 793646'
        ) | Set-Content $table -Encoding ascii
        $set = & $vcamProbe formats set $table --device $video.FriendlyName 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            $skipped++; Note Yellow "SKIP $name`: the camera did not take a format table ($($set.Trim()))"
        } else {
            try {
                Test-MpcvrAtSavedType $name 704 576 -EmptyRect
            } finally {
                & $vcamProbe formats reset --device $video.FriendlyName 2>&1 | Out-Null
            }
        }
    }
}

# --- mpcvr-capture-pin-cropalign ----------------------------------------------------------------
#
# The same divide-by-zero with MPCVR straight on the capture pin, with no Smart Tee: that is the preview graph for
# a device with a preview pin of its own. ksproxy then uses MPCVR's allocator, so MPCVR with only
# Aleksoid1978/VideoRenderer#308 (0.11.2.2657) still makes its proposal from GetAllocator and crashes here;
# VideoRenderer#309 skips the proposal for a ksproxy pin. avs-vcamera has no preview pin, so the player cannot
# build that graph with it: vcamprobe builds it instead, with the MPCVR the player would use (MPCVR\ beside it,
# registered for the current user for the run, or else the registered one), at the format table of
# preview-mpcvr-cropalign. Needs a GPU that pads the row, as that case does. Skipped without MPCVR or vcamprobe,
# or when the current user already has an MPCVR registration of their own.

if ($cases -contains 'mpcvr-capture-pin-cropalign') {
    $name = 'mpcvr-capture-pin-cropalign'
    $vcamProbe = if ($cfg.ContainsKey('VCameraProbe')) { $cfg.VCameraProbe } else { 'C:\vcamera\vcamprobe.exe' }
    $mpcvrClsid = '{71F080AA-8661-4093-B15E-4F6903E77D0A}'
    $userKey = "HKCU:\Software\Classes\CLSID\$mpcvrClsid"
    $besidePlayer = Join-Path (Split-Path $PlayerBinary -Parent) 'MPCVR\MpcVideoRenderer64.ax'
    if (-not (Test-Mpcvr)) {
        $skipped++; Note Yellow "SKIP $name`: no MPCVR\MpcVideoRenderer64.ax beside $PlayerBinary and none registered"
    } elseif (-not (Test-Path $vcamProbe)) {
        $skipped++; Note Yellow "SKIP $name`: no $vcamProbe to set the camera's formats"
    } elseif ((Test-Path $besidePlayer) -and (Test-Path $userKey)) {
        $skipped++; Note Yellow "SKIP $name`: the current user already registers MPCVR ($userKey), not overwriting it"
    } else {
        $dir = Join-Path $OutDir $name
        New-Item -ItemType Directory -Force $dir | Out-Null
        $table = Join-Path $dir 'formats.txt'
        'vih YUY2 704x576 25 tff rect=none cropalign=0 standard=pal   # like the devices in DrDump problem 793646' |
            Set-Content $table -Encoding ascii
        $set = & $vcamProbe formats set $table --device $video.FriendlyName 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            $skipped++; Note Yellow "SKIP $name`: the camera did not take a format table ($($set.Trim()))"
        } else {
            $registered = $false
            $problems = @()
            try {
                if (Test-Path $besidePlayer) {
                    New-Item "$userKey\InprocServer32" -Force | Out-Null
                    $registered = $true
                    Set-ItemProperty "$userKey\InprocServer32" '(default)' $besidePlayer
                    Set-ItemProperty "$userKey\InprocServer32" 'ThreadingModel' 'Both'
                }
                $ax = (Get-ItemProperty "Registry::HKEY_CLASSES_ROOT\CLSID\$mpcvrClsid\InprocServer32").'(default)'
                Note Gray "$name`: MPCVR $((Get-Item $ax).VersionInfo.FileVersion)"
                # Start-Process joins the arguments without quoting them, and the device name has spaces.
                $a = @('record', ('"{0}"' -f (Join-Path $dir 'probe.avi')), '--seconds', '4', '--size', '704x576', '--format', 'YUY2',
                       '--device', ('"{0}"' -f $video.FriendlyName), '--renderer', $mpcvrClsid, '--connect-direct')
                $p = Start-Process $vcamProbe -ArgumentList $a -PassThru -NoNewWindow `
                    -RedirectStandardOutput (Join-Path $dir 'probe-out.txt') -RedirectStandardError (Join-Path $dir 'probe-err.txt')
                $null = $p.Handle
                if (-not $p.WaitForExit(40000)) { Stop-Process -Id $p.Id -Force; $problems += 'vcamprobe hung for 40 s' }
                elseif ($p.ExitCode -eq -1073741676 -and -not (Test-MpcvrAllowedInCapture)) {
                    # The renderer has the bug, and the player refuses it in capture for that reason.
                    Note Gray "$name`: MPCVR before $mpcvrCaptureMin crashes kswdmcap.ax here, as expected; the player refuses it in capture"
                }
                elseif ($p.ExitCode -eq -1073741676) { $problems += 'integer divide by zero (0xC0000094): the kswdmcap.ax crash' }
                elseif ($p.ExitCode -ne 0) {
                    $problems += ('vcamprobe exit 0x{0:X8}: {1}' -f $p.ExitCode, ((Get-Content (Join-Path $dir 'probe-err.txt')) -join ' '))
                } elseif (-not ((Get-Content (Join-Path $dir 'probe-out.txt')) -match '"connection": "Capture.Capture -> Renderer')) {
                    $problems += 'MPCVR did not connect straight to the capture pin'
                }
            } finally {
                if ($registered) { Remove-Item $userKey -Recurse -Force }
                & $vcamProbe formats reset --device $video.FriendlyName 2>&1 | Out-Null
            }
            Report $name $problems
        }
    }
}

# --- bar-float-redock ---------------------------------------------------------------------
#
# Float the capture bar, dock it again from its floating frame's caption, three times over, then float it
# and close the floating frame with SC_CLOSE. CPlayerCaptureBar subclasses the floating frame to see that
# close and remember the bar as hidden (#2979, d04854b549). The player must answer throughout, the hide flag
# must reach the ini, and the player must close cleanly.
# Docking is toggled with sent double clicks, which CSizingControlBar and CMiniDockFrameWnd act on without
# tracking the pointer. A posted WM_NULL after each step makes the bar's PreTranslateMessage, which is where
# the subclassing happens, see the new parent. The last re-dock and float are sent back to back from one call
# (W.DockAndFloat) with the main window minimized, so no paint or pointer message is queued to the bar while
# it is docked and the bar never sees itself docked. Up to 652dfb716f the bar kept only the saved window
# procedure, not which frame it belonged to, and cleared it only on seeing the bar docked: the new frame was
# then never subclassed and its close did not set the hide flag. That is how this fails on upstream (4 of 4
# runs; without the minimize a paint got in once in two). Real input always queues a message to the bar
# before the user can double click it, so this checks the state the code depended on, not a sequence a user
# is known to hit. The crash the stale subclass could cause (a frame outliving the re-dock) is not
# reachable: MFC destroys the floating frame inside the dock call.

if ($cases -contains 'bar-float-redock') {
    $name = 'bar-float-redock'
    $problems = @()
    New-Item -ItemType Directory -Force (Join-Path $OutDir $name) | Out-Null
    $player = Start-CapturePlayer $name (Join-Path $OutDir "$name\unused.avi")
    $WM_NULL = 0; $WM_LBUTTONDBLCLK = 0x203; $WM_NCLBUTTONDBLCLK = 0xA3; $WM_SYSCOMMAND = 0x112; $HTCAPTION = 2; $SC_CLOSE = 0xF060
    $bar = $W::GetParent($player.Dialog)
    function Send($h, $m, $wp) { $r = [IntPtr]::Zero; $W::SendMessageTimeout($h, $m, [IntPtr]$wp, [IntPtr]::Zero, 2, 10000, [ref]$r) -ne [IntPtr]::Zero }
    function Settle { $W::PostMessage($player.Dialog, $WM_NULL, [IntPtr]::Zero, [IntPtr]::Zero) | Out-Null; Start-Sleep -Milliseconds 700 }
    function Frame { $W::GetParent($W::GetParent($bar)) }
    $frames = @()
    try {
        for ($n = 1; $n -le 3 -and -not $problems; $n++) {
            if (-not (Send $bar $WM_LBUTTONDBLCLK 0)) { $problems += "float $n did not return"; break }
            Settle
            $frame = Frame
            if ($frame -eq $player.Main) { $problems += "float $n left the bar docked"; break }
            $frames += $frame
            if ($n -eq 3) { break }
            if (-not (Send $frame $WM_NCLBUTTONDBLCLK $HTCAPTION)) { $problems += "re-dock $n did not return"; break }
            Settle
            if ((Frame) -ne $player.Main) { $problems += "re-dock $n left the bar floating"; break }
            if ($player.Process.HasExited) { $problems += "player exited after re-dock $n, code $($player.Process.ExitCode)"; break }
            if (-not $W::Answers($player.Main, 3000)) { $problems += "main window not answering after re-dock $n"; break }
        }
        if (-not $problems) {
            # The last re-dock and float, with the main window minimized so nothing paints or sits under the pointer.
            $W::ShowWindow($player.Main, 6) | Out-Null   # SW_MINIMIZE
            Start-Sleep -Milliseconds 700
            $W::DockAndFloat($frames[-1], $bar)
            $W::ShowWindow($player.Main, 9) | Out-Null   # SW_RESTORE
            Settle
            $frame = Frame
            if ($frame -eq $player.Main -or $frame -eq $frames[-1]) { $problems += 'the last re-dock and float did not leave the bar in a new frame' }
            else { $frames += $frame }
        }
        $distinct = @($frames | Select-Object -Unique).Count
        $alive = @($frames | Select-Object -Unique | Where-Object { $W::IsWindow($_) }).Count
        Note Gray "$name`: $($frames.Count) floats used $distinct distinct frame(s), $alive still a window"
        if (-not $problems) {
            Send $frames[-1] $WM_SYSCOMMAND $SC_CLOSE | Out-Null
            Settle
            if ($player.Process.HasExited) { $problems += "player exited after closing the floating frame, code $($player.Process.ExitCode)" }
            elseif ($W::IsWindowVisible($bar)) { $problems += 'bar still visible after SC_CLOSE on its floating frame' }
        }
    } finally {
        if ($player.Process.HasExited) { if (-not $problems) { $problems += "player exited, code $($player.Process.ExitCode)" } }
        elseif (-not (Stop-CapturePlayer $player)) { $problems += 'player did not close on WM_CLOSE within 20 s' }
        elseif ($player.Process.ExitCode -ne 0) { $problems += "player exit code $($player.Process.ExitCode)" }
    }
    $ini = Get-Content (Join-Path $player.Dir 'mpc-hc64.ini') -ErrorAction SilentlyContinue
    if (-not $problems -and -not ($ini -match '^HideCaptureSettings=1')) { $problems += 'HideCaptureSettings not 1 in the ini after closing the floating frame' }
    Report $name $problems
}

# --- record-mkv ---------------------------------------------------------------------------
#
# Record to Matroska and read the file's top level back. The muxer reserves a Void after the Segment header
# and writes the SeekHead over it when recording stops, one entry per one-second cluster. The reservation
# is sized for the duration, or for 24 hours when none is known, and nothing used to check that the SeekHead
# fitted: a longer capture wrote it over the Info and Tracks that follow, and the file would not open (ledger
# 149). A real run cannot reach that in a test's time; a build with the reservation forced down to 100 bytes
# does within seconds, and -MkvSeconds sets the length. Either way the Segment must parse from end to end,
# hold one Info and one Tracks, and every SeekHead entry must point at an element of the ID it names.

if ($cases -contains 'record-mkv') {
    $name = 'record-mkv'
    $problems = @()
    $mkv = Join-Path $OutDir "$name\test.mkv"
    New-Item -ItemType Directory -Force (Split-Path $mkv) | Out-Null
    Remove-Item $mkv -ErrorAction SilentlyContinue
    $player = Start-CapturePlayer $name $mkv -FileFormat 2
    try {
        if (-not (Click $player.Dialog $IDC_BUTTON2 $player.Record)) { $problems += 'Record click did not return within 15 s' }
        Start-Sleep -Seconds $MkvSeconds
        if (-not (Click $player.Dialog $IDC_BUTTON2 $player.Record)) { $problems += 'Stop click did not return within 15 s' }
        Start-Sleep -Seconds 2
    } finally {
        if (-not (Stop-CapturePlayer $player)) { $problems += 'player did not close on WM_CLOSE within 20 s' }
    }
    if (-not (Test-Path $mkv)) { $problems += 'no MKV written' }
    else {
        try {
            $layout = Read-MkvLayout $mkv
            $ids = @($layout.Children | ForEach-Object { $_.Id })
            $layout.Children | ForEach-Object { '0x{0:X8} at {1}, {2} bytes' -f $_.Id, $_.Pos, $_.Size } | Set-Content (Join-Path $OutDir "$name\layout.txt")
            $clusters = @($ids | Where-Object { $_ -eq 0x1F43B675 }).Count
            $seekClusters = @($layout.SeekEntries | Where-Object { $_.Id -eq 0x1F43B675 }).Count
            Note Gray ("{0}: {1} bytes, {2} clusters, SeekHead {3} with {4} entries ({5} for clusters)" -f $name, (Get-Item $mkv).Length, $clusters,
                $(if ($ids -contains 0x114D9B74) { 'present' } else { 'absent' }), $layout.SeekEntries.Count, $seekClusters)
            if (@($ids | Where-Object { $_ -eq 0x1549A966 }).Count -ne 1) { $problems += 'expected one Info' }
            if (@($ids | Where-Object { $_ -eq 0x1654AE6B }).Count -ne 1) { $problems += 'expected one Tracks' }
            if (-not $clusters) { $problems += 'no clusters' }
            # before Info there is only the SeekHead and the Void(s) covering the rest of the reservation
            $info = [Array]::IndexOf($ids, [uint32]0x1549A966)
            if ($info -gt 0) {
                $before = @($ids[0..($info - 1)] | Where-Object { $_ -ne 0x114D9B74 -and $_ -ne 0xEC })
                if ($before) { $problems += ('before Info: {0}, expected only the SeekHead and Void' -f (($before | ForEach-Object { '0x{0:X}' -f $_ }) -join ', ')) }
            }
            foreach ($s in $layout.SeekEntries) {
                $hit = $layout.Children | Where-Object { $_.Pos -eq $s.Pos }
                if (-not $hit -or $hit.Id -ne $s.Id) { $problems += ('SeekHead entry for 0x{0:X} points at {1}, where there is {2}' -f $s.Id, $s.Pos, $(if ($hit) { '0x{0:X}' -f $hit.Id } else { 'no element' })) }
            }
        } catch {
            $problems += "the file does not parse: $_"
        }
    }
    Report $name $problems
}

# --- saved-type-stale-punk ----------------------------------------------------------------
#
# The capture dialog saves the device's media type as the raw AM_MEDIA_TYPE, pointers included, in
# [Capture\<device>] MediaType, and reloads it the next time the device opens. Open once so the type is
# saved, plant a pUnk in the saved struct (a pointer from "an earlier process": 0x4141414141414141, which
# faults on any use), and open again. LoadMediaType used to keep pUnk, and the DeleteMediaType after
# SetFormat called Release on it, so the second open crashed. The fix clears it on load.

if ($cases -contains 'saved-type-stale-punk') {
    $name = 'saved-type-stale-punk'
    $problems = @()
    New-Item -ItemType Directory -Force (Join-Path $OutDir $name) | Out-Null
    $avi = Join-Path $OutDir "$name\unused.avi"
    $player = Start-CapturePlayer $name $avi
    if (-not (Stop-CapturePlayer $player)) { $problems += 'first open: player did not close on WM_CLOSE within 20 s' }
    $ini = Join-Path $player.Dir 'mpc-hc64.ini'
    # The saved struct in the ini's A-P form: two characters a byte, low nibble first. On x64 pUnk is the
    # eight bytes at offset 64 of the 88-byte struct.
    $section = '[Capture\' + ($video.DisplayName -replace '\\', '/') + ']'
    $lines = [Collections.Generic.List[string]] (Get-Content $ini)
    $at = $lines.IndexOf($section)
    $mt = -1
    if ($at -ge 0) { for ($i = $at + 1; $i -lt $lines.Count -and -not $lines[$i].StartsWith('['); $i++) { if ($lines[$i].StartsWith('MediaType=')) { $mt = $i } } }
    if ($mt -lt 0) { $problems += "first open saved no MediaType under $section" }
    elseif ($lines[$mt].Length -ne 'MediaType='.Length + 176) { $problems += "saved MediaType is $(($lines[$mt].Length - 10) / 2) bytes, expected 88 (an x64 AM_MEDIA_TYPE)" }
    else {
        $v = $lines[$mt].Substring(10)
        $lines[$mt] = 'MediaType=' + $v.Substring(0, 128) + ('BE' * 8) + $v.Substring(144)
        $lines | Set-Content $ini -Encoding ascii
        $crash = $null
        try {
            $player = Start-CapturePlayer $name $avi -KeepIni
            try {
                Start-Sleep -Seconds 3
                # The player's own exception handler reports the fault in a dialog titled "Unexpected error" (an
                # access violation in UpdateVideoControls, unfixed) and the process stays up behind it.
                $crash = $W::TopWindows([uint32]$player.Process.Id) | Where-Object { $W::Txt($_) -eq 'Unexpected error' }
                if ($crash) { $problems += 'second open: the player reported an unexpected error (crash)' }
                elseif ($player.Process.HasExited) { $problems += "second open: player exited, code 0x$('{0:X8}' -f $player.Process.ExitCode)" }
                elseif (-not $W::Answers($player.Main, 3000)) { $problems += 'second open: main window not answering' }
            } finally {
                if ($crash) { Stop-Process -Id $player.Process.Id -Force }
                elseif (-not $player.Process.HasExited -and -not (Stop-CapturePlayer $player)) { $problems += 'second open: player did not close on WM_CLOSE within 20 s' }
            }
        } catch {
            Get-Process mpc-hc64 -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$OutDir\$name\*" } | Stop-Process -Force
            $problems += "second open: $_"
        }
    }
    Report $name $problems
}

[pscustomobject]@{ Suite = 'capture'; Passed = $passed; Failed = $failed; Skipped = $skipped; Notes = $notes }
