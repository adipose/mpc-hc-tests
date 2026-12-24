# Plays a WMV under full page heap once for each decoder folder, through dllswap.dll. The rest of the media stack is
# this machine's, so a build that does not load or play is no result, not a pass.
param([string] $PlayerDir, [string[]] $Builds, [string] $Tag = 'hs', [int] $Runs = 1, [int] $Play = 2,
      [string] $Clip = "$PSScriptRoot\clip-wmv3.wmv")
$h = $PSScriptRoot; $o = "$h\out"
$hours = [int]([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalHours
$env:DLLSWAP_LETGO = '1'
New-Item -ItemType Directory -Force $o | Out-Null
foreach ($b in $Builds) {
    $name = Split-Path $b -Leaf
    foreach ($i in 1..$Runs) {
        $ini = "[Settings]`r`nUpdaterAutoCheck=0`r`nKeepHistory=0`r`nDSVidRen=14`r`nLastGPUCheck=$hours`r`nSettingsVersion=10`r`nLoopNum=1`r`nLoop=0`r`n"
        [IO.File]::WriteAllText("$PlayerDir\mpc-hc64.ini", $ini, [Text.Encoding]::Unicode)
        $log = "$o\$Tag-$name-$i.swap.log"; Remove-Item $log -ErrorAction SilentlyContinue
        $env:DLLSWAP_DIR = $b; $env:DLLSWAP_LOG = $log
        $r = & "$h\htrun.exe" --pageheap --dll "$h\dllswap.dll" --play $Play --pause 1 --wait 20 -- "$PlayerDir\mpc-hc64.exe" /new /nocrashreporter $Clip
        "--- $name run ${i}: " + (($r | Select-String 'exitCode|frameFound') -join ' ')
        Select-String $log -Pattern '^page heap|^SWAP|^FAULT|block in front|^LANDED|^detach' | ForEach-Object { '   ' + $_.Line }
    }
}
