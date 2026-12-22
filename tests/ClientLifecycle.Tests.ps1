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
if (-not $Scratch) { $Scratch = [IO.Path]::GetTempPath() }
$testRoot = Join-Path ([IO.Path]::GetFullPath($Scratch)) ('wezbox-client-lifecycle-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $testRoot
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
    $server = [WezboxClientEvents]::new('wezbox-client-lifecycle-' + [guid]::NewGuid().ToString('N'))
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
        '{"request":124,"status":"READY"}'
    )) { $bridge.Process.StandardInput.WriteLine($frame) }
    $bridge.Process.StandardInput.WriteLine('{"request":42,"restart":true}')
    $request = Get-TestRequest $server $bridge
    Assert ($request.Id -eq 42 -and $request.Restart) 'Presentation-only status/resize frames never reach the IPC server'
    $request.Complete('{"request":42,"ok":true}')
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
