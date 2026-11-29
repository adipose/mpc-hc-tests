# Runs on the target, in the console session. One case: the track names /variables.html reports for
# the file that is playing. The host asserts; one JSON object goes to <OutDir>\result.json.
#
# The player is started on Clip with the web server on, and /variables.html is read once the page
# reports state 2 (playing), then once more a second later so a reading taken mid-open cannot count.
# Before the fix (#4490) [audiotrack] came only from the internal audio switcher, so with
# EnableAudioSwitcher=0 in the ini it was always empty, and [subtitletrack] fell back only to the
# splitter stored as m_pSplitterSS.
#
# Recorded: the audiotrack, subtitletrack and statestring paragraphs, the Content-Type of the answer,
# and whether the player was still running at the end and with what exit code.
param([Parameter(Mandatory)] [string] $Job)

$ErrorActionPreference = 'Stop'
$j = Get-Content -Raw $Job | ConvertFrom-Json
$outDir = $j.OutDir
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory $outDir | Out-Null }
$result = [ordered]@{ started = (Get-Date).ToString('o'); error = $null }
$script:proc = $null

Add-Type @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class WebVars {
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc f, IntPtr l);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);

    public static IntPtr FindMain(uint pid) {
        IntPtr found = IntPtr.Zero;
        EnumWindows((h, l) => {
            uint p; GetWindowThreadProcessId(h, out p);
            if (p != pid) return true;
            var sb = new StringBuilder(256); GetClassName(h, sb, 256);
            if (sb.ToString() == "MediaPlayerClassicW") { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
'@

function Get-Variables {
    param([int] $Port)
    $r = [System.Net.HttpWebRequest]::Create("http://127.0.0.1:$Port/variables.html"); $r.Timeout = 3000
    $resp = $r.GetResponse()
    try {
        $reader = [IO.StreamReader]::new($resp.GetResponseStream(), [Text.Encoding]::UTF8)
        [pscustomobject]@{ Status = [int]$resp.StatusCode; ContentType = $resp.ContentType; Body = $reader.ReadToEnd() }
    } finally { $resp.Close() }
}

function Get-Paragraph {
    param([string] $Body, [string] $Id)
    if ($Body -match "<p id=`"$Id`">(.*?)</p>") { [System.Net.WebUtility]::HtmlDecode($Matches[1]) } else { $null }
}

try {
    $script:proc = Start-Process -FilePath $j.Exe -ArgumentList '/new', "`"$($j.Clip)`"" -PassThru
    $pid0 = [uint32]$script:proc.Id
    $hwnd = [IntPtr]::Zero
    $deadline = (Get-Date).AddSeconds(20)
    while ($hwnd -eq [IntPtr]::Zero -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 200; $hwnd = [WebVars]::FindMain($pid0) }
    if ($hwnd -eq [IntPtr]::Zero) { throw 'the player window did not appear' }

    $page = $null
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        try {
            $page = Get-Variables -Port $j.Port
            if ((Get-Paragraph $page.Body 'state') -eq '2') { break }
        } catch { }
        $page = $null
        Start-Sleep -Milliseconds 300
    }
    if (-not $page) { throw "variables.html on port $($j.Port) never reported state 2 (playing)" }
    Start-Sleep -Seconds 1
    $page = Get-Variables -Port $j.Port

    $result.status = $page.Status
    $result.contentType = $page.ContentType
    $result.statestring = Get-Paragraph $page.Body 'statestring'
    $result.audiotrack = Get-Paragraph $page.Body 'audiotrack'
    $result.subtitletrack = Get-Paragraph $page.Body 'subtitletrack'

    $script:proc.Refresh()
    $result.survived = -not $script:proc.HasExited
    if ($script:proc.HasExited) {
        $result.exitCode = $script:proc.ExitCode
    } else {
        [void][WebVars]::PostMessage($hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)   # WM_CLOSE
        $result.closed = $script:proc.WaitForExit(20000)
        if ($result.closed) { $result.exitCode = $script:proc.ExitCode }
    }
}
catch {
    $result.error = "$_"
}
finally {
    if ($script:proc -and -not $script:proc.HasExited) { Stop-Process -Id $script:proc.Id -Force -ErrorAction SilentlyContinue }
    $result.finished = (Get-Date).ToString('o')
    [IO.File]::WriteAllText((Join-Path $outDir 'result.json'), ($result | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
}
