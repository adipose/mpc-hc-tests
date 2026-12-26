# Runs on the target beside the player: an HTTP server on 127.0.0.1 that breaks the connection part-way, for the
# cases about dropped network streams. It serves -First to the first request, sends its first -CutBytes bytes, then
# resets the connection. What a later request gets depends on -Mode:
#   live   -First without a Content-Length, like internet radio; later requests get the whole of -Second
#   sized  -First with its Content-Length, a finite file; later requests get the whole of -Second, with its length
#   hang   like live, but a later request is accepted and never answered
# No answer has an Accept-Ranges header, so ffmpeg treats every one of them as a stream it cannot seek.
#
# -Second is a different tone from -First, so a capture of the sound says whether the player asked again.
#
# One JSON object per line goes to -Log: {at, what, detail}. The file appears once the server is listening. The
# server runs until it is killed.
param(
    [Parameter(Mandatory)] [ValidateSet('live', 'sized', 'hang')] [string] $Mode,
    [Parameter(Mandatory)] [int] $Port,
    [Parameter(Mandatory)] [string] $First,
    [Parameter(Mandatory)] [string] $Second,
    [Parameter(Mandatory)] [int] $CutBytes,
    [Parameter(Mandatory)] [int] $BytesPerSec,
    [string] $ContentType = 'audio/mpeg',
    [Parameter(Mandatory)] [string] $Log
)

$ErrorActionPreference = 'Stop'

function Write-Entry {
    param([string] $What, [string] $Detail = '')
    $line = [ordered]@{ at = (Get-Date).ToString('o'); what = $What; detail = $Detail } | ConvertTo-Json -Compress
    [IO.File]::AppendAllText($Log, "$line`r`n")
}

# The request up to its blank line; '' when the client closed or stayed silent instead of asking for anything.
function Read-Request {
    param([Net.Sockets.Socket] $Socket)
    $Socket.ReceiveTimeout = 5000
    $buffer = [byte[]]::new(4096)
    $text = ''
    while (-not $text.Contains("`r`n`r`n")) {
        try { $n = $Socket.Receive($buffer) } catch [Net.Sockets.SocketException] { return '' }
        if ($n -eq 0) { return '' }
        $text += [Text.Encoding]::ASCII.GetString($buffer, 0, $n)
    }
    $text
}

function Send-Header {
    param([Net.Sockets.Socket] $Socket, [long] $Length = -1)
    $header = "HTTP/1.1 200 OK`r`nContent-Type: $ContentType`r`nCache-Control: no-cache`r`nConnection: close`r`n"
    if ($Length -ge 0) { $header += "Content-Length: $Length`r`n" }
    [void] $Socket.Send([Text.Encoding]::ASCII.GetBytes("$header`r`n"))
}

# The first $Count bytes, three seconds of sound at once and the rest at playing speed. A real station does the
# same, and it leaves the player little unread data in its socket when the reset comes, which would be lost.
function Send-Paced {
    param([Net.Sockets.Socket] $Socket, [byte[]] $Bytes, [int] $Count)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $sent = 0
    while ($sent -lt $Count) {
        $n = [math]::Min(4096, $Count - $sent)
        $sent += $Socket.Send($Bytes, $sent, $n, [Net.Sockets.SocketFlags]::None)
        $aheadMs = 1000.0 * $sent / $BytesPerSec - 3000 - $clock.ElapsedMilliseconds
        if ($aheadMs -gt 0) { Start-Sleep -Milliseconds ([int] $aheadMs) }
    }
}

$firstBytes = [IO.File]::ReadAllBytes($First)
$secondBytes = [IO.File]::ReadAllBytes($Second)
if ($CutBytes -ge $firstBytes.Length) { throw "$First is only $($firstBytes.Length) bytes, it cannot be cut at $CutBytes" }

$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $Port)
$listener.Start()
Write-Entry 'listening' $Mode

# Set only once this server has reset a connection itself: a client that opens the stream to look at it and closes
# again does not use up the one drop.
$dropped = $false
while ($true) {
    # A bare socket, not a TcpClient: closing a TcpClient whose stream was used shuts the connection down first, which
    # sends a FIN. The player would see a clean end of the stream, and the cases need a broken one.
    $socket = $listener.AcceptSocket()
    try {
        $request = Read-Request $socket
        if (-not $request) { Write-Entry 'no-request'; continue }
        Write-Entry 'request' ($request -split "`r`n")[0]

        if (-not $dropped) {
            Send-Header $socket $(if ($Mode -eq 'sized') { $firstBytes.Length } else { -1 })
            Send-Paced $socket $firstBytes $CutBytes
            Start-Sleep -Seconds 1      # time to read what is still in the socket
            $socket.LingerState = [Net.Sockets.LingerOption]::new($true, 0)     # makes the close a reset
            $socket.Close()
            $dropped = $true
            Write-Entry 'reset' "after $CutBytes bytes"
        } elseif ($Mode -eq 'hang') {
            Write-Entry 'hanging'
            $socket.ReceiveTimeout = 0
            try { [void] $socket.Receive([byte[]]::new(1)) } catch [Net.Sockets.SocketException] { }
            Write-Entry 'client-gone'
        } else {
            Send-Header $socket $(if ($Mode -eq 'sized') { $secondBytes.Length } else { -1 })
            Send-Paced $socket $secondBytes $secondBytes.Length
            $socket.Shutdown([Net.Sockets.SocketShutdown]::Send)                # a clean end
            $socket.ReceiveTimeout = 5000
            try { while ($socket.Receive([byte[]]::new(1024)) -gt 0) { } } catch [Net.Sockets.SocketException] { }
            Write-Entry 'second-sent'
        }
    } catch [Net.Sockets.SocketException] {
        Write-Entry 'client-gone' $_.Exception.Message
    } finally {
        $socket.Close()
    }
}
