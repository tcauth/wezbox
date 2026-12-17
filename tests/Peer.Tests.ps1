# Native peer authentication and independent helper-lifetime tests. No GUI,
# broker, service, network, or injected native identities are used.
[CmdletBinding()]
param([string]$RuntimeRoot)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not ($IsWindows -or $IsMacOS)) { throw 'Native peer tests require Windows or macOS.' }
$source = Split-Path $PSScriptRoot -Parent
$script:checks = 0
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

$ownsRuntimeRoot = -not $RuntimeRoot
if (-not $RuntimeRoot) {
    if ($IsMacOS) { $RuntimeRoot = '/tmp/wezbox-' + [guid]::NewGuid().ToString('N') }
    else { $RuntimeRoot = Join-Path ([IO.Path]::GetTempPath()) ('wezbox-peer-' + [guid]::NewGuid().ToString('N')) }
}
if ($ownsRuntimeRoot) {
    if ($IsMacOS) {
        [IO.Directory]::CreateDirectory($RuntimeRoot,
            [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute) | Out-Null
    }
    else { [IO.Directory]::CreateDirectory($RuntimeRoot) | Out-Null }
}
if (-not [IO.Directory]::Exists($RuntimeRoot)) { throw 'RuntimeRoot must be an existing private directory.' }
$scratch = $RuntimeRoot
$pipeRuntimeRoot = if ($IsMacOS) { $RuntimeRoot } else { $null }
$peerShell = (Get-Process -Id $PID).Path
$peerChildren = [Collections.Generic.List[Diagnostics.Process]]::new()
$peerEncoding = [Text.UTF8Encoding]::new($false, $true)
$peerEvents = $null

function Start-PeerTestProcess {
    param([string]$Code)
    $info = [Diagnostics.ProcessStartInfo]::new($peerShell)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand',
        [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes("`$ErrorActionPreference = 'Stop'; " + $Code)))) {
        $info.ArgumentList.Add($arg)
    }
    $child = [Diagnostics.Process]::Start($info)
    $peerChildren.Add($child)
    return $child
}
function Wait-PeerTestReady {
    param([Diagnostics.Process]$Child)
    $ready = $Child.StandardOutput.ReadLineAsync()
    Assert ($ready.Wait(12000)) 'Owned subprocess reaches its ready marker within twelve seconds'
    Assert ($ready.GetAwaiter().GetResult() -ceq 'READY') 'Owned subprocess completed setup before the test proceeds'
}
function Start-PeerTestOwner {
    $owner = Start-PeerTestProcess '[Console]::WriteLine("READY"); [Console]::Out.Flush(); [Console]::ReadLine() | Out-Null'
    Wait-PeerTestReady $owner
    return $owner
}
function Stop-PeerTestOwner {
    param([Diagnostics.Process]$Owner)
    $Owner.StandardInput.Close()
    Assert ($Owner.WaitForExit(5000)) 'Task-owned owner exits after its private stdin closes'
}
function Start-PeerTestBridge {
    param([string]$Endpoint, [int]$OwnerId, [long]$OwnerTicks)
    $quotedSource = (Join-Path $source 'lib/ClientEvents.cs').Replace("'", "''")
    $quotedEndpoint = $Endpoint.Replace("'", "''")
    $child = Start-PeerTestProcess @"
Add-Type -Path '$quotedSource'
[Console]::WriteLine('READY'); [Console]::Out.Flush()
[WezboxPipeBridge]::RunOwned('$quotedEndpoint', 'test-bridge.sock', 80, $OwnerId, ${OwnerTicks}L)
"@
    Wait-PeerTestReady $child
    return $child
}
function New-PeerTestHello {
    param([int]$ClaimedPid = $PID, [long]$ClaimedStarted = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks,
        [string]$Socket = 'test-bridge.sock')
    return @{ request = 0; hello = $true; pid = $ClaimedPid; started = $ClaimedStarted; socket = $Socket } | ConvertTo-Json -Compress
}
function Start-PeerTestExchange {
    param([string]$Endpoint, [string]$Frame)
    return [WezboxPipeTestClient]::Exchange($Endpoint, $peerEncoding.GetBytes($Frame + "`n"), 'native peer identity')
}
function Assert-PeerTestRejected {
    param([WezboxClientEvents]$Events, [string]$Endpoint, [string]$Frame, [string]$Message)
    $exchange = Start-PeerTestExchange $Endpoint $Frame
    Assert ($exchange.Wait(5000)) "$Message closes promptly"
    Assert ([string]::IsNullOrEmpty($exchange.GetAwaiter().GetResult())) "$Message receives no response"
    Assert ($null -eq $Events.TakeRequest()) "$Message never enters the supervisor queue"
}
function Complete-PeerTestRequest {
    param($Request, $Exchange)
    $reply = '{"request":' + $Request.Id + ',"ok":true}'
    $Request.Complete($reply)
    Assert ($Exchange.Wait(5000)) 'Authenticated request receives its response promptly'
    Assert ($Exchange.GetAwaiter().GetResult() -ceq ($reply + "`n")) 'Authenticated response preserves LF framing'
}
function Start-PeerTestForeignClient {
    param([string]$Endpoint, [switch]$Hello)
    $quotedEndpoint = $Endpoint.Replace("'", "''")
    $frameCode = if ($Hello) {
        '@{ request=0; hello=$true; pid=$PID; started=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks; socket="test-bridge.sock" } | ConvertTo-Json -Compress'
    } else { "'{`"request`":8,`"restart`":true}'" }
    return Start-PeerTestProcess @"
`$frame = $frameCode
`$pipe = [IO.Pipes.NamedPipeClientStream]::new('.', '$quotedEndpoint', [IO.Pipes.PipeDirection]::InOut,
    [IO.Pipes.PipeOptions]::Asynchronous -bor [IO.Pipes.PipeOptions]::CurrentUserOnly)
try {
    `$pipe.Connect(3000)
    `$bytes = [Text.Encoding]::UTF8.GetBytes(`$frame + [char]10)
    `$pipe.Write(`$bytes, 0, `$bytes.Length); `$pipe.Flush()
    try { `$result = `$pipe.ReadByte() } catch [IO.IOException] { `$result = -1 }
    if (`$result -ne -1) { throw 'Foreign identity received response data.' }
} finally { `$pipe.Dispose() }
"@
}

try {
    # Run every original framing/cancellation/early-EOF fixture in isolation too.
    . (Join-Path $PSScriptRoot 'Pipe.Tests.ps1')
    $legacyChecks = $script:checks
    $endpoint = if ($IsMacOS) { Join-Path $RuntimeRoot 'bridge' } else { New-PipeTestName }
    $peerEvents = [WezboxClientEvents]::new($endpoint, 75, $true)
    $selfStarted = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
    Assert-PeerTestRejected $peerEvents $endpoint '{"request":1,"restart":true}' 'Recovery before a hello'
    Assert-PeerTestRejected $peerEvents $endpoint (New-PeerTestHello -ClaimedPid ([int]::MaxValue)) 'Hello with false claimed PID'
    Assert-PeerTestRejected $peerEvents $endpoint (New-PeerTestHello -ClaimedStarted ($selfStarted + 1)) 'Hello with false creation ticks'

    $exchange = Start-PeerTestExchange $endpoint (New-PeerTestHello)
    $request = Get-PipeTestRequest $peerEvents
    Assert ($request.PeerPid -eq $PID -and $request.ClientPid -eq $PID) 'Hello reports the actual OS-derived socket peer PID'
    Assert ($request.Started -eq $selfStarted) 'Hello has freshly verified process creation ticks'
    Assert (-not $peerEvents.BindBridge([WezboxPipeRequest]::Parse((New-PeerTestHello)))) 'A parsed copy cannot authenticate as the accepted hello'
    Complete-PeerTestRequest $request $exchange
    Assert (-not $peerEvents.BindBridge($request)) 'A completed hello cannot establish a late binding'
    Assert-PeerTestRejected $peerEvents $endpoint '{"request":2}' 'Recovery after an unbound hello'

    $exchange = Start-PeerTestExchange $endpoint (New-PeerTestHello)
    $request = Get-PipeTestRequest $peerEvents
    Assert ($peerEvents.BindBridge($request)) 'Main can bind the exact live authenticated hello'
    Assert ($peerEvents.BindBridge($request)) 'Binding the same current identity is idempotent'
    Complete-PeerTestRequest $request $exchange
    $exchange = Start-PeerTestExchange $endpoint '{"request":3,"restart":true}'
    $request = Get-PipeTestRequest $peerEvents
    Assert ($request.PeerPid -eq $PID -and $request.Restart) 'Subsequent recovery preserves the actual native peer identity'
    Assert (-not $peerEvents.BindBridge($request)) 'A recovery request cannot replace the bound bridge'
    Complete-PeerTestRequest $request $exchange

    foreach ($hello in @($false, $true)) {
        $foreign = Start-PeerTestForeignClient $endpoint -Hello:$hello
        Assert ($foreign.WaitForExit(12000)) 'Foreign real-process client is promptly rejected'
        Assert ($foreign.ExitCode -eq 0) "Foreign client receives EOF instead of response data: $($foreign.StandardError.ReadToEnd())"
        Assert ($null -eq $peerEvents.TakeRequest()) 'Foreign recovery or valid self-claimed hello cannot replace the binding'
    }
    Assert-PeerTestRejected $peerEvents $endpoint (New-PeerTestHello -Socket 'replacement.sock') 'Unsolicited socket replacement'
    Assert-PeerTestRejected $peerEvents $endpoint (New-PeerTestHello -ClaimedStarted ($selfStarted + 1)) 'Subsequent hello with different creation ticks'
    $exchange = Start-PeerTestExchange $endpoint (New-PeerTestHello)
    $request = Get-PipeTestRequest $peerEvents
    Assert ($peerEvents.BindBridge($request)) 'The original identity can repeat hello without replacing its binding'
    Complete-PeerTestRequest $request $exchange
    $peerEvents.Dispose(); $peerEvents = $null

    foreach ($invalidOwner in @(
        @{ Id = $PID; Ticks = $selfStarted + 1 },
        @{ Id = [int]::MaxValue; Ticks = 1 }
    )) {
        $bridge = Start-PeerTestBridge (New-PipeTestName) $invalidOwner.Id $invalidOwner.Ticks
        Assert ($bridge.WaitForExit(5000)) 'Invalid or unobservable owner causes immediate self-exit'
        Assert ($bridge.ExitCode -eq 1) 'Owner observation failure exits only the helper with failure status'
        Assert (-not (Get-Process -Id $PID).HasExited) 'Wrong owner identity never terminates the referenced foreign PID'
    }

    foreach ($stage in @('pipe', 'stdin', 'late-stdin', 'normal')) {
        $owner = Start-PeerTestOwner
        $ownerStarted = $owner.StartTime.ToUniversalTime().Ticks
        $endpoint = New-PipeTestName
        $peerEvents = [WezboxClientEvents]::new($endpoint, 75, $true)
        $bridge = Start-PeerTestBridge $endpoint $owner.Id $ownerStarted
        $request = Get-PipeTestRequest $peerEvents
        Assert ($request.PeerPid -eq $bridge.Id -and $request.ClientPid -eq $bridge.Id) 'Subprocess hello uses its real native peer PID'
        Assert ($request.Started -eq $bridge.StartTime.ToUniversalTime().Ticks) 'Subprocess hello uses its freshly observed creation time'
        if ($stage -ne 'pipe') {
            Assert ($peerEvents.BindBridge($request)) 'Owned subprocess can bind its actual accepted hello'
            $request.Complete('{"request":0,"ok":true}')
            # A second accepted connection proves hello was consumed and its pipe
            # closed. The helper is now blocked on its still-open private stdin.
            Assert-PeerTestRejected $peerEvents $endpoint '{"request":9}' 'Nonmatching peer after subprocess binding'
        }
        if ($stage -eq 'late-stdin') {
            Start-Sleep -Milliseconds 1250
            Assert (-not $bridge.HasExited) 'Independent monitor keeps a helper alive while its owner remains alive'
        }
        if ($stage -eq 'normal') {
            $bridge.StandardInput.Close()
            Assert ($bridge.WaitForExit(5000)) 'Normal stdin EOF ends RunOwned and cancels its owner monitor'
            Assert ($bridge.ExitCode -eq 0) 'Normal RunOwned completion retains a successful exit status'
            Assert (-not $owner.HasExited) 'Normal completion never kills the owner'
            Stop-PeerTestOwner $owner
        }
        else {
            Stop-PeerTestOwner $owner
            Assert ($bridge.WaitForExit(3500)) "Owner death exits the helper while blocked in $stage"
            Assert ($bridge.ExitCode -eq 1) 'Independent owner monitor terminates only its own helper'
        }
        $peerEvents.Dispose(); $peerEvents = $null
    }

    # Also cover death while ConnectAsync has no listener, before any hello can
    # reach a supervisor. The monitor must not depend on exchange completion.
    $owner = Start-PeerTestOwner
    $bridge = Start-PeerTestBridge (New-PipeTestName) $owner.Id $owner.StartTime.ToUniversalTime().Ticks
    Stop-PeerTestOwner $owner
    Assert ($bridge.WaitForExit(2500)) 'Owner death interrupts a helper blocked in initial pipe connection'
    Assert ($bridge.ExitCode -eq 1) 'Initial connection owner death has the same fail-closed exit status'
    Write-Output "PASS: $($script:checks) checks ($legacyChecks original pipe checks; $($script:checks - $legacyChecks) native peer/owner checks)"
}
finally {
    if ($peerEvents) { $peerEvents.Dispose() }
    foreach ($child in $peerChildren) {
        try {
            if (-not $child.HasExited) { $child.Kill(); $child.WaitForExit(5000) | Out-Null }
        }
        finally { $child.Dispose() }
    }
    if ($ownsRuntimeRoot -and [IO.Directory]::Exists($RuntimeRoot)) { [IO.Directory]::Delete($RuntimeRoot, $true) }
}
