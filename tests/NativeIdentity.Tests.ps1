[CmdletBinding()]
param([string]$SocketFixture)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
# Deliberately compile Connection.cs alone: no module or other production C# types.
if (-not ('WezboxConnection' -as [type])) { Add-Type -Path (Join-Path $source 'lib/Connection.cs') }
$script:nativeIdentityChecks = 0
function Assert-NativeIdentity {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:nativeIdentityChecks++
}
function Start-NativeIdentityProcess {
    param([string]$Executable, [string[]]$Arguments, [switch]$Redirect)
    $info = [Diagnostics.ProcessStartInfo]::new($Executable)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = [bool]$Redirect
    $info.RedirectStandardOutput = [bool]$Redirect
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    return [Diagnostics.Process]::Start($info)
}
function Stop-NativeIdentityProcess {
    param($Process)
    if ($Process) {
        if (-not $Process.HasExited) { $Process.Kill() }
        if (-not $Process.WaitForExit(5000)) { throw 'Owned native-identity fixture failed to exit.' }
        $Process.Dispose()
    }
}

if ($IsMacOS) {
    # This fixture is an OS-identity test process, NOT a real WezTerm GUI and NOT
    # evidence of GUI focus. Accepted sockets remain open until fixture disposal.
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Net.Sockets;
using System.Threading;
using System.Threading.Tasks;
public sealed class WezboxNativeIdentityListener : IDisposable
{
    private readonly Socket listener;
    private readonly CancellationTokenSource stop = new CancellationTokenSource();
    private readonly List<Socket> accepted = new List<Socket>();
    private readonly Task accepting;
    public WezboxNativeIdentityListener(string path)
    {
        listener = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
        listener.Bind(new UnixDomainSocketEndPoint(path));
        listener.Listen(16);
        accepting = Accept();
    }
    private async Task Accept()
    {
        try
        {
            while (!stop.IsCancellationRequested)
            {
                Socket peer = await listener.AcceptAsync(stop.Token);
                lock (accepted) accepted.Add(peer);
            }
        }
        catch (OperationCanceledException) { }
        catch (ObjectDisposedException) { }
        catch (SocketException) when (stop.IsCancellationRequested) { }
    }
    public void Dispose()
    {
        stop.Cancel();
        listener.Dispose();
        if (!accepting.Wait(5000)) throw new TimeoutException("Owned Unix listener did not stop.");
        lock (accepted) foreach (Socket peer in accepted) peer.Dispose();
        stop.Dispose();
    }
}
'@
}

if ($SocketFixture) {
    if (-not $IsMacOS) { throw 'Unix peer fixture requires macOS.' }
    $fixtureListener = $null
    $fixtureChild = $null
    try {
        $fixtureListener = [WezboxNativeIdentityListener]::new($SocketFixture)
        $fixtureChild = Start-NativeIdentityProcess /bin/sleep @('120')
        [Console]::Out.WriteLine((@{
            pid = $PID
            childPid = $fixtureChild.Id
            childStarted = $fixtureChild.StartTime.ToUniversalTime().Ticks
        } | ConvertTo-Json -Compress))
        [Console]::Out.Flush()
        [Console]::In.ReadLine() | Out-Null
    }
    finally {
        Stop-NativeIdentityProcess $fixtureChild
        if ($fixtureListener) { $fixtureListener.Dispose() }
    }
    return
}

