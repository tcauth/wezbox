[CmdletBinding()]
param(
    [string]$SourceRoot = (Split-Path $PSScriptRoot -Parent),
    [string]$Scratch
)

# Standalone, local-only tests. Every process, pipe and scratch directory belongs
# to this invocation; no installed runtime, GUI session or network is used.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$SourceRoot = [IO.Path]::GetFullPath($SourceRoot)
if (-not $Scratch) { $Scratch = if ($IsMacOS) { '/tmp' } else { [IO.Path]::GetTempPath() } }
$testRoot = Join-Path ([IO.Path]::GetFullPath($Scratch)) ('wcl-' + [guid]::NewGuid().ToString('N'))
if ($IsMacOS) {
    [IO.Directory]::CreateDirectory($testRoot,
        [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute) | Out-Null
} else { $null = New-Item -ItemType Directory -Path $testRoot }
$shell = [Environment]::ProcessPath
$script:checks = 0
$script:children = [Collections.Generic.List[object]]::new()
$script:events = [Collections.Generic.List[object]]::new()
$privateFields = [Reflection.BindingFlags]'Instance,NonPublic'

function Assert {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:checks++
}
function Assert-Throws {
    param([scriptblock]$Action, [string]$Message)
    $threw = $false
    try { & $Action | Out-Null } catch { $threw = $true }
    Assert $threw $Message
}
function Wait-Until {
    param([scriptblock]$Condition, [string]$Message, [int]$Milliseconds = 7000)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        if (& $Condition) { return }
        Start-Sleep -Milliseconds 10
    } while ($clock.ElapsedMilliseconds -lt $Milliseconds)
    throw "Timed out: $Message"
}
function Start-OwnedTestChild {
    param([string]$Script, [string[]]$Arguments = @())
    $info = [Diagnostics.ProcessStartInfo]::new($shell)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.WorkingDirectory = $testRoot
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($argument in (@('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $Script) + $Arguments)) {
        $info.ArgumentList.Add($argument)
    }
    $child = [Diagnostics.Process]::Start($info)
    # Retain this exact handle and identity for bounded, task-owned cleanup.
    $null = $child.SafeHandle
    $entry = [pscustomobject]@{
        Process = $child; Id = $child.Id; Started = $child.StartTime.ToUniversalTime().Ticks
        Executable = $shell
        Output = $child.StandardOutput.ReadToEndAsync(); Error = $child.StandardError.ReadToEndAsync()
    }
    $script:children.Add($entry)
    Wait-Until {
        $child.Refresh()
        $module = $child.MainModule
        $null -ne $module -and $module.FileName -eq $shell
    } 'owned child executable verification'
    return $entry
}
function Get-ChildResult {
    param($Child, [int]$Milliseconds = 7000)
    Assert ($Child.Process.WaitForExit($Milliseconds)) "Owned child $($Child.Id) exits within $Milliseconds ms"
    return [pscustomobject]@{
        ExitCode = $Child.Process.ExitCode
        Output = $Child.Output.GetAwaiter().GetResult()
        Error = $Child.Error.GetAwaiter().GetResult()
    }
}
function New-TestOwner {
    $marker = Join-Path $testRoot ([guid]::NewGuid().ToString('N') + '.ready')
    $owner = Start-OwnedTestChild $ownerScript @($marker)
    Wait-Until { Test-Path -LiteralPath $marker } 'owner startup'
    Assert (-not $owner.Process.HasExited) 'Isolated owner is alive before bridge startup'
    return $owner
}
function New-TestServer {
    $endpoint = if ($IsMacOS) { Join-Path $testRoot ('p-' + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
        else { 'wezbox-client-lifecycle-' + [guid]::NewGuid().ToString('N') }
    $server = [WezboxClientEvents]::new($endpoint)
    $script:events.Add($server)
    return $server
}
function Start-TestBridge {
    param($Owner, [string]$PipeName, [long]$Started = $Owner.Started, [int]$OwnerPid = $Owner.Id, [switch]$DefaultName)
    return Start-OwnedTestChild $bridgeScript @(
        $SourceRoot, $PipeName, [string]$OwnerPid, [string]$Started, [string][bool]$DefaultName
    )
}
function Get-TestRequest {
    param($Server, $Bridge)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        $request = $Server.TakeRequest()
        if ($null -ne $request) { return $request }
        if ($Bridge.Process.HasExited) {
            $result = Get-ChildResult $Bridge
            throw "Bridge exited before request: $($result.ExitCode) $($result.Error)"
        }
        Start-Sleep -Milliseconds 10
    } while ($clock.ElapsedMilliseconds -lt 10000)
    throw 'Test bridge did not queue its request within ten seconds.'
}
function Complete-TestHello {
    param($Server, $Bridge)
    $hello = Get-TestRequest $Server $Bridge
    Assert ($hello.Hello -and $hello.Id -eq 0 -and $hello.ClientPid -eq $Bridge.Id -and
        $hello.Started -eq $Bridge.Started -and $hello.Socket -ceq 'isolated-test.sock') 'Owned bridge preserves the existing hello IPC identity'
    Assert ($Server.BindBridge($hello)) 'Validated local bridge hello binds notification identity'
    $hello.Complete('{"request":0,"ok":true}')
}
function Stop-TestOwner {
    param($Owner)
    $Owner.Process.StandardInput.Close()
    $result = Get-ChildResult $Owner
    Assert ($result.ExitCode -eq 0) "Isolated owner exits normally: $($result.Error)"
}
function Get-StatusField {
    param($Status, [string]$Name)
    return $Status.GetType().GetField($Name, $privateFields).GetValue($Status)
}

try {
    if (-not ('WezboxClientEvents' -as [type])) { Add-Type -Path (Join-Path $SourceRoot 'lib/ClientEvents.cs') }
    $ownerScript = Join-Path $testRoot 'owner.ps1'
    [IO.File]::WriteAllText($ownerScript, @'
param([string]$Marker)
$ErrorActionPreference = 'Stop'
[IO.File]::WriteAllText($Marker, 'ready')
$null = [Console]::ReadLine()
'@)
    $bridgeScript = Join-Path $testRoot 'bridge.ps1'
    [IO.File]::WriteAllText($bridgeScript, @'
param([string]$Root, [string]$Pipe, [int]$OwnerPid, [long]$Started, [string]$DefaultName)
$ErrorActionPreference = 'Stop'
Add-Type -Path (Join-Path $Root 'lib/ClientEvents.cs')
if ($DefaultName -eq 'True') {
    [WezboxPipeBridge]::RunOwned($Pipe, 'isolated-test.sock', 80, $OwnerPid, $Started)
} else {
    [WezboxPipeBridge]::RunOwned($Pipe, 'isolated-test.sock', 80, $OwnerPid, $Started, 'Test')
}
'@)

    # Pure layout/state normalization: preserve the installed banner text, ASCII
    # sanitization, final-column reservation, and bounded two-row presentation.
    foreach ($state in @('WAITING', 'CONNECTING', 'RETRYING', 'READY', 'OFFLINE')) {
        $frame = [WezboxConnectionStatus]::GetFrame('Test', (' ' + $state.ToLowerInvariant() + ' '), 120, 40)
        Assert ($frame.Count -eq 2) "$state frame uses only two rows"
        Assert ($frame[0] -ceq "[$state] WezBox - Test") "$state keeps exact banner formatting and normalizes case/whitespace"
        Assert ($frame[1].Length -gt 0) "$state has a bounded status hint"
    }
    $displaced = [WezboxConnectionStatus]::GetFrame('Test', ' displaced ', 120, 2)
    Assert ($displaced[0] -ceq 'Disconnected because another client signed in.') 'DISPLACED normalizes and shows the exact disconnection reason'
    Assert ($displaced[1] -ceq 'Ctrl+Shift+R: reconnect (confirmation required).') 'DISPLACED advertises only explicit confirmed recovery'
    $ordinaryRequest = [WezboxPipeRequest]::Parse('{"request":1}')
    Assert (-not $ordinaryRequest.Takeover) 'Local takeover defaults false for ordinary GUI recovery'
    Assert ([WezboxPipeRequest]::Parse('{"request":1,"takeover":true}').Takeover) 'Local pipe schema preserves explicit takeover true'
    Assert-Throws { [WezboxPipeRequest]::Parse('{"request":1,"takeover":"true"}') } 'Local takeover rejects non-boolean values'
    $ready = [WezboxConnectionStatus]::GetFrame('Test', 'READY', 120, 2)
    Assert ($ready[1] -ceq 'Connected. Use the remote terminal pane.') 'READY keeps its installed hint'
    $retry = [WezboxConnectionStatus]::GetFrame('Test', 'RETRYING', 120, 2)
    Assert ($retry[1] -ceq 'Connection interrupted. Retrying automatically...') 'RETRYING keeps its installed hint'
    foreach ($dimensions in @(@(0, 3), @(1, 3), @(80, 0), @(80, -1))) {
        Assert ([WezboxConnectionStatus]::GetFrame('Test', 'READY', $dimensions[0], $dimensions[1]).Count -eq 0) 'Unusable viewport has no writable frame'
    }
    foreach ($columns in @(2, 3, 4, 5, 10, 80, 241, 1000)) {
        $frame = [WezboxConnectionStatus]::GetFrame((('x' * 300) + "`e`r`n"), 'READY', $columns, 100)
        Assert ($frame.Count -eq 2) 'Even a very tall viewport has only two status rows'
        foreach ($line in $frame) {
            Assert ($line.Length -le [Math]::Min($columns - 1, 240)) 'Frame reserves the last column and caps text width'
            Assert ($line -cnotmatch '[^\x20-\x7e]') 'Frame contains no control, scrolling, or non-ASCII characters'
        }
    }
    $single = [WezboxConnectionStatus]::GetFrame('Test', 'READY', 80, 1)
    Assert ($single.Count -eq 1) 'One-row viewport has only the heading'
    $sanitized = [WezboxConnectionStatus]::GetFrame("A`e`n$([char]0x4e00)", 'READY', 80, 2)
    Assert ($sanitized[0] -ceq '[READY] WezBox - A???') 'Name sanitization replaces escape, newline and Unicode characters'
    foreach ($name in @('', '   ', $null)) {
        $frame = [WezboxConnectionStatus]::GetFrame($name, 'WAITING', 80, 2)
        Assert ($frame[0] -ceq '[WAITING] WezBox - connection') 'Empty names keep the safe fallback'
    }
    foreach ($state in @('', 'invalid', "READY`e", $null)) {
        Assert-Throws { [WezboxConnectionStatus]::GetFrame('Test', $state, 80, 2) } 'Unknown display state is rejected'
    }

    # Drive the actual private renderer without opening or borrowing a console.
    # Output is captured, and only the constructor's console detection is bypassed.
    if (-not ('WezboxStatusTestDriver' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Threading;
using System.Threading.Tasks;
public static class WezboxStatusTestDriver
{
    public static object Create(Type type)
    {
        object status = RuntimeHelpers.GetUninitializedObject(type);
        BindingFlags flags = BindingFlags.Instance | BindingFlags.NonPublic;
        Action<string, object> set = (name, value) => type.GetField(name, flags).SetValue(status, value);
        set("gate", new object());
        set("name", "Test");
        set("state", "WAITING");
        set("interactive", true);
        // Begin clean to exercise the indefinite idle wait without requiring a
        // console viewport in headless CI. Refresh then drives the real render.
        set("renderRequested", 0L);
        MethodInfo loop = type.GetMethod("RenderLoop", flags);
        var thread = new Thread(() => loop.Invoke(status, null));
        thread.IsBackground = true;
        set("renderer", thread);
        return status;
    }
    public static void Start(object status)
    {
        var field = status.GetType().GetField("renderer", BindingFlags.Instance | BindingFlags.NonPublic);
        ((Thread)field.GetValue(status)).Start();
    }
    public static void RefreshBurst(object status)
    {
        MethodInfo refresh = status.GetType().GetMethod("Refresh");
        Parallel.For(0, 100, i => refresh.Invoke(status, null));
    }
}
'@
    }
    $savedOutput = [Console]::Out
    $captured = [IO.StringWriter]::new()
    $status = $null
    try {
        [Console]::SetOut([IO.TextWriter]::Synchronized($captured))
        $status = [WezboxStatusTestDriver]::Create([WezboxConnectionStatus])
        $thread = Get-StatusField $status 'renderer'
        [WezboxStatusTestDriver]::Start($status)
        Wait-Until { ($thread.ThreadState -band [Threading.ThreadState]::WaitSleepJoin) -ne 0 } 'indefinite renderer wait'
        Assert ($thread.IsAlive -and (Get-StatusField $status 'renderCompleted') -eq 0) 'Idle renderer waits without querying the headless console'
        $status.Dispose()
        Assert (-not $thread.IsAlive) 'Dispose wakes and joins the indefinitely waiting renderer'
        $status = [WezboxStatusTestDriver]::Create([WezboxConnectionStatus])
        $thread = Get-StatusField $status 'renderer'
        $status.Set(' waiting ')
        Assert ((Get-StatusField $status 'renderRequested') -eq 0) 'Same normalized state does not request redundant output'
        $status.Refresh()
        Assert ((Get-StatusField $status 'renderRequested') -eq 1) 'Same-state refresh creates an outstanding render request'
        Assert ((Get-StatusField $status 'state') -ceq 'WAITING') 'Resize refresh does not change connection state'
        $status.Set('ready')
        Assert ((Get-StatusField $status 'renderRequested') -eq 2) 'State changes create a render request'
        [WezboxStatusTestDriver]::RefreshBurst($status)
        Assert ((Get-StatusField $status 'renderRequested') -eq 102) 'Concurrent same-state refresh requests are not lost'
        Assert-Throws { $status.Set('not-a-state') } 'Set rejects invalid connection states'
        Assert ((Get-StatusField $status 'state') -ceq 'READY') 'Rejected display state does not mutate the last valid state'
        [WezboxStatusTestDriver]::Start($status)
        Wait-Until { -not $thread.IsAlive -or (Get-StatusField $status 'renderCompleted') -eq 102 } 'render or failure-safe viewport handling'
        # A banner failure must not silence OSC/IPC capability controls. In this
        # headless host querying WindowWidth itself fails; interactive hosts may
        # render successfully, so explicitly exercise the failed-banner path too.
        [WezboxConnectionStatus].GetField('outputFailed', $privateFields).SetValue($status, $true)
        $control = "`e]1337;SetUserVar=test=b2s=`a"
        $status.WriteControl($control)
        Assert ($captured.ToString().Contains($control)) 'WriteControl still writes intact controls after a banner failure'
        $emit = [WezboxPipeBridge].GetMethod('Emit', [Reflection.BindingFlags]'Static,NonPublic')
        $null = $emit.Invoke($null, @('{"request":7,"ok":true}', $status))
        $controls = $captured.ToString()
        Assert ($controls.Contains("`e]1337;SetUserVar=wezbox_banner=MQ==`a")) 'Existing banner capability advertisement remains compatible'
        Assert ($controls.Contains("`e]1337;SetUserVar=wezbox_refresh=MQ==`a")) 'Refresh has its own capability for banner-only bridge compatibility'
        $encodedResult = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{"request":7,"ok":true}'))
        Assert ($controls.Contains("`e]1337;SetUserVar=wezbox_result=$encodedResult`a")) 'OSC IPC results retain exact base64 framing'
        $transportType = [WezboxPipeBridge].GetNestedType('BridgeTransport', [Reflection.BindingFlags]'NonPublic')
        $transport = [Activator]::CreateInstance($transportType, @($status))
        $null = $transportType.GetMethod('Displaced').Invoke($transport, @($true, 3L))
        $null = $transportType.GetMethod('Set').Invoke($transport, @('READY'))
        Assert ((Get-StatusField $status 'state') -ceq 'DISPLACED') 'Healthy local display frames cannot overwrite a displaced transport banner'
        Assert ($captured.ToString().Contains("`e]1337;SetUserVar=wezbox_displaced=Mw==`a")) 'Distinct displacement OSC carries the ordered local notification token'
        $null = $transportType.GetMethod('Displaced').Invoke($transport, @($false, 4L))
        $null = $transportType.GetMethod('Displaced').Invoke($transport, @($true, 3L))
        $null = $transportType.GetMethod('Set').Invoke($transport, @('READY'))
        Assert ((Get-StatusField $status 'state') -ceq 'READY') 'Delayed older pushed displacement cannot overwrite confirmed newer clear'
        $failedOutput = [IO.StringWriter]::new()
        $failedOutput.Dispose()
        try {
            [Console]::SetOut($failedOutput)
            $status.WriteControl($control)
            Assert ((Get-StatusField $status 'outputFailed') -eq $true) 'Unwritable control output is handled without throwing'
        }
        finally { [Console]::SetOut([IO.TextWriter]::Synchronized($captured)) }
        $status.Dispose()
        Assert (-not $thread.IsAlive) 'Dispose wakes and joins the indefinitely waiting renderer'
        $requested = Get-StatusField $status 'renderRequested'
        $status.Refresh()
        Assert ((Get-StatusField $status 'renderRequested') -eq $requested) 'Refresh after Dispose is harmless'
        $text = $captured.ToString()
        Assert ($text -notmatch '[\r\n]') 'Captured renderer/control output contains no scrolling newlines'
        Assert ($text -notmatch '\x1b\[[0-9]*[ABST]') 'Renderer uses no relative movement or scroll ANSI commands'
    }
    finally {
        if ($null -ne $status) { $status.Dispose() }
        [Console]::SetOut($savedOutput)
        $captured.Dispose()
    }

    # Event-driven notification endpoint: bind the current real local process,
    # latch before subscribing, authenticate PID/start/socket, and order clears.
    $server = New-TestServer
    $self = [Diagnostics.Process]::GetCurrentProcess()
    $helloJson = @{ request = 0; hello = $true; pid = $PID; started = $self.StartTime.ToUniversalTime().Ticks; socket = 'isolated-test.sock' } | ConvertTo-Json -Compress
    $requestPipe = [IO.Pipes.NamedPipeClientStream]::new('.', $server.PipeName, [IO.Pipes.PipeDirection]::InOut, [IO.Pipes.PipeOptions]::Asynchronous)
    $notifyPipe = $null
    $badNotify = $null
    try {
        $requestPipe.Connect(3000)
        $bytes = [Text.Encoding]::UTF8.GetBytes($helloJson + "`n")
        $requestPipe.Write($bytes)
        $hello = Get-TestRequest $server ([pscustomobject]@{ Process = $self })
        Assert ($server.BindBridge($hello)) 'Notification server binds observed peer PID plus creation time and socket'
        $hello.Complete('{"request":0,"ok":true}')
        $reader = [IO.StreamReader]::new($requestPipe)
        Assert ($reader.ReadLine() -ceq '{"request":0,"ok":true}') 'Ownership-unmodified hello remains byte compatible'
        $requestPipe.Dispose()
        $server.NotifyDisplaced()
        $server.NotifyDisplaced()
        $badNotify = [IO.Pipes.NamedPipeClientStream]::new('.', $server.NotificationPipeName, [IO.Pipes.PipeDirection]::InOut, [IO.Pipes.PipeOptions]::Asynchronous)
        $badNotify.Connect(3000)
        $bytes = [Text.Encoding]::UTF8.GetBytes($helloJson.Replace('isolated-test.sock', 'spoofed.sock') + "`n")
        $badNotify.Write($bytes)
        $badRead = $badNotify.ReadAsync([byte[]]::new(1), 0, 1)
        Assert ($badRead.Wait(3000) -and $badRead.Result -eq 0) 'Wrong socket notification peer receives no events'
        $badNotify.Dispose()
        $notifyPipe = [IO.Pipes.NamedPipeClientStream]::new('.', $server.NotificationPipeName, [IO.Pipes.PipeDirection]::InOut, [IO.Pipes.PipeOptions]::Asynchronous)
        $notifyPipe.Connect(3000)
        $bytes = [Text.Encoding]::UTF8.GetBytes($helloJson + "`n")
        $notifyPipe.Write($bytes)
        $notifyReader = [IO.StreamReader]::new($notifyPipe)
        $pushed = $notifyReader.ReadLineAsync()
        Assert ($pushed.Wait(3000)) 'Previously latched displacement arrives immediately after subscription without polling'
        $event = $pushed.Result | ConvertFrom-Json
        Assert ($event.displaced -and $event.revision -eq 1) 'Duplicate displaced signals are idempotent and preserve revision'
        $nextPush = $notifyReader.ReadLineAsync()
        Assert (-not $nextPush.Wait(100)) 'Idle notification connection emits no heartbeat traffic'
        $server.ClearDisplaced()
        Assert ($nextPush.Wait(3000)) 'Confirmed clear wakes the held notification connection'
        $event = $nextPush.Result | ConvertFrom-Json
        Assert (-not $event.displaced -and $event.revision -eq 2) 'Clear advances the ordered transport revision'
        $requestPipe = [IO.Pipes.NamedPipeClientStream]::new('.', $server.PipeName, [IO.Pipes.PipeDirection]::InOut, [IO.Pipes.PipeOptions]::Asynchronous)
        $requestPipe.Connect(3000)
        $requestPipe.Write([Text.Encoding]::UTF8.GetBytes("{`"request`":9,`"takeover`":true}`n"))
        $claim = Get-TestRequest $server ([pscustomobject]@{ Process = $self })
        $claim.Complete('{"request":9,"ok":true}')
        $reply = ([IO.StreamReader]::new($requestPipe)).ReadLine() | ConvertFrom-Json
        Assert ($reply.ok -and -not $reply.displaced -and $reply.ownershipRevision -eq 2) 'Confirmed reply carries clear revision so delayed older pushes cannot win'
        $requestPipe.Dispose()
        Assert ($null -eq $server.TakeRequest()) 'Notification subscription never enqueues ownership claims'
        $wait = [Threading.Tasks.Task]::Run([Action]$server.Wait)
        $server.OwnershipChangedCallback.Invoke()
        Assert ($wait.Wait(3000)) 'C# ownership changed callback wakes supervisor wait without PowerShell background callback'
    }
    finally {
        if ($notifyPipe) { $notifyPipe.Dispose() }
        if ($badNotify) { $badNotify.Dispose() }
        $requestPipe.Dispose()
        $self.Dispose()
        $server.Dispose()
    }

    # Both compatible RunOwned overloads must watch owner exit independently of
    # blocked pipe replies and blocked pane stdin (all real child processes).
    foreach ($stage in @('pipe', 'stdin')) {
        $owner = New-TestOwner
        $server = New-TestServer
        $bridge = Start-TestBridge $owner $server.PipeName -DefaultName:($stage -eq 'pipe')
        if ($stage -eq 'pipe') {
            $hello = Get-TestRequest $server $bridge
            Assert ($hello.Hello) 'Owned bridge reaches a blocked pipe response'
        } else {
            Complete-TestHello $server $bridge
            $bridge.Process.StandardInput.WriteLine('{"request":41}')
            $request = Get-TestRequest $server $bridge
            Assert ($request.Id -eq 41) 'Owned bridge consumes stdin after the initial hello'
            $request.Complete('{"request":41,"ok":true}')
            Start-Sleep -Milliseconds 150
            Assert (-not $bridge.Process.HasExited) 'Bridge remains alive with an open, idle stdin'
        }
        Stop-TestOwner $owner
        $result = Get-ChildResult $bridge 5000
        Assert ($result.ExitCode -eq 1) "Owner exit terminates the bridge while blocked on $stage"
        Assert ([string]::IsNullOrEmpty($result.Error)) "Owner-exit cleanup has no unhandled error during $stage"
        $server.Dispose()
    }

    # Presentation frames are consumed locally, including malformed refresh values
    # and frames containing both a presentation key and a normal request key.
    $owner = New-TestOwner
    $server = New-TestServer
    $bridge = Start-TestBridge $owner $server.PipeName
    Complete-TestHello $server $bridge
    foreach ($frame in @(
        '{"status":"READY"}', '{"status":"unknown"}', '{"status":false}',
        '{"refresh":true}', '{"refresh":false}', '{"refresh":"true"}', '{"refresh":{}}',
        '{"status":"OFFLINE","refresh":true}', '{"request":123,"refresh":true}',
        '{"request":124,"status":"READY"}', '{"request":125,"status":"DISPLACED","takeover":true}',
        '{"request":126,"refresh":true,"takeover":true}'
    )) { $bridge.Process.StandardInput.WriteLine($frame) }
    $bridge.Process.StandardInput.WriteLine('{"request":42,"restart":true}')
    $request = Get-TestRequest $server $bridge
    Assert ($request.Id -eq 42 -and $request.Restart -and -not $request.Takeover) 'Presentation-only status/resize frames never reach the IPC server'
    $request.Complete('{"request":42,"ok":true}')
    $bridge.Process.StandardInput.WriteLine('{"request":43,"takeover":true,"untrusted":"ignored"}')
    $request = Get-TestRequest $server $bridge
    Assert ($request.Id -eq 43 -and $request.Takeover -and -not $request.Restart) 'Bridge forwards explicit takeover only through parsed local request schema'
    $request.Complete('{"request":43,"ok":true}')
    $bridge.Process.StandardInput.Close()
    $result = Get-ChildResult $bridge
    Assert ($result.ExitCode -eq 0) "Normal stdin EOF cancels the owner watcher cleanly: $($result.Error)"
    Assert (-not $owner.Process.HasExited) 'Normal bridge exit never terminates its live owner'
    Assert ([string]::IsNullOrEmpty($result.Output)) 'Redirected bridge produces no scrolling JSON or banner output'
    Assert ($null -eq $server.TakeRequest()) 'No presentation frame leaves a delayed server request'
    $server.Dispose()
    Stop-TestOwner $owner

    # Fail closed before the first hello for unverifiable identity, mismatched
    # creation time, invalid PID/ticks, or a process that has already exited.
    $owner = New-TestOwner
    foreach ($identity in @(
        @{ Pid = 0; Started = $owner.Started },
        @{ Pid = $owner.Id; Started = 0L },
        @{ Pid = $owner.Id; Started = ($owner.Started + 1) }
    )) {
        $server = New-TestServer
        $bridge = Start-TestBridge $owner $server.PipeName -OwnerPid $identity.Pid -Started $identity.Started
        $result = Get-ChildResult $bridge
        Assert ($result.ExitCode -eq 1) 'Unverifiable/mismatched owner never allows an unowned run'
        Assert ($null -eq $server.TakeRequest()) 'Invalid owner produces no hello or pipe request'
        $server.Dispose()
    }
    Assert (-not $owner.Process.HasExited) 'Rejected owner identities do not affect the real owner'
    Stop-TestOwner $owner
    $server = New-TestServer
    $bridge = Start-TestBridge $owner $server.PipeName
    $result = Get-ChildResult $bridge
    Assert ($result.ExitCode -eq 1 -and $null -eq $server.TakeRequest()) 'Already-exited owner is rejected before connecting'
    $server.Dispose()

    Write-Host "PASS: $script:checks client lifecycle/status checks; real owned children; PowerShell $($PSVersionTable.PSVersion) / .NET $([Environment]::Version)"
}
finally {
    foreach ($entry in $script:children) {
        $child = $entry.Process
        try {
            if (-not $child.HasExited) {
                if ($child.Id -ne $entry.Id -or $child.StartTime.ToUniversalTime().Ticks -ne $entry.Started -or
                    $child.MainModule.FileName -ne $entry.Executable -or $entry.Executable -ne $shell) {
                    throw 'Refusing cleanup of a child whose executable or creation identity changed.'
                }
                $child.Kill()
                $null = $child.WaitForExit(5000)
            }
        }
        finally { $child.Dispose() }
    }
    foreach ($server in $script:events) { $server.Dispose() }
    # Only the GUID child created above is removed; a caller-supplied Scratch is
    # a parent directory and is never deleted or otherwise changed.
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
