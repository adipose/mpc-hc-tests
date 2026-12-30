<#
.SYNOPSIS
    Generates the clips the playback suite plays: a few seconds each, with
    content declared here so that a test can say exactly what should come out
    of the speakers and what should be on the screen.

.DESCRIPTION
    Every clip is synthesised by ffmpeg from test sources; nothing is
    downloaded and nothing is copyrighted. The declarations are written next
    to the clips as clips.json, which is what the suite asserts against -- the
    same arrangement as the emulator's encoding matrix.

    Picture: four flat quadrants, red / green over blue / white. Flat colours
    survive any scaler and any chroma subsampling, and which colour sits in
    which corner says everything about orientation.

    Sound: a different sine on every channel and every track, so a capture of
    what was rendered says which track played and whether channels swapped.

.PARAMETER OutDir
    Where to write. Default: media\ beside this script (gitignored).

.PARAMETER Force
    Regenerate clips that already exist.
#>
[CmdletBinding()]
param(
    [string] $OutDir = (Join-Path $PSScriptRoot 'media'),
    [switch] $Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ffmpeg = (Get-Command ffmpeg -ErrorAction SilentlyContinue).Source
if (-not $ffmpeg) { throw 'ffmpeg not found on PATH. tests\emulator\tools\Install-TestBed.ps1 installs it.' }
New-Item -ItemType Directory -Force $OutDir | Out-Null

$seconds = 4
$quad = "color=c=red:s=640x360:r=30:d=$seconds[r];color=c=lime:s=640x360:r=30:d=$seconds[g];" +
        "color=c=blue:s=640x360:r=30:d=$seconds[b];color=c=white:s=640x360:r=30:d=$seconds[w];" +
        '[r][g]hstack[top];[b][w]hstack[bottom];[top][bottom]vstack[v]'

function Invoke-FFmpeg {
    param([string] $Target, [string[]] $Arguments)
    if ((Test-Path $Target) -and -not $Force) { return }
    & $ffmpeg -hide_banner -loglevel error -y @Arguments $Target
    if ($LASTEXITCODE -ne 0) { throw "ffmpeg failed producing $Target" }
}

function Tone { param([int] $Hz, [int] $Duration = $seconds) "sine=frequency=${Hz}:sample_rate=48000:duration=$Duration" }

# --- stereo.mkv: the baseline. Left 440 Hz, right 880 Hz. -------------------
$stereo = Join-Path $OutDir 'stereo.mkv'
Invoke-FFmpeg $stereo @(
    '-f', 'lavfi', '-i', (Tone 440), '-f', 'lavfi', '-i', (Tone 880),
    '-filter_complex', "$quad;[0:a][1:a]join=inputs=2:channel_layout=stereo,volume=0.5[a]",
    '-map', '[v]', '-map', '[a]',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'veryfast', '-c:a', 'pcm_s16le'
)

# --- long.mkv: stereo.mkv's content for 20 seconds, for the cases that stop --
# part-way and come back (remembered position). Long enough that a resume
# point is well clear of the 5 s end-of-file margin the player applies.
$longSeconds = 20
$longQuad = $quad.Replace("d=$seconds", "d=$longSeconds")
$long = Join-Path $OutDir 'long.mkv'
Invoke-FFmpeg $long @(
    '-f', 'lavfi', '-i', (Tone 440 $longSeconds), '-f', 'lavfi', '-i', (Tone 880 $longSeconds),
    '-filter_complex', "$longQuad;[0:a][1:a]join=inputs=2:channel_layout=stereo,volume=0.5[a]",
    '-map', '[v]', '-map', '[a]',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'veryfast', '-c:a', 'pcm_s16le'
)

# --- chapters.mkv: stereo.mkv's content for 12 seconds, with three chapters --
# at 0, 4 and 8 s, written by ffmpeg from an ffmetadata file. For the web remote
# case: a playlist click on chaptered media must open the playlist entry, not
# jump to a chapter.
$chapterSeconds = 12
$chapterQuad = $quad.Replace("d=$seconds", "d=$chapterSeconds")
$chaptersMeta = Join-Path $OutDir 'chapters.ffmetadata'
$ffmetadata = @(
    'FFMETADATA1',
    '[CHAPTER]', 'TIMEBASE=1/1000', 'START=0',    'END=4000',  'title=one',
    '[CHAPTER]', 'TIMEBASE=1/1000', 'START=4000', 'END=8000',  'title=two',
    '[CHAPTER]', 'TIMEBASE=1/1000', 'START=8000', 'END=12000', 'title=three'
)
[IO.File]::WriteAllLines($chaptersMeta, $ffmetadata, [Text.UTF8Encoding]::new($false))
$chapters = Join-Path $OutDir 'chapters.mkv'
Invoke-FFmpeg $chapters @(
    '-f', 'lavfi', '-i', (Tone 440 $chapterSeconds), '-f', 'lavfi', '-i', (Tone 880 $chapterSeconds),
    '-f', 'ffmetadata', '-i', $chaptersMeta, '-map_chapters', '2',
    '-filter_complex', "$chapterQuad;[0:a][1:a]join=inputs=2:channel_layout=stereo,volume=0.5[a]",
    '-map', '[v]', '-map', '[a]',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'veryfast', '-c:a', 'pcm_s16le'
)

# --- third.mkv: stereo.mkv's picture with a tone of its own, 1600 Hz on ----
# both channels, so three clips are told apart by tone: stereo.mkv 440/880,
# twotracks.mkv (default track) 1200, third.mkv 1600. For the case that checks
# the order of a redirected multi-file open.
$third = Join-Path $OutDir 'third.mkv'
Invoke-FFmpeg $third @(
    '-f', 'lavfi', '-i', (Tone 1600),
    '-filter_complex', "$quad;[0:a]aformat=channel_layouts=stereo,volume=0.5[a]",
    '-map', '[v]', '-map', '[a]',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'veryfast', '-c:a', 'pcm_s16le'
)

# --- long_silent.mkv + dub.wav: long.mkv's picture with NO audio track, and -
# a dub to lay on it (20 s, 300 Hz both channels, 48 kHz). A video given with
# /dub must reach the playlist as one entry whose audio is the dub.
$longSilent = Join-Path $OutDir 'long_silent.mkv'
Invoke-FFmpeg $longSilent @(
    '-filter_complex', $longQuad,
    '-map', '[v]',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'veryfast'
)
$dub = Join-Path $OutDir 'dub.wav'
Invoke-FFmpeg $dub @(
    '-f', 'lavfi', '-i', (Tone 300 $longSeconds),
    '-af', 'aformat=channel_layouts=stereo,volume=0.5',
    '-c:a', 'pcm_s16le'
)

# --- twotracks.mkv: two audio tracks; the SECOND carries the default flag. --
# Track 1: English, 600 Hz both channels. Track 2: German, 1200 Hz, default.
$twotracks = Join-Path $OutDir 'twotracks.mkv'
Invoke-FFmpeg $twotracks @(
    '-f', 'lavfi', '-i', (Tone 600), '-f', 'lavfi', '-i', (Tone 1200),
    '-filter_complex', "$quad;[0:a]aformat=channel_layouts=stereo,volume=0.5[a1];[1:a]aformat=channel_layouts=stereo,volume=0.5[a2]",
    '-map', '[v]', '-map', '[a1]', '-map', '[a2]',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'veryfast', '-c:a', 'pcm_s16le',
    '-metadata:s:a:0', 'language=eng', '-metadata:s:a:1', 'language=ger',
    '-disposition:a:0', '0', '-disposition:a:1', 'default'
)

# --- forced.mkv: two audio tracks; the FIRST is forced, the SECOND default. -
# Track 1: 600 Hz both channels, forced and NOT default. Track 2: 1200 Hz,
# default and NOT forced. Neither carries a language, so no language
# preference in the profile can decide it instead: 9b4408c5c8 rates [default]
# over [forced] in SetupAudioStreams (#3935).
$forced = Join-Path $OutDir 'forced.mkv'
Invoke-FFmpeg $forced @(
    '-f', 'lavfi', '-i', (Tone 600), '-f', 'lavfi', '-i', (Tone 1200),
    '-filter_complex', "$quad;[0:a]aformat=channel_layouts=stereo,volume=0.5[a1];[1:a]aformat=channel_layouts=stereo,volume=0.5[a2]",
    '-map', '[v]', '-map', '[a1]', '-map', '[a2]',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'veryfast', '-c:a', 'pcm_s16le',
    '-disposition:a:0', 'forced', '-disposition:a:1', 'default'
)

# --- markup.mkv: stereo.mkv's content with markup for a title. --------------
# The segment title and the audio track's name are both an img tag with an
# onerror handler, for the web interface case: text from the media must reach
# its pages as text, never as markup.
$markup = Join-Path $OutDir 'markup.mkv'
Invoke-FFmpeg $markup @(
    '-f', 'lavfi', '-i', (Tone 440), '-f', 'lavfi', '-i', (Tone 880),
    '-filter_complex', "$quad;[0:a][1:a]join=inputs=2:channel_layout=stereo,volume=0.5[a]",
    '-map', '[v]', '-map', '[a]',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'veryfast', '-c:a', 'pcm_s16le',
    '-metadata', 'title=<img src=x onerror=alert(1)>', '-metadata:s:a:0', 'title=<img src=x onerror=alert(1)>'
)

# --- linebreak.mkv: stereo.mkv's content with line breaks in the title. ------
# The segment title is "First line", LF, "[Injected]", CR LF, "third=x": a
# second line that reads as an ini section header and a third that reads as a
# key, for the history case. The title reaches the history ini when the title
# bar shows the container title (TitleBarTextTitle=1).
$linebreak = Join-Path $OutDir 'linebreak.mkv'
Invoke-FFmpeg $linebreak @(
    '-f', 'lavfi', '-i', (Tone 440), '-f', 'lavfi', '-i', (Tone 880),
    '-filter_complex', "$quad;[0:a][1:a]join=inputs=2:channel_layout=stereo,volume=0.5[a]",
    '-map', '[v]', '-map', '[a]',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'veryfast', '-c:a', 'pcm_s16le',
    '-metadata', "title=First line`n[Injected]`r`nthird=x"
)

# --- subs.mkv: two ASS subtitle tracks; the SECOND carries the default flag. -
# Each track draws one solid band across the centre of the picture, magenta
# for track 1 and cyan for track 2, so the colour at the centre of a captured
# frame says which track was rendered (and the quadrant corners stay clear).
# ext.mkv + ext.ass: the same band as a sidecar file, for autoload.
function Write-BandAss {
    param([string] $Path, [string] $ColourAABBGGRR)
    $ass = @(
        '[Script Info]', 'ScriptType: v4.00+', 'PlayResX: 1280', 'PlayResY: 720', '',
        '[V4+ Styles]',
        'Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding',
        "Style: Band,Arial,40,&H$ColourAABBGGRR,&H$ColourAABBGGRR,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,5,0,0,0,1", '',
        '[Events]',
        'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text',
        'Dialogue: 0,0:00:00.00,0:00:30.00,Band,,0,0,0,,{\an5\pos(640,360)\p1}m -400 -60 l 400 -60 l 400 60 l -400 60{\p0}'
    )
    [IO.File]::WriteAllLines($Path, $ass, [Text.UTF8Encoding]::new($false))
}
$magenta = Join-Path $OutDir 'band-magenta.ass'   # AABBGGRR: B ff, G 00, R ff
$cyan    = Join-Path $OutDir 'band-cyan.ass'      # B ff, G ff, R 00
Write-BandAss $magenta '00FF00FF'
Write-BandAss $cyan    '00FFFF00'

$subs = Join-Path $OutDir 'subs.mkv'
Invoke-FFmpeg $subs @(
    '-f', 'lavfi', '-i', (Tone 440), '-f', 'lavfi', '-i', (Tone 880), '-i', $magenta, '-i', $cyan,
    '-filter_complex', "$quad;[0:a][1:a]join=inputs=2:channel_layout=stereo,volume=0.5[a]",
    '-map', '[v]', '-map', '[a]', '-map', '2:s', '-map', '3:s',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'veryfast', '-c:a', 'pcm_s16le', '-c:s', 'ass',
    '-metadata:s:s:0', 'language=eng', '-metadata:s:s:1', 'language=ger',
    '-disposition:s:0', '0', '-disposition:s:1', 'default'
)
Copy-Item $stereo (Join-Path $OutDir 'ext.mkv') -Force
Copy-Item $magenta (Join-Path $OutDir 'ext.ass') -Force

# --- rotated90.mp4: the quadrant picture with 90 degrees of display rotation -
# ffmpeg's own autorotation is taken as the reference for what "rotated
# correctly" means; reference-rotated90.png is that rendering.
$plain = Join-Path $OutDir 'quad.mp4'
Invoke-FFmpeg $plain @(
    '-f', 'lavfi', '-i', (Tone 440),
    '-filter_complex', "$quad;[0:a]aformat=channel_layouts=stereo,volume=0.5[a]",
    '-map', '[v]', '-map', '[a]',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'veryfast', '-c:a', 'aac'
)
$rotated = Join-Path $OutDir 'rotated90.mp4'
Invoke-FFmpeg $rotated @('-display_rotation', '90', '-i', $plain, '-c', 'copy')
$reference = Join-Path $OutDir 'reference-rotated90.png'
Invoke-FFmpeg $reference @('-i', $rotated, '-frames:v', '1', '-update', '1')

# --- still.png: one flat red 640x360 frame and nothing else. For the case ---
# that an image without a duration must not advance a playlist on its own.
$still = Join-Path $OutDir 'still.png'
Invoke-FFmpeg $still @(
    '-f', 'lavfi', '-i', 'color=c=red:s=640x360:r=30',
    '-frames:v', '1', '-update', '1'
)

# --- bluered.mkv: 1 s of blue, then 19 s of flat red, 1920x1080 at 5 fps, lossless ---
# For the stopped-paint case: stopped in the red part, the next frame the player may show
# is frame 0, blue, so any red seen after stop then pause or play is the stale pre-stop frame.
# The blue second carries a band of noise along the top (the centre stays flat blue), which
# makes frame 0 about 1.1 MB: decoding and mixing it takes long enough on a guest's software
# renderer for the stale paint to stay on screen across several reads. A flat frame 0 arrives
# within one read there, and the unfixed build passed. The red part is flat and cheap.
$bluered = Join-Path $OutDir 'bluered.mkv'
Invoke-FFmpeg $bluered @(
    '-f', 'lavfi', '-i', 'color=c=blue:s=1920x1080:r=5:d=1',
    '-f', 'lavfi', '-i', 'nullsrc=s=1920x400:r=5:d=1,geq=random(1)*255:128:128',
    '-f', 'lavfi', '-i', 'color=c=red:s=1920x1080:r=5:d=19',
    '-filter_complex', '[0:v][1:v]overlay=0:0,format=yuv420p[blue];[blue][2:v]concat=n=2:v=1:a=0[v]', '-map', '[v]',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'veryfast', '-g', '5', '-x264-params', 'qp=0'
)

# --- steps.mkv: 20 s of one sine stepping 300, 400, ... 1200 Hz every 2 s ---
# Segment k (2k..2k+2 s) is 300+100k Hz, so the audio says where playback is.
# Get-ToneTimeline.ps1 reads it back from a capture.
$steps = Join-Path $OutDir 'steps.mkv'
Invoke-FFmpeg $steps @(
    '-f', 'lavfi', '-i', "color=c=red:s=640x360:r=30:d=20",
    '-f', 'lavfi', '-i', "aevalsrc='0.5*sin(2*PI*(300+100*floor(t/2))*t)':s=48000:d=20",
    '-map', '0:v', '-map', '1:a', '-ac', '2',
    '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-preset', 'veryfast', '-c:a', 'pcm_s16le'
)

# --- tracknames.mp4: quad.mp4 plus one tx3g subtitle track named as in #634 ---
# The track is Chinese and named U+7B80 U+4F53 U+4E2D U+6587. Its hdlr name has
# the last byte of the last character zeroed (e6 96 87 -> e6 96 00), which is
# what the muxer behind clsid2/mpc-hc#634 wrote, so the hdlr name alone is not
# valid UTF-8. A trak/udta/name atom carries the whole name, as that file's did.
# ffmpeg writes moov after mdat, so growing moov moves no chunk offsets.
$trackName = [string]::new([char[]]@(0x7B80, 0x4F53, 0x4E2D, 0x6587))
$tracknames = Join-Path $OutDir 'tracknames.mp4'
if ($Force -or -not (Test-Path $tracknames)) {
    $namesSrt = Join-Path $OutDir 'tracknames.srt'
    [IO.File]::WriteAllText($namesSrt, "1`r`n00:00:00,000 --> 00:00:04,000`r`nsubtitle line`r`n")
    $namesPlain = Join-Path $OutDir 'tracknames-plain.mp4'
    Remove-Item $namesPlain -ErrorAction SilentlyContinue
    Invoke-FFmpeg $namesPlain @(
        '-i', $plain, '-i', $namesSrt, '-map', '0', '-map', '1', '-c', 'copy', '-c:s', 'mov_text',
        '-metadata:s:s:0', 'language=chi', '-metadata:s:s:0', "handler_name=$trackName"
    )
    $b = [IO.File]::ReadAllBytes($namesPlain)
    $be32 = { param([long] $p) ([long] $b[$p] -shl 24) -bor ([long] $b[$p + 1] -shl 16) -bor ([long] $b[$p + 2] -shl 8) -bor [long] $b[$p + 3] }
    $atoms = {
        param([long] $start, [long] $end)
        for ($p = $start; $p + 8 -le $end; ) {
            $size = & $be32 $p
            if ($size -lt 8) { throw "tracknames: bad atom size at $p" }
            [pscustomobject]@{ pos = $p; size = $size; type = [Text.Encoding]::ASCII.GetString($b, $p + 4, 4) }
            $p += $size
        }
    }
    $child = { param($parent, [string] $type) & $atoms ($parent.pos + 8) ($parent.pos + $parent.size) | Where-Object type -eq $type | Select-Object -First 1 }
    $moov = & $atoms 0 $b.Length | Where-Object type -eq 'moov'
    if (-not $moov -or $moov.pos + $moov.size -ne $b.Length) { throw 'tracknames: moov is not the last atom' }
    $trak = $null; $hdlr = $null
    foreach ($t in @(& $atoms ($moov.pos + 8) ($moov.pos + $moov.size) | Where-Object type -eq 'trak')) {
        $h = & $child (& $child $t 'mdia') 'hdlr'
        if ([Text.Encoding]::ASCII.GetString($b, $h.pos + 16, 4) -in 'sbtl', 'text') { $trak = $t; $hdlr = $h; break }
    }
    if (-not $trak) { throw 'tracknames: no subtitle trak' }
    if (& $child $trak 'udta') { throw 'tracknames: the subtitle trak already has a udta' }
    $nul = [Array]::IndexOf($b, [byte] 0, [int] ($hdlr.pos + 32))
    if ($nul -le $hdlr.pos + 32 -or $nul -ge $hdlr.pos + $hdlr.size) { throw 'tracknames: no hdlr name' }
    $b[$nul - 1] = 0
    $nameBytes = [Text.Encoding]::UTF8.GetBytes($trackName)
    $udta = [byte[]]::new(16 + $nameBytes.Length)
    $sizeBytes = { param([long] $v) [byte[]]@((($v -shr 24) -band 255), (($v -shr 16) -band 255), (($v -shr 8) -band 255), ($v -band 255)) }
    [Array]::Copy((& $sizeBytes $udta.Length), 0, $udta, 0, 4)
    [Array]::Copy([Text.Encoding]::ASCII.GetBytes('udta'), 0, $udta, 4, 4)
    [Array]::Copy((& $sizeBytes (8 + $nameBytes.Length)), 0, $udta, 8, 4)
    [Array]::Copy([Text.Encoding]::ASCII.GetBytes('name'), 0, $udta, 12, 4)
    [Array]::Copy($nameBytes, 0, $udta, 16, $nameBytes.Length)
    [Array]::Copy((& $sizeBytes ($trak.size + $udta.Length)), 0, $b, $trak.pos, 4)
    [Array]::Copy((& $sizeBytes ($moov.size + $udta.Length)), 0, $b, $moov.pos, 4)
    $at = [int] ($trak.pos + $trak.size)
    $out = [byte[]]::new($b.Length + $udta.Length)
    [Array]::Copy($b, 0, $out, 0, $at)
    [Array]::Copy($udta, 0, $out, $at, $udta.Length)
    [Array]::Copy($b, $at, $out, $at + $udta.Length, $b.Length - $at)
    [IO.File]::WriteAllBytes($tracknames, $out)
    Remove-Item $namesPlain, $namesSrt
}

# Read the reference back: which colour ended up in which corner, and the
# rotated picture's shape. A quarter of the way in from each corner is well
# inside a quadrant.
Add-Type -AssemblyName System.Drawing
$bmp = [System.Drawing.Bitmap]::FromFile($reference)
try {
    $name = {
        param($c)
        if ($c.R -gt 200 -and $c.G -gt 200 -and $c.B -gt 200) { 'white' }
        elseif ($c.R -gt 200 -and $c.G -lt 60 -and $c.B -lt 60) { 'red' }
        elseif ($c.G -gt 200 -and $c.R -lt 60 -and $c.B -lt 60) { 'green' }
        elseif ($c.B -gt 200 -and $c.R -lt 60 -and $c.G -lt 60) { 'blue' }
        else { "other($($c.R),$($c.G),$($c.B))" }
    }
    $w = $bmp.Width; $h = $bmp.Height
    $rotatedCorners = [ordered]@{
        topLeft     = & $name $bmp.GetPixel([int]($w / 4), [int]($h / 4))
        topRight    = & $name $bmp.GetPixel([int]($w * 3 / 4), [int]($h / 4))
        bottomLeft  = & $name $bmp.GetPixel([int]($w / 4), [int]($h * 3 / 4))
        bottomRight = & $name $bmp.GetPixel([int]($w * 3 / 4), [int]($h * 3 / 4))
    }
    $rotatedSize = @($w, $h)
} finally { $bmp.Dispose() }

# Flat fields for the renderer cases: one constant Y over the whole frame, so what should come out
# of the conversion can be worked out from the file. They are longer than the other clips because
# the renderer takes several seconds to get going on a guest with no GPU, and the capture has to
# land well inside playback. Lossless would be truest but decodes too slowly there; a flat field at
# crf 16 comes back as the same code value, which is checked here rather than assumed.
function New-FlatField {
    param([string] $Target, [int] $Y, [int] $Depth, [string] $Transfer, [int] $Seconds = 25)
    if ((Test-Path $Target) -and -not $Force) { return }
    $w = 1280; $h = 720
    $raw = Join-Path ([IO.Path]::GetTempPath()) ('flatfield-{0}.raw' -f [guid]::NewGuid())
    try {
        if ($Depth -eq 10) {
            $luma = [byte[]]::new($w * $h * 2)
            for ($i = 0; $i -lt $luma.Length; $i += 2) { $luma[$i] = $Y -band 0xFF; $luma[$i + 1] = ($Y -shr 8) -band 0xFF }
            $chroma = [byte[]]::new($w * $h)      # 512 little endian, neutral
            for ($i = 0; $i -lt $chroma.Length; $i += 2) { $chroma[$i] = 0; $chroma[$i + 1] = 2 }
            $pix = 'yuv420p10le'
            $transferParam = if ($Transfer -eq 'hlg') { 'arib-std-b67' } else { 'smpte2084' }
            $enc = @('-c:v', 'libx265', '-x265-params',
                     "colorprim=bt2020:transfer=${transferParam}:colormatrix=bt2020nc:crf=16:range=limited")
        } else {
            $luma = [byte[]]::new($w * $h)
            for ($i = 0; $i -lt $luma.Length; $i++) { $luma[$i] = $Y }
            $chroma = [byte[]]::new($w * $h / 2)
            for ($i = 0; $i -lt $chroma.Length; $i++) { $chroma[$i] = 128 }
            $pix = 'yuv420p'
            $enc = @('-c:v', 'libx264', '-preset', 'ultrafast', '-crf', '16', '-x264-params',
                     'colorprim=bt709:transfer=bt709:colormatrix=bt709:range=tv')
        }
        $fs = [IO.File]::Create($raw)
        $fs.Write($luma, 0, $luma.Length); $fs.Write($chroma, 0, $chroma.Length)
        $fs.Close()

        & $ffmpeg -hide_banner -loglevel error -y -f rawvideo -pix_fmt $pix -s "${w}x${h}" -r 24 `
            -color_range tv -stream_loop -1 -t $Seconds -i $raw @enc -pix_fmt $pix -color_range tv $Target
        if ($LASTEXITCODE -ne 0) { throw "ffmpeg failed producing $Target" }

        # It is not the clip you asked for until it decodes back to the same value. ffmpeg writes the
        # frame to a file rather than through a pipe: PowerShell's redirection is text oriented, and it
        # loses the second byte of every 10 bit sample, which reads as a clip holding the wrong value.
        & $ffmpeg -hide_banner -loglevel error -y -i $Target -frames:v 1 -f rawvideo -pix_fmt $pix "$raw.chk"
        if ($LASTEXITCODE -ne 0) { throw "ffmpeg could not read back $Target" }
        $bytes = [IO.File]::ReadAllBytes("$raw.chk")
        # [int] on both: -bor with a byte on the left gives a byte back, and 633 truncates to 121
        $got = if ($Depth -eq 10) { ([int]$bytes[0]) -bor ([int]$bytes[1] -shl 8) } else { [int]$bytes[0] }
        if ($got -ne $Y) { throw "$Target holds Y $got, not the $Y it was given" }
        Write-Host ("  {0}: Y {1}, {2} bit {3}" -f (Split-Path $Target -Leaf), $Y, $Depth, $Transfer)
    } finally {
        Remove-Item $raw, "$raw.chk" -ErrorAction SilentlyContinue
    }
}

# 10 bit limited range code for a PQ or HLG signal level, and 8 bit for the SDR one
$pq = { param([double] $v) [int][math]::Round($v * (940 - 64) + 64) }
New-FlatField (Join-Path $OutDir 'flat_sdr.mkv')   128          8  'bt709'
New-FlatField (Join-Path $OutDir 'flat_pq065.mkv') (& $pq 0.65) 10 'pq'
New-FlatField (Join-Path $OutDir 'flat_pq025.mkv') (& $pq 0.25) 10 'pq'
# HLG at signal 0.5, for the EVR-CP HLG-to-SDR case: the conversion's math gives 96.4,
# an unconverted (washed-out) rendering shows the signal as-is (measured 126.4 on 2.8.2).
New-FlatField (Join-Path $OutDir 'flat_hlg.mkv')   (& $pq 0.5)  10 'hlg' 15

# --- rg.flac: 8 s of 440 Hz stereo at half amplitude, tagged with a ----------
# REPLAYGAIN_TRACK_GAIN of -6.00 dB. For the ReplayGain case: gain on vs gain
# off must differ by 6 dB in the captured RMS. No peak tag, so the clipping
# guard (on by default) has nothing to clamp.
$rg = Join-Path $OutDir 'rg.flac'
Invoke-FFmpeg $rg @(
    '-f', 'lavfi', '-i', (Tone 440 8),
    '-af', 'aformat=channel_layouts=stereo,volume=0.5',
    '-c:a', 'flac',
    '-metadata', 'REPLAYGAIN_TRACK_GAIN=-6.00 dB'
)

# --- album.mp3/.flac/.m4a, noalbum.mp3: 10 s of 440 Hz, tagged -------------
# For the album cases (#4497): the same title, artist and album in an ID3v2
# TALB, a FLAC ALBUM comment and an MP4 (c)alb atom, which ffmpeg all calls
# "album". noalbum.mp3 has the title and artist but no album, so its
# information bar still has lines and only the Album line must be missing.
$albumTags = @('-metadata', 'title=Tone Study', '-metadata', 'artist=Test Ensemble')
foreach ($ext in 'mp3', 'flac', 'm4a') {
    Invoke-FFmpeg (Join-Path $OutDir "album.$ext") (@('-f', 'lavfi', '-i', (Tone 440 10), '-map_metadata', '-1', '-fflags', '+bitexact') + $albumTags + @('-metadata', 'album=Sine Sessions'))
}
Invoke-FFmpeg (Join-Path $OutDir 'noalbum.mp3') (@('-f', 'lavfi', '-i', (Tone 440 10), '-map_metadata', '-1', '-fflags', '+bitexact') + $albumTags)

# --- subshift.mkv: long.mkv with an SRT track holding a cue every second ----
# (default) and the cyan band ASS as track 2. "Next subtitle" on the SRT track
# leaves an index into the Subresync bar's list; with RenderSSAUsingLibass=1
# track 2 is one the bar cannot edit, so switching to it empties the bar, and a
# shift used that index on the empty bar (fixed on patch771).
$subshift = Join-Path $OutDir 'subshift.mkv'
if ($Force -or -not (Test-Path $subshift)) {
    $cues = Join-Path $OutDir 'cues.srt'
    $lines = foreach ($i in 1..($longSeconds - 1)) {
        $from = [TimeSpan]::FromSeconds($i); $to = [TimeSpan]::FromSeconds($i + 0.5)
        "$i"; ('{0:hh\:mm\:ss\,fff} --> {1:hh\:mm\:ss\,fff}' -f $from, $to); "cue $i"; ''
    }
    [IO.File]::WriteAllLines($cues, [string[]]$lines, [Text.UTF8Encoding]::new($false))
    Invoke-FFmpeg $subshift @(
        '-i', $long, '-i', $cues, '-i', $cyan,
        '-map', '0:v', '-map', '0:a', '-map', '1:s', '-map', '2:s',
        '-c:v', 'copy', '-c:a', 'copy', '-c:s:0', 'srt', '-c:s:1', 'ass',
        '-disposition:s:0', 'default', '-disposition:s:1', '0'
    )
    Remove-Item $cues
}

# --- autocopy.mkv: long.mkv with one ASS line, from 1 s to 15 s, embedded as -
# the default track (a fresh profile does not enable a track that is not), and
# autocopy-ext.mkv + autocopy-ext.ass: the same line as a sidecar. The line has
# override blocks, a hard space and a line break, so auto-copy has to strip
# them: its text is "Auto-copy line" and "second row" on two lines. With
# RenderSSAUsingLibass=1 the embedded track is fed to libass only, and
# auto-copy, which read the internal renderer's parse, copied nothing for it
# (ledger S18, fixed on patch862).
$autocopyAss = Join-Path $OutDir 'autocopy-ext.ass'
[IO.File]::WriteAllLines($autocopyAss, @(
    '[Script Info]', 'ScriptType: v4.00+', 'PlayResX: 1280', 'PlayResY: 720', '',
    '[V4+ Styles]',
    'Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding',
    'Style: Default,Arial,40,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,30,1', '',
    '[Events]',
    'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text',
    'Dialogue: 0,0:00:01.00,0:00:15.00,Default,,0,0,0,,{\an8}{\b1}Auto-copy\h{\i1}line{\i0}\Nsecond row{\b0}'
), [Text.UTF8Encoding]::new($false))
$autocopy = Join-Path $OutDir 'autocopy.mkv'
Invoke-FFmpeg $autocopy @(
    '-i', $long, '-i', $autocopyAss,
    '-map', '0:v', '-map', '0:a', '-map', '1:s',
    '-c:v', 'copy', '-c:a', 'copy', '-c:s', 'ass',
    '-disposition:s:0', 'default'
)
Copy-Item $long (Join-Path $OutDir 'autocopy-ext.mkv') -Force

# --- tail.dsm: stereo.mkv's tones as 16 bit PCM in a DirectShow Media file, --
# with two zero bytes after the last packet. ffmpeg cannot write DSM, so the
# packets are written here (layout from DSMMuxer.cpp): a file info packet, one
# media type packet, then a sample packet per 100 ms, every one a sync point,
# and no sync point table, so a seek takes FindSyncPoint's scan. Fewer than
# three bytes left after a packet made the splitter's Sync() return without
# moving, and every caller looped on it at full CPU (fixed on patch770).
$tailDsm = Join-Path $OutDir 'tail.dsm'
if ($Force -or -not (Test-Path $tailDsm)) {
    $raw = Join-Path $OutDir 'tail.pcm'
    Invoke-FFmpeg $raw @(
        '-f', 'lavfi', '-i', (Tone 440), '-f', 'lavfi', '-i', (Tone 880),
        '-filter_complex', '[0:a][1:a]join=inputs=2:channel_layout=stereo,volume=0.5[a]',
        '-map', '[a]', '-c:a', 'pcm_s16le', '-f', 's16le'
    )
    $pcm = [IO.File]::ReadAllBytes($raw)
    Remove-Item $raw
    $ms = [IO.MemoryStream]::new()
    $be = { param([uint64] $v, [int] $n) for ($i = $n - 1; $i -ge 0; $i--) { $ms.WriteByte([byte](($v -shr (8 * $i)) -band 0xFF)) } }
    # sync word "DSMS", 5 bits of packet type, 3 bits of length size minus one (always 4 bytes here)
    $header = { param([int] $type, [uint64] $len) & $be 0x44534D53 4; $ms.WriteByte([byte](($type -shl 3) -bor 3)); & $be $len 4 }
    $guid = { param([string] $g) $ms.Write(([guid]$g).ToByteArray(), 0, 16) }

    & $header 0 1                                   # DSMP_FILEINFO: the version, no keys
    $ms.WriteByte(1)

    # WAVEFORMATEX: PCM, 2 channels, 48000 Hz, 192000 bytes/s, block 4, 16 bits, no extra
    $wfx = [byte[]](1,0, 2,0, 0x80,0xBB,0,0, 0x00,0xEE,2,0, 4,0, 16,0, 0,0)
    & $header 2 (1 + 16 * 3 + 4 + $wfx.Length)      # DSMP_MEDIATYPE
    $ms.WriteByte(0)                                # track 0
    & $guid '73647561-0000-0010-8000-00aa00389b71'  # MEDIATYPE_Audio
    & $guid '00000001-0000-0010-8000-00aa00389b71'  # MEDIASUBTYPE_PCM
    & $be 0x80000004L 4                             # fixed size samples, not temporal, sample size 4
    & $guid '05589f81-c356-11ce-bf01-00aa0055595a'  # FORMAT_WaveFormatEx
    $ms.Write($wfx, 0, $wfx.Length)

    $chunk = 19200                                  # 100 ms
    for ($off = 0; $off -lt $pcm.Length; $off += $chunk) {
        $n = [math]::Min($chunk, $pcm.Length - $off)
        & $header 4 (2 + 4 + 3 + $n)                # DSMP_SAMPLE
        $ms.WriteByte(0)                            # track 0
        $ms.WriteByte(0xA3)                         # sync point, positive, 4 byte start, 3 byte duration
        & $be ([uint64]($off / 192000 * 1e7)) 4
        & $be ([uint64]($n / 192000 * 1e7)) 3
        $ms.Write($pcm, $off, $n)
    }
    $ms.WriteByte(0); $ms.WriteByte(0)
    [IO.File]::WriteAllBytes($tailDsm, $ms.ToArray())
}

# --- RAR fixtures, for the RARFileSource cases. Stored (-m0): the source -----
# filter only plays uncompressed members. They need rar.exe on the host;
# without it they stay absent and the RAR cases report themselves skipped.
$rarExe = 'C:\Program Files\WinRAR\Rar.exe'
$rarNames = @('two-entry.rar')
$rarMissing = @($rarNames | Where-Object { -not (Test-Path (Join-Path $OutDir $_)) })
if ((Test-Path $rarExe) -and ($Force -or $rarMissing.Count)) {
    $rarWork = Join-Path $OutDir 'rar-work'
    if (Test-Path $rarWork) { Remove-Item $rarWork -Recurse -Force }
    New-Item -ItemType Directory $rarWork | Out-Null
    try {
        # Two entries in one archive, stereo.mkv first: the order ScanArchive lists them.
        & $rarExe a -m0 -ep -idq (Join-Path $rarWork 'two-entry.rar') $stereo $third | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "rar failed producing two-entry.rar" }
        Copy-Item (Join-Path $rarWork 'two-entry.rar') $OutDir
        Write-Host "  RAR fixture: two-entry.rar"
    } finally {
        Remove-Item $rarWork -Recurse -Force
    }
} elseif ($rarMissing.Count) {
    Write-Host "  rar.exe not found at $rarExe -- the RAR fixtures ($($rarMissing -join ', ')) were not built and their cases will report skipped"
}

$clips = [ordered]@{
    generated = (Get-Date).ToString('o')
    seconds   = $seconds
    clips     = [ordered]@{
        'stereo.mkv' = [ordered]@{
            picture = [ordered]@{ width = 1280; height = 720; corners = [ordered]@{ topLeft = 'red'; topRight = 'green'; bottomLeft = 'blue'; bottomRight = 'white' } }
            audio   = @([ordered]@{ track = 1; default = $true; tones = @(440, 880) })
        }
        'long.mkv' = [ordered]@{
            seconds = $longSeconds
            picture = [ordered]@{ width = 1280; height = 720; corners = [ordered]@{ topLeft = 'red'; topRight = 'green'; bottomLeft = 'blue'; bottomRight = 'white' } }
            audio   = @([ordered]@{ track = 1; default = $true; tones = @(440, 880) })
        }
        'twotracks.mkv' = [ordered]@{
            picture = [ordered]@{ width = 1280; height = 720; corners = [ordered]@{ topLeft = 'red'; topRight = 'green'; bottomLeft = 'blue'; bottomRight = 'white' } }
            audio   = @(
                [ordered]@{ track = 1; language = 'eng'; default = $false; tones = @(600, 600) }
                [ordered]@{ track = 2; language = 'ger'; default = $true;  tones = @(1200, 1200) }
            )
        }
        'forced.mkv' = [ordered]@{
            picture = [ordered]@{ width = 1280; height = 720; corners = [ordered]@{ topLeft = 'red'; topRight = 'green'; bottomLeft = 'blue'; bottomRight = 'white' } }
            audio   = @(
                [ordered]@{ track = 1; default = $false; forced = $true;  tones = @(600, 600) }
                [ordered]@{ track = 2; default = $true;  forced = $false; tones = @(1200, 1200) }
            )
        }
        'chapters.mkv' = [ordered]@{
            seconds  = $chapterSeconds
            picture  = [ordered]@{ width = 1280; height = 720; corners = [ordered]@{ topLeft = 'red'; topRight = 'green'; bottomLeft = 'blue'; bottomRight = 'white' } }
            audio    = @([ordered]@{ track = 1; default = $true; tones = @(440, 880) })
            chapters = @(
                [ordered]@{ start = 0; end = 4 }
                [ordered]@{ start = 4; end = 8 }
                [ordered]@{ start = 8; end = 12 }
            )
        }
        'third.mkv' = [ordered]@{
            picture = [ordered]@{ width = 1280; height = 720; corners = [ordered]@{ topLeft = 'red'; topRight = 'green'; bottomLeft = 'blue'; bottomRight = 'white' } }
            audio   = @([ordered]@{ track = 1; default = $true; tones = @(1600, 1600) })
        }
        'long_silent.mkv' = [ordered]@{
            seconds = $longSeconds
            picture = [ordered]@{ width = 1280; height = 720; corners = [ordered]@{ topLeft = 'red'; topRight = 'green'; bottomLeft = 'blue'; bottomRight = 'white' } }
        }
        'dub.wav' = [ordered]@{
            seconds = $longSeconds
            audio   = @([ordered]@{ track = 1; default = $true; tones = @(300, 300) })
        }
        'subs.mkv' = [ordered]@{
            picture   = [ordered]@{ width = 1280; height = 720; corners = [ordered]@{ topLeft = 'red'; topRight = 'green'; bottomLeft = 'blue'; bottomRight = 'white' } }
            audio     = @([ordered]@{ track = 1; default = $true; tones = @(440, 880) })
            subtitles = @(
                [ordered]@{ track = 1; language = 'eng'; default = $false; band = 'magenta' }
                [ordered]@{ track = 2; language = 'ger'; default = $true;  band = 'cyan' }
            )
        }
        'ext.mkv' = [ordered]@{
            picture   = [ordered]@{ width = 1280; height = 720; corners = [ordered]@{ topLeft = 'red'; topRight = 'green'; bottomLeft = 'blue'; bottomRight = 'white' } }
            audio     = @([ordered]@{ track = 1; default = $true; tones = @(440, 880) })
            sidecar   = [ordered]@{ file = 'ext.ass'; band = 'magenta' }
        }
        'flat_sdr.mkv' = [ordered]@{
            seconds = 25
            field   = [ordered]@{ code = 128; depth = 8; range = 'limited'; transfer = 'bt709' }
        }
        'flat_pq065.mkv' = [ordered]@{
            seconds = 25
            field   = [ordered]@{ code = (& $pq 0.65); depth = 10; range = 'limited'; transfer = 'pq'; pq = 0.65 }
        }
        'flat_pq025.mkv' = [ordered]@{
            seconds = 25
            field   = [ordered]@{ code = (& $pq 0.25); depth = 10; range = 'limited'; transfer = 'pq'; pq = 0.25 }
        }
        'flat_hlg.mkv' = [ordered]@{
            seconds = 15
            field   = [ordered]@{ code = (& $pq 0.5); depth = 10; range = 'limited'; transfer = 'hlg'; hlg = 0.5 }
        }
        'rg.flac' = [ordered]@{
            seconds = 8
            audio   = @([ordered]@{ track = 1; default = $true; tones = @(440, 440) })
            replayGainTrackDb = -6.0
        }
        'album.mp3'   = [ordered]@{ seconds = 10; tags = [ordered]@{ title = 'Tone Study'; artist = 'Test Ensemble'; album = 'Sine Sessions' } }
        'album.flac'  = [ordered]@{ seconds = 10; tags = [ordered]@{ title = 'Tone Study'; artist = 'Test Ensemble'; album = 'Sine Sessions' } }
        'album.m4a'   = [ordered]@{ seconds = 10; tags = [ordered]@{ title = 'Tone Study'; artist = 'Test Ensemble'; album = 'Sine Sessions' } }
        'noalbum.mp3' = [ordered]@{ seconds = 10; tags = [ordered]@{ title = 'Tone Study'; artist = 'Test Ensemble'; album = '' } }
        'tail.dsm' = [ordered]@{
            audio = @([ordered]@{ track = 1; default = $true; tones = @(440, 880) })
            note  = 'PCM in DSM, two zero bytes after the last packet'
        }
        'subshift.mkv' = [ordered]@{
            seconds = $longSeconds
            note    = 'long.mkv plus an SRT track with a cue at every whole second from 1 s (default) and the cyan band ASS as track 2'
        }
        'autocopy.mkv' = [ordered]@{
            seconds  = $longSeconds
            note     = 'long.mkv plus one embedded ASS line (default track), 1 s to 15 s, with override tags'
            autocopy = "Auto-copy line`r`nsecond row"
        }
        'autocopy-ext.mkv' = [ordered]@{
            seconds  = $longSeconds
            sidecar  = [ordered]@{ file = 'autocopy-ext.ass' }
            autocopy = "Auto-copy line`r`nsecond row"
        }
        'rotated90.mp4' = [ordered]@{
            picture = [ordered]@{ width = $rotatedSize[0]; height = $rotatedSize[1]; corners = $rotatedCorners; note = 'as rendered by ffmpeg with autorotation' }
            audio   = @([ordered]@{ track = 1; default = $true; tones = @(440, 440) })
        }
        'still.png' = [ordered]@{
            note = 'a single flat red 640x360 frame; played through the still-image source it has no duration and no audio'
        }
        'bluered.mkv' = [ordered]@{ seconds = 20; note = 'flat blue for the first second, flat red after; no audio' }
        'steps.mkv' = [ordered]@{ seconds = 20; note = 'sine 300+100k Hz in segment k = 2k..2k+2 s' }
        'tracknames.mp4' = [ordered]@{
            audio         = @([ordered]@{ track = 1; default = $true; tones = @(440, 440) })
            subtitleNames = @($trackName)
            note          = 'quad.mp4 plus one chi tx3g track: hdlr name with its last byte zeroed, the whole name in trak/udta/name'
        }
    }
}
$clips | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $OutDir 'clips.json')
Write-Host "Clips in $OutDir"
$clips.clips.'rotated90.mp4'.picture | ConvertTo-Json -Compress | Write-Host