$current = [Diagnostics.Process]::GetCurrentProcess()
$started = $current.StartTime.ToUniversalTime().Ticks
try {
    Assert-NativeIdentity ($null -ne ('WezboxConnection' -as [type])) 'Connection.cs compiles without other production sources'
    $signature = [WezboxConnection].GetMethod('IsForeground', [type[]]@([int]))
    Assert-NativeIdentity ($null -ne $signature -and $signature.ReturnType -eq [bool]) 'Windows-compatible IsForeground(int) signature is preserved'
    $signature = [WezboxConnection].GetMethod('IsGuiBridge', [type[]]@([int], [long], [int], [long], [string]))
    Assert-NativeIdentity ($null -ne $signature -and $signature.ReturnType -eq [bool]) 'IsGuiBridge has the exact standalone integration signature'
    Assert-NativeIdentity ([WezboxConnection]::IsForeground($PID) -is [bool]) 'Native foreground observation returns bool without changing focus'

    foreach ($badPid in @(0, -1, [int]::MaxValue)) {
        Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($badPid, $started, $PID, $started, "/tmp/gui-sock-$badPid")) "Reject invalid/missing GUI PID $badPid"
        Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($PID, $started, $badPid, $started, "/tmp/gui-sock-$PID")) "Reject invalid/missing bridge PID $badPid"
    }
    foreach ($badTicks in @([long]0, [long]-1, [long]::MaxValue, ($started + 1))) {
        Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($PID, $badTicks, $PID, $started, "/tmp/gui-sock-$PID")) "Reject invalid GUI start ticks $badTicks"
        Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($PID, $started, $PID, $badTicks, "/tmp/gui-sock-$PID")) "Reject invalid bridge start ticks $badTicks"
    }
    foreach ($badSocket in @($null, '', 'relative/gui-sock-1', '/tmp/gui-sock-1.extra', "/tmp/gui-sock-$PID/", "/tmp/gui-sock-$PID`0")) {
        Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($PID, $started, $PID, $started, $badSocket)) 'Reject absent, ambiguous, or incorrectly named GUI socket'
    }
    Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($PID, $started, $PID, $started, "/tmp/gui-sock-$PID")) 'A process cannot be its own GUI bridge'

    # Isolated TCP loopback only; no real WezTerm, tunnel, broker, phone, or service.
    $first = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $second = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $forwarder = $null
    $client = $null
    $upstream = $null
    try {
        $first.Start(); $second.Start()
        $forwarder = [WezboxConnection]::new($first.LocalEndpoint.Port)
        $frontend = $forwarder.Port
        $client = [Net.Sockets.TcpClient]::new('127.0.0.1', $frontend)
        $client.ReceiveTimeout = 5000
        $accept = $first.AcceptTcpClientAsync()
        Assert-NativeIdentity ($accept.Wait(5000)) 'Forwarder still connects to its target'
        $upstream = $accept.GetAwaiter().GetResult()
        $upstream.ReceiveTimeout = 5000
        $incoming = $client.GetStream(); $outgoing = $upstream.GetStream()
        $payload = [Text.Encoding]::UTF8.GetBytes('native-identity forwarder regression')
        $received = [byte[]]::new($payload.Length)
        $incoming.Write($payload); $outgoing.ReadExactly($received)
        Assert-NativeIdentity ([Text.Encoding]::UTF8.GetString($received) -ceq [Text.Encoding]::UTF8.GetString($payload)) 'Forwarder preserves upload bytes'
        Start-Sleep -Milliseconds 3200
        $outgoing.Write($payload); $incoming.ReadExactly($received)
        Assert-NativeIdentity ([Text.Encoding]::UTF8.GetString($received) -ceq [Text.Encoding]::UTF8.GetString($payload)) 'Forwarder preserves download bytes beyond its connect timeout'
        $forwarder.SetTarget(0, $true)
        Assert-NativeIdentity ($incoming.ReadByte() -eq -1) 'Disconnect closes existing forwarding streams'
        $client.Dispose(); $client = $null
        $upstream.Dispose(); $upstream = $null
        $forwarder.SetTarget($second.LocalEndpoint.Port, $false)
        Assert-NativeIdentity ($forwarder.Port -eq $frontend) 'Target replacement preserves the frontend port'
        $client = [Net.Sockets.TcpClient]::new('127.0.0.1', $frontend)
        $accept = $second.AcceptTcpClientAsync()
        Assert-NativeIdentity ($accept.Wait(5000)) 'Forwarder follows the replacement target'
        $upstream = $accept.GetAwaiter().GetResult()
        $upstream.ReceiveTimeout = 5000
        $client.GetStream().Write($payload); $upstream.GetStream().ReadExactly($received)
        Assert-NativeIdentity ([Text.Encoding]::UTF8.GetString($received) -ceq [Text.Encoding]::UTF8.GetString($payload)) 'Replacement forwarding still preserves bytes'
        $rejected = $false
        try { $forwarder.SetTarget(65536, $false) } catch { $rejected = $true }
        Assert-NativeIdentity $rejected 'Forwarder still rejects an invalid target port'
    }
    finally {
        if ($client) { $client.Dispose() }
        if ($upstream) { $upstream.Dispose() }
        if ($forwarder) { $forwarder.Dispose() }
        $first.Stop(); $second.Stop()
    }

    if ($IsMacOS) {
        # Short absolute pathname keeps Darwin's sockaddr_un path within its limit.
        $scratch = Join-Path '/tmp' ('wb-ni-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
        $listener = $null
        $bridge = $null
        $peerFixture = $null
        try {
            $privateMode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute
            [IO.Directory]::CreateDirectory($scratch, $privateMode) | Out-Null
            $socket = Join-Path $scratch "gui-sock-$PID"
            $listener = [WezboxNativeIdentityListener]::new($socket)
            $bridge = Start-NativeIdentityProcess /bin/sleep @('120')
            $bridgeStarted = $bridge.StartTime.ToUniversalTime().Ticks
            Assert-NativeIdentity ([WezboxConnection]::GetSocketPeerPid($socket) -eq $PID) 'Darwin LOCAL_PEERPID observes the real isolated listener process'
            Assert-NativeIdentity ([WezboxConnection]::IsGuiBridge($PID, $started, $bridge.Id, $bridgeStarted, $socket)) 'Fresh identity, direct OS parent, exact basename, and native socket peer all match'
            Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($PID, $started + 1, $bridge.Id, $bridgeStarted, $socket)) 'A genuine peer cannot bless stale GUI start ticks'
            Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($PID, $started, $bridge.Id, $bridgeStarted + 1, $socket)) 'A genuine peer cannot bless stale bridge start ticks'
            foreach ($name in @("gui-sock-0$PID", "gui-sock-$PID.extra", "other-$PID")) {
                Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($PID, $started, $bridge.Id, $bridgeStarted, (Join-Path $scratch $name))) 'No broad basename or path fallback accepts a GUI socket alias'
            }
            $other = Join-Path $scratch 'other'
            [IO.Directory]::CreateDirectory($other) | Out-Null
            $wrongSocket = Join-Path $other "gui-sock-$PID"
            $shell = $current.MainModule.FileName
            $peerFixture = Start-NativeIdentityProcess $shell @('-NoProfile', '-File', $PSCommandPath, '-SocketFixture', $wrongSocket) -Redirect
            $ready = $peerFixture.StandardOutput.ReadLineAsync()
            Assert-NativeIdentity ($ready.Wait(20000)) 'Owned wrong-peer fixture becomes ready within its deadline'
            $peer = $ready.GetAwaiter().GetResult() | ConvertFrom-Json
            Assert-NativeIdentity ($peer.pid -eq $peerFixture.Id) 'Wrong-peer fixture receipt matches the owned process'
            Assert-NativeIdentity ([WezboxConnection]::GetSocketPeerPid($wrongSocket) -eq $peerFixture.Id) 'Native peer observation ignores the forged GUI basename'
            Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($PID, $started, $bridge.Id, $bridgeStarted, $wrongSocket)) 'A correctly named socket owned by the wrong process is rejected'
            Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($PID, $started, $peer.childPid, $peer.childStarted, $socket)) 'A live grandchild with correct start ticks is not a direct GUI child'
            $peerFixture.StandardInput.WriteLine('stop')
            Assert-NativeIdentity ($peerFixture.WaitForExit(10000)) 'Fixture exits after cleaning its own child and listener'
            Assert-NativeIdentity ($peerFixture.ExitCode -eq 0) 'Owned fixture cleanup completes successfully'
            Assert-NativeIdentity ([WezboxConnection]::GetSocketPeerPid($wrongSocket) -eq 0) 'A closed Unix socket fails closed'
            $fileDirectory = Join-Path $scratch 'regular'
            [IO.Directory]::CreateDirectory($fileDirectory) | Out-Null
            $regular = Join-Path $fileDirectory "gui-sock-$PID"
            [IO.File]::WriteAllText($regular, 'not a socket')
            Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($PID, $started, $bridge.Id, $bridgeStarted, $regular)) 'A regular file with the exact basename is not a socket peer'
            Assert-NativeIdentity ([WezboxConnection]::GetSocketPeerPid((Join-Path $scratch 'missing')) -eq 0) 'A missing Unix socket fails closed'
            $bridge.Kill(); $bridge.WaitForExit()
            Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($PID, $started, $bridge.Id, $bridgeStarted, $socket)) 'An exited bridge cannot reuse its former identity'

            $appKit = [Runtime.InteropServices.NativeLibrary]::Load('/System/Library/Frameworks/AppKit.framework/AppKit')
            $objc = [IntPtr]::Zero
            try {
                $objc = [Runtime.InteropServices.NativeLibrary]::Load('/usr/lib/libobjc.A.dylib')
                foreach ($symbol in @('objc_getClass', 'sel_registerName', 'objc_msgSend', 'objc_autoreleasePoolPush', 'objc_autoreleasePoolPop')) {
                    Assert-NativeIdentity ([Runtime.InteropServices.NativeLibrary]::GetExport($objc, $symbol) -ne [IntPtr]::Zero) "Native foreground API export $symbol is available"
                }
                Assert-NativeIdentity ([WezboxConnection]::IsForeground($PID) -is [bool]) 'AppKit foreground smoke returns bool; it does not assert or force real GUI focus'
                Assert-NativeIdentity (-not [WezboxConnection]::IsForeground(-1)) 'Invalid macOS foreground PID fails closed'
            }
            finally {
                if ($objc -ne [IntPtr]::Zero) { [Runtime.InteropServices.NativeLibrary]::Free($objc) }
                [Runtime.InteropServices.NativeLibrary]::Free($appKit)
            }
        }
        finally {
            # The child has a finally block owning its grandchild. Prefer graceful
            # shutdown; never terminate unrelated or system processes.
            if ($peerFixture -and -not $peerFixture.HasExited) {
                try { $peerFixture.StandardInput.WriteLine('stop') } catch { }
                if (-not $peerFixture.WaitForExit(10000)) { $peerFixture.Kill($true) }
            }
            Stop-NativeIdentityProcess $peerFixture
            Stop-NativeIdentityProcess $bridge
            if ($listener) { $listener.Dispose() }
            if ([IO.Directory]::Exists($scratch)) { Remove-Item -LiteralPath $scratch -Recurse -Force }
        }
    }
    else {
        Assert-NativeIdentity (-not [WezboxConnection]::IsGuiBridge($PID, $started, $PID + 1, $started, "/tmp/gui-sock-$PID")) 'Native macOS identity checks fail closed on other operating systems'
        Assert-NativeIdentity ([WezboxConnection]::GetSocketPeerPid('/tmp/gui-sock-1') -eq 0) 'Non-macOS socket observation returns no peer without loading Darwin APIs'
    }
    $platform = if ($IsMacOS) { 'macOS native identity and foreground smoke; no real GUI-focus acceptance' } else { 'non-macOS fail-closed identity, native foreground, isolated TCP regression; macOS checks not run' }
    Write-Host "PASS: $script:nativeIdentityChecks native identity checks ($platform)"
}
finally { $current.Dispose() }
