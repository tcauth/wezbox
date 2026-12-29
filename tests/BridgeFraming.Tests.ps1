# The Connection pane bridge reads reconnect frames that Lua types with
# pane:send_text(json .. '\r'). Frames must complete on CR, CRLF, or LF, and the
# real bridge must deliver a CR-terminated request to the supervisor when its
# stdin is a terminal (the macOS/Linux .NET console reads the PTY with -icrnl).
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
$script:checks = 0
function Assert {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:checks++
}
if (-not ('WezboxPipeBridge' -as [type])) { Add-Type -Path "$source/lib/ClientEvents.cs" }

# Framing contract with redirected stdin.
$read = [WezboxPipeBridge].GetMethod('ReadConsoleFrame', [Reflection.BindingFlags]'NonPublic,Static')
$originalInput = [Console]::In
$oversized = 'x' * 5000
$frames = [IO.StringReader]::new("{`"a`":1}`r{`"b`":2}`r`n`r`n{`"c`":3}`n`r`r$oversized`r{`"d`":4}`r{`"tail`":5}")
try {
    [Console]::SetIn($frames)
    $got = @()
    while ($true) {
        $frame = $read.Invoke($null, @())
        if ($null -eq $frame) { break }
        $got += $frame
    }
} finally {
    [Console]::SetIn($originalInput)
    $frames.Dispose()
}
Assert ($got.Count -eq 5) "Bridge reads five frames, got $($got.Count): $($got -join ' | ')"
Assert ($got[0] -ceq '{"a":1}') 'A CR-terminated frame completes without waiting for LF'
Assert ($got[1] -ceq '{"b":2}') 'A CRLF-terminated frame completes once'
Assert ($got[2] -ceq '{"c":3}') 'Blank lines between frames are skipped and LF still terminates'
Assert ($got[3] -ceq '{}') 'An oversized frame is still bounded and replaced'
Assert ($got[4] -ceq '{"d":4}') 'Framing recovers after an oversized frame'

# End to end through a real terminal: the same path WezTerm's send_text uses.
$python = Get-Command python3 -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($IsWindows) {
    Write-Host "PASS: $script:checks bridge framing checks (PTY check runs on macOS/Linux)"
    return
}
if (-not $python) { throw 'python3 is required for the PTY bridge test.' }
$root = '/tmp/wezbox-' + [guid]::NewGuid().ToString('N')
[IO.Directory]::CreateDirectory($root,
    [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute) | Out-Null
$endpoint = Join-Path $root 'bridge'
$ready = Join-Path $root 'ready'
$done = Join-Path $root 'done'
$child = Join-Path $root 'child.ps1'
$driver = Join-Path $root 'driver.py'
$events = $null
$process = $null
try {
    $quotedSource = $source.Replace("'", "''")
    $quotedEndpoint = $endpoint.Replace("'", "''")
    [IO.File]::WriteAllText($child, @"
Add-Type -Path '$quotedSource/lib/ClientEvents.cs'
[WezboxPipeBridge]::Run('$quotedEndpoint', 'pty-test.sock', 80, 'Test')
"@)
    [IO.File]::WriteAllText($driver, @'
import os, pty, sys, time
shell, child, ready, done = sys.argv[1:5]
pid, fd = pty.fork()
if pid == 0:
    os.execv(shell, [shell, '-NoLogo', '-NoProfile', '-NonInteractive', '-File', child])
def drain():
    try:
        while True:
            import select
            if not select.select([fd], [], [], 0.2)[0]: return
            if not os.read(fd, 65536): return
    except OSError: return
deadline = time.time() + 60
while not os.path.exists(ready) and time.time() < deadline: drain()
os.write(fd, b'{"status":"CONNECTING"}\r{"request":1,"restart":false}\r')
deadline = time.time() + 60
while not os.path.exists(done) and time.time() < deadline: drain()
os.kill(pid, 9)
os.waitpid(pid, 0)
'@)
    $events = [WezboxClientEvents]::new($endpoint, 75, $false)
    $info = [Diagnostics.ProcessStartInfo]::new($python.Source)
    $info.UseShellExecute = $false
    foreach ($argument in @('-I', $driver, (Get-Process -Id $PID).Path, $child, $ready, $done)) { $info.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($info)
    $hello = $null
    $request = $null
    $deadline = [DateTime]::UtcNow.AddSeconds(60)
    while (-not $request -and [DateTime]::UtcNow -lt $deadline -and -not $process.HasExited) {
        $next = $events.TakeRequest()
        if (-not $next) { Start-Sleep -Milliseconds 100; continue }
        if ($next.Hello) {
            $hello = $next
            $next.Complete('{"request":0,"ok":true}')
            [IO.File]::WriteAllText($ready, '')
            continue
        }
        $request = $next
        $request.Complete('{"request":1,"ok":true,"restarted":false}')
    }
    Assert ($null -ne $hello) 'The PTY bridge says hello to the supervisor'
    Assert ($null -ne $request) 'A CR-terminated request typed into the bridge PTY reaches the supervisor'
    Assert ($request.Id -eq 1 -and -not $request.restart) 'The supervisor receives the typed request intact'
} finally {
    [IO.File]::WriteAllText($done, '')
    if ($process) {
        if (-not $process.WaitForExit(10000)) { $process.Kill($true) }
        $process.Dispose()
    }
    if ($events) { $events.Dispose() }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "PASS: $script:checks bridge framing checks"
