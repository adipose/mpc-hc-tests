# Downloads the Microsoft update that shipped a given build of wmvdecod.dll, checks the package against the SHA-1 in its
# file name, extracts the x64 DLL and checks its version. With no arguments: 6.1.7601.25653, the Windows 7 build in the
# #4257 crash dumps. The 2016 Windows 7 build that does not do the bad write is not here: its package was not looked up.
param(
    [ValidateSet('6.1.7601.25653', '6.1.7601.24576', '6.2.9200.23403', '6.2.9200.23324', '6.3.9600.20063', '6.3.9600.19988')]
    [string] $Build = '6.1.7601.25653',
    [string] $OutDir = "$PSScriptRoot\dlls\$Build")
$KB, $Product = @{
    '6.1.7601.25653' = 'KB5004307', 'Windows 7'
    '6.1.7601.24576' = 'KB5001392', 'Windows 7'
    '6.2.9200.23403' = 'KB5004302', 'Server 2012 '
    '6.2.9200.23324' = 'KB5001383', 'Server 2012 '
    '6.3.9600.20063' = 'KB5004285', 'Windows 8.1'
    '6.3.9600.19988' = 'KB5001393', 'Windows 8.1'
}[$Build]
$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
$ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)'
$work = Join-Path ([IO.Path]::GetTempPath()) "wmvdecod-$KB-$([Guid]::NewGuid())"
New-Item -ItemType Directory -Force "$work\a", "$work\b", $OutDir | Out-Null

$search = Invoke-WebRequest "https://www.catalog.update.microsoft.com/Search.aspx?q=$KB" -UserAgent $ua -UseBasicParsing
$hit = [regex]::Matches($search.Content, "(?s)<a id='([0-9a-f-]{36})_link'[^>]*>\s*(.*?)\s*</a>") |
    Where-Object { $_.Groups[2].Value -match [regex]::Escape($Product) -and $_.Groups[2].Value -match 'x64' } |
    Select-Object -First 1
if (-not $hit) { throw "$KB has no x64 entry matching '$Product'" }
$id = $hit.Groups[1].Value; $hit.Groups[2].Value.Trim()

$body = @{ updateIDs = "[{`"size`":0,`"languages`":`"`",`"uidInfo`":`"$id`",`"updateID`":`"$id`"}]" }
$dialog = Invoke-WebRequest 'https://www.catalog.update.microsoft.com/DownloadDialog.aspx' -Method Post -Body $body -UserAgent $ua -UseBasicParsing
$url = [regex]::Match($dialog.Content, "url = '([^']+)'").Groups[1].Value
Invoke-WebRequest $url -OutFile "$work\u.msu"
if ($url -notmatch (Get-FileHash "$work\u.msu" -Algorithm SHA1).Hash) { throw 'SHA-1 does not match the file name' }

expand.exe -F:*.cab "$work\u.msu" "$work\a" | Out-Null
$cab = Get-ChildItem "$work\a" -Filter "*$KB*.cab" | Select-Object -First 1
expand.exe -F:wmvdecod.dll $cab.FullName "$work\b" | Out-Null
$dll = Get-ChildItem "$work\b" -Recurse -Filter wmvdecod.dll | Where-Object FullName -match '\\amd64_' | Select-Object -First 1
if (-not $dll) { throw "$KB contains no x64 wmvdecod.dll" }
$got = "$($dll.VersionInfo.FileVersionRaw)"
if ($got -ne $Build) { throw "$KB has $got, expected $Build" }
Copy-Item $dll.FullName "$OutDir\wmvdecod.dll"
"$got -> $OutDir\wmvdecod.dll"
Remove-Item -Recurse -Force $work
