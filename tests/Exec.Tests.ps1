[CmdletBinding()]
param([string]$WeztermDirectory, [switch]$SingleInteractiveClient, [switch]$TakeoverSmoke)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$source = Split-Path $PSScriptRoot -Parent
Import-Module "$source/lib/Exec.psm1" -Force -DisableNameChecking
Import-Module "$source/lib/Wezbox.psm1" -DisableNameChecking
$script:execChecks = 0

function Assert-Exec {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:execChecks++
}
function Assert-ExecThrows {
    param([scriptblock]$Action, [string]$Message)
    $threw = $false
    try { & $Action | Out-Null } catch { $threw = $true }
    Assert-Exec $threw $Message
}
function Assert-ExecBytes {
    param([byte[]]$Actual, [byte[]]$Expected, [string]$Message)
    Assert-Exec ([Convert]::ToBase64String($Actual) -ceq [Convert]::ToBase64String($Expected)) $Message
}
function New-ExecTestPage {
    param([string]$Id, [byte[]]$Data, [int]$Sequence = 0, [int]$Count = 1)
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Data)).ToLowerInvariant()
    return "WBX1 $Id $Sequence $Count`r`nSHA256 $hash`r`n$([Convert]::ToBase64String($Data))`r`nWBX1-END`r`n"
}

# Parser and framing tests need no binaries, auth, sockets, processes, or installation.
foreach ($file in @('Exec.ps1', 'Exec.psm1', 'WezboxCommand.ps1')) {
    $errors = $null
    $null = [Management.Automation.Language.Parser]::ParseFile((Join-Path $source "lib/$file"), [ref]$null, [ref]$errors)
    Assert-Exec ($errors.Count -eq 0) "PowerShell parses $file ($errors)"
}
Assert-Exec ((Get-WezboxExecOptions @()).help) 'Empty command displays help'
foreach ($flag in @('--help', '-h')) {
    Assert-Exec ((Get-WezboxExecOptions @($flag)).help) "Global $flag displays help"
}
$options = Get-WezboxExecOptions @('Work', '--', 'tool.exe')
Assert-Exec ($options.name -ceq 'Work' -and $options.file -ceq 'tool.exe' -and $options.operation -ceq 'run') 'Parser selects run and profile'
Assert-Exec ($options.id -cmatch '^[a-f0-9]{32}$' -and $options.arguments.Count -eq 0) 'Run defaults to fresh canonical ID and no arguments'
Assert-Exec ($options.id -cne (Get-WezboxExecOptions @('Work', '--', 'tool.exe')).id) 'Independent invocations do not share an execution ID'
Assert-Exec ($options.timeoutSeconds -eq 300 -and $options.waitSeconds -eq 360 -and $options.maxOutputBytes -eq 1048576) 'Execution limits have bounded documented defaults'
$argv = @('space here', 'quote"here', '雪☃', '', '--json', '-NoProfile', 'trailing\', 'x;Write-Error injected')
$options = Get-WezboxExecOptions (@('Work', '--id', ('AB' * 16), '--cwd', 'C:\directory with spaces', '--json', '--remote-pwsh', 'C:\portable pwsh\pwsh.exe', '--', 'C:\program files\tool.exe') + $argv)
Assert-Exec ($options.id -ceq ('ab' * 16) -and $options.json -and $options.cwd -ceq 'C:\directory with spaces') 'ID normalizes without changing cwd data'
Assert-Exec ($options.remotePowerShell -ceq 'C:\portable pwsh\pwsh.exe') 'Portable remote PowerShell is explicit data'
Assert-Exec (($options.arguments | ConvertTo-Json -Compress) -ceq ($argv | ConvertTo-Json -Compress)) 'Delimiter preserves exact spaces, quotes, Unicode, empty and option-shaped argv'
$options = Get-WezboxExecOptions @('Work', '--status', ('0' * 32), '--json', '--kettlebridge', '--broker', 'https://broker.example')
Assert-Exec ($options.operation -ceq 'status' -and $options.file -ceq '' -and $options.kettlebridge) 'Status needs no executable and retains auth mode'
$options = Get-WezboxExecOptions @('Work', '--cwd', '\\host\share\folder', '--', 'tool')
Assert-Exec ($options.cwd -ceq '\\host\share\folder') 'Absolute UNC cwd is accepted'
foreach ($name in @('../escape', '..\escape', 'bad name', 'NUL', 'list')) {
    Assert-ExecThrows { Get-WezboxExecOptions @($name, '--', 'tool') } "Reject unsafe profile $name"
}
$badCases = @(
    @('Work'), @('Work', '--'), @('Work', '--', ''), @('Work', '--Json', '--', 'tool'),
    @('Work', '--unknown', '--', 'tool'), @('Work', '--json', '--json', '--', 'tool'),
    @('Work', '--id'), @('Work', '--id', '../receipt', '--', 'tool'),
    @('Work', '--id', ('0' * 31), '--', 'tool'), @('Work', '--id', ('g' * 32), '--', 'tool'),
    @('Work', '--id', ('0' * 32), '--status', ('1' * 32)),
    @('Work', '--status', ('0' * 32), '--', 'tool'), @('Work', '--cwd', 'relative', '--', 'tool'),
    @('Work', '--cwd', 'C:relative', '--', 'tool'), @('Work', '--broker', 'https://broker.example', '--', 'tool'),
    @('Work', '--timeout-seconds', 'one', '--', 'tool'), @('Work', '--timeout-seconds', '0', '--', 'tool'),
    @('Work', '--timeout-seconds', '86401', '--', 'tool'), @('Work', '--wait-seconds', '0', '--', 'tool'),
    @('Work', '--wait-seconds', '86761', '--', 'tool'), @('Work', '--max-output-bytes', '1023', '--', 'tool'),
    @('Work', '--max-output-bytes', '16777217', '--', 'tool'),
    @('Work', '--', ("bad" + [char]0)), @('Work', '--', 'tool', ("arg" + [char]0)),
    @('Work', '--cwd', ("C:\bad" + [char]0), '--', 'tool')
)
foreach ($case in $badCases) {
    Assert-ExecThrows { Get-WezboxExecOptions $case } "Reject invalid options $($case -join ' ')"
}
foreach ($pair in @(@('completed', 7, 7), @('timedOut', $null, 124), @('failed', $null, 126), @('outputLimit', $null, 126), @('unknown', $null, 125), @('running', $null, 125))) {
    Assert-Exec ((Get-WezboxExecExitCode ([pscustomobject]@{ state = $pair[0]; exitCode = $pair[1] })) -eq $pair[2]) "Exit mapping for $($pair[0])"
}
$id = '0123456789abcdef0123456789abcdef'
$data = [Text.Encoding]::UTF8.GetBytes('framing 雪')
$pageText = New-ExecTestPage $id $data
$page = ConvertFrom-WezboxExecPage $pageText $id
Assert-Exec ($page.sequence -eq 0 -and $page.count -eq 1) 'Receipt page parses sequence metadata'
Assert-ExecBytes $page.data $data 'Receipt page integrity preserves exact bytes'
$paddedPage = ConvertFrom-WezboxExecPage ($pageText -replace "`r`n", "     `r`n") $id
Assert-ExecBytes $paddedPage.data $data 'Terminal right-padding after clear-screen does not prevent verified frame decoding'
Assert-Exec ($null -eq (ConvertFrom-WezboxExecPage $pageText ('f' * 32))) 'An unrelated execution page is not accepted'
Assert-Exec ($null -eq (ConvertFrom-WezboxExecPage 'incomplete terminal screen' $id)) 'Incomplete output is not treated as a receipt'
$hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($data)).ToLowerInvariant()
Assert-ExecThrows { ConvertFrom-WezboxExecPage ($pageText.Replace($hash, ('0' * 64))) $id } 'A corrupt page fails its SHA256 check'
Assert-ExecThrows { ConvertFrom-WezboxExecPage (New-ExecTestPage $id $data 1 1) $id } 'Sequence at or beyond page count is rejected'
Assert-ExecThrows { ConvertFrom-WezboxExecPage (New-ExecTestPage $id $data 0 0) $id } 'Zero page count is rejected'
Assert-ExecThrows { ConvertFrom-WezboxExecPage (New-ExecTestPage $id ([byte[]]::new(8193))) $id } 'Oversized result frame is rejected'
$receiptBytes = [Text.Encoding]::UTF8.GetBytes((@{ version = 1; id = $id; state = 'completed'; exitCode = 0; stdout = ''; stderr = '' } | ConvertTo-Json -Compress))
$split = [int]($receiptBytes.Length / 2)
$pages = @((New-ExecTestPage $id $receiptBytes[0..($split - 1)] 0 2), (New-ExecTestPage $id $receiptBytes[$split..($receiptBytes.Length - 1)] 1 2))
$exchange = @{ index = 0; acks = [Collections.Generic.List[string]]::new() }
$fakeCli = {
    param($Arguments, $InputText)
    if ($Arguments[0] -eq 'get-text') { return $pages[[Math]::Min($exchange.index, 1)] }
    if ($Arguments[0] -eq 'send-text') { $exchange.acks.Add($InputText); $exchange.index++; return '' }
    throw 'Only read and ACK are allowed while receiving a receipt'
}.GetNewClosure()
$result = Receive-WezboxExecResult $fakeCli '42' $id 2
Assert-Exec ($result.state -ceq 'completed' -and $exchange.acks.Count -eq 2) 'Result reassembly acknowledges each verified page without submitting any command'
Assert-Exec ($exchange.acks[0] -ceq "WBX1-ACK:$($id):0`r" -and $exchange.acks[1] -ceq "WBX1-ACK:$($id):1`r") 'ACK binds the execution ID and exact page sequence'
Assert-ExecThrows { Receive-WezboxExecResult { param($Arguments, $InputText) 'not ready' } '42' $id 1 } 'Result wait is bounded and fails rather than replaying submission'
$singleReceiptPage = New-ExecTestPage $id $receiptBytes
$finalAckCli = {
    param($Arguments, $InputText)
    if ($Arguments[0] -eq 'get-text') { return $singleReceiptPage }
    throw 'Simulated final ACK transport failure'
}.GetNewClosure()
$knownResult = Receive-WezboxExecResult $finalAckCli '42' $id 2
Assert-Exec ($knownResult.state -ceq 'completed' -and $knownResult.exitCode -eq 0) 'Final ACK failure does not erase an already validated complete outcome'
$interimAckCli = {
    param($Arguments, $InputText)
    if ($Arguments[0] -eq 'get-text') { return $pages[0] }
    throw 'Simulated interim ACK transport failure'
}.GetNewClosure()
Assert-ExecThrows { Receive-WezboxExecResult $interimAckCli '42' $id 2 } 'Interim ACK failure cannot fabricate an incomplete receipt'
# Route-only subprocess fixtures exercise the exact production wrapper without
# importing the real GUI launcher or making a service call.
$routeScratch = Join-Path ([IO.Path]::GetTempPath()) ('we-route-' + [guid]::NewGuid().ToString('N'))
try {
    $null = [IO.Directory]::CreateDirectory((Join-Path $routeScratch 'lib'))
    Copy-Item -LiteralPath (Join-Path $source 'lib/WezboxCommand.ps1') -Destination (Join-Path $routeScratch 'lib/WezboxCommand.ps1')
    [IO.File]::WriteAllText((Join-Path $routeScratch 'lib/Exec.ps1'), @'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::WriteLine((@{route='exec'; argv=@($args)} | ConvertTo-Json -Compress))
exit 0
'@)
    [IO.File]::WriteAllText((Join-Path $routeScratch 'lib/Invoke-Wezbox.ps1'), @'
param([string]$Name, [switch]$Kettlebridge)
[Console]::WriteLine((@{route='legacy'; name=$Name; kettlebridge=[bool]$Kettlebridge; argv=@($args)} | ConvertTo-Json -Compress))
exit 0
'@)
    function Invoke-ExecRoute {
        param([string[]]$Arguments)
        $info = [Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
        $info.UseShellExecute = $false; $info.CreateNoWindow = $true
        $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true
        foreach ($argument in (@('-NoProfile', '-File', (Join-Path $routeScratch 'lib/WezboxCommand.ps1')) + $Arguments)) { $info.ArgumentList.Add($argument) }
        $process = [Diagnostics.Process]::Start($info)
        $ticks = $process.StartTime.ToUniversalTime().Ticks
        try {
            $out = $process.StandardOutput.ReadToEndAsync(); $err = $process.StandardError.ReadToEndAsync()
            if (-not $process.WaitForExit(15000)) { throw 'Route fixture exceeded deadline' }
            Assert-Exec ($process.ExitCode -eq 0) "Route fixture completed: $($err.GetAwaiter().GetResult())"
            return ($out.GetAwaiter().GetResult() | ConvertFrom-Json)
        }
        finally {
            if (-not $process.HasExited) {
                $current = Get-Process -Id $process.Id -ErrorAction SilentlyContinue
                try {
                    if ($current -and $current.StartTime.ToUniversalTime().Ticks -eq $ticks -and $current.Path -ieq $info.FileName) { $current.Kill(); $null = $current.WaitForExit(5000) }
                }
                finally { if ($current) { $current.Dispose() } }
            }
            $process.Dispose()
        }
    }
    $routed = Invoke-ExecRoute @('exec')
    Assert-Exec ($routed.route -ceq 'exec' -and $routed.argv.Count -eq 0) 'Bare exec without a legacy alias routes to exec help'
    $null = [IO.Directory]::CreateDirectory((Join-Path $routeScratch 'profiles/exec'))
    [IO.File]::WriteAllText((Join-Path $routeScratch 'profiles/exec/profile.json'), '{}')
    $routed = Invoke-ExecRoute @('exec')
    Assert-Exec ($routed.route -ceq 'legacy' -and $routed.name -ceq 'exec') 'Pre-existing bare legacy alias named exec remains reachable'
    $routed = Invoke-ExecRoute @('-Name', 'exec', '--kettlebridge')
    Assert-Exec ($routed.route -ceq 'legacy' -and $routed.name -ceq 'exec' -and $routed.argv[0] -ceq '--kettlebridge') 'Explicit legacy -Name exec survives GNU Kettlebridge flag routing'
    $routed = Invoke-ExecRoute @('-Name', 'exec', '-Kettlebridge')
    Assert-Exec ($routed.route -ceq 'legacy' -and $routed.name -ceq 'exec' -and $routed.kettlebridge) 'Legacy named switch parameters are rebound rather than passed as positional strings'
    $routed = Invoke-ExecRoute @('exec', 'Work', '--', 'tool', '', '雪', 'quote"here')
    Assert-Exec ($routed.route -ceq 'exec' -and $routed.argv.Count -eq 6 -and $routed.argv[3] -ceq '' -and $routed.argv[4] -ceq '雪' -and $routed.argv[5] -ceq 'quote"here') "Dispatcher preserves argument data even when a legacy exec alias exists ($($routed | ConvertTo-Json -Compress))"
}
finally { if (Test-Path -LiteralPath $routeScratch) { Remove-Item -LiteralPath $routeScratch -Recurse -Force } }
Write-Host "PASS: $script:execChecks exec parser/protocol/dispatch checks"
if (-not $WeztermDirectory) {
    Write-Host 'SKIP: real pinned Windows CLI/mux fixture (opt in with -WeztermDirectory)'
    exit 0
}
if (-not $IsWindows) { throw 'The real exec fixture requires Windows.' }

# This shim is a TEST TLS endpoint, not the native WezTerm TLS listener. The
# pinned Windows native TLS listener unconditionally initializes PKI under the
# real OS known-folder home, ignoring HOME/USERPROFILE. Never start it here.
# Instead: production client -> fake Dev Tunnel -> mutually authenticated shim
# -> pinned Windows mux's explicit private Unix socket. Native TLS interoperability
# is covered separately; this fixture proves real Windows spawn/runner semantics.
if (-not ('WezboxExecTestTlsEndpoint' -as [type])) {
    Add-Type -TypeDefinition @'
#pragma warning disable SYSLIB0057
using System;
using System.Collections.Concurrent;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography.X509Certificates;
using System.Threading;
using System.Threading.Tasks;
public sealed class WezboxExecTestTlsEndpoint : IDisposable
{
    readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
    readonly CancellationTokenSource stop = new CancellationTokenSource();
    readonly ConcurrentBag<Task> workers = new ConcurrentBag<Task>();
    readonly X509Certificate2 ca, server;
    readonly string socket, username;
    readonly Task accepting;
    public int Port { get; private set; }
    public int Accepted;
    public readonly ConcurrentQueue<string> Errors = new ConcurrentQueue<string>();
    public WezboxExecTestTlsEndpoint(string socket, string certificates, string username, string serverName = "server")
    {
        this.socket = socket; this.username = username;
        ca = X509Certificate2.CreateFromPem(File.ReadAllText(Path.Combine(certificates, "ca.pem")));
        using (var pem = X509Certificate2.CreateFromPemFile(Path.Combine(certificates, serverName + ".pem"), Path.Combine(certificates, serverName + "-key.pem")))
            server = new X509Certificate2(pem.Export(X509ContentType.Pfx));
        listener.Start(); Port = ((IPEndPoint)listener.LocalEndpoint).Port;
        accepting = Accept();
    }
    bool Validate(object sender, X509Certificate certificate, X509Chain supplied, SslPolicyErrors errors)
    {
        if (certificate == null || (errors & SslPolicyErrors.RemoteCertificateNotAvailable) != 0) return false;
        using (var peer = new X509Certificate2(certificate))
        using (var chain = new X509Chain())
        {
            if (peer.GetNameInfo(X509NameType.SimpleName, false) != username) return false;
            chain.ChainPolicy.TrustMode = X509ChainTrustMode.CustomRootTrust;
            chain.ChainPolicy.CustomTrustStore.Add(ca);
            chain.ChainPolicy.RevocationMode = X509RevocationMode.NoCheck;
            chain.ChainPolicy.DisableCertificateDownloads = true;
            chain.ChainPolicy.ApplicationPolicy.Add(new System.Security.Cryptography.Oid("1.3.6.1.5.5.7.3.2"));
            return chain.Build(peer);
        }
    }
    async Task Accept()
    {
        try {
            while (!stop.IsCancellationRequested) {
                TcpClient peer = await listener.AcceptTcpClientAsync(stop.Token);
                workers.Add(Relay(peer));
            }
        } catch (OperationCanceledException) { }
          catch (ObjectDisposedException) { }
          catch (SocketException) when (stop.IsCancellationRequested) { }
    }
    async Task Relay(TcpClient peer)
    {
        using (peer)
        using (var tls = new SslStream(peer.GetStream(), false, Validate))
        using (var native = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified))
        using (var lifetime = CancellationTokenSource.CreateLinkedTokenSource(stop.Token))
        {
            lifetime.CancelAfter(TimeSpan.FromMinutes(5));
            try {
                await tls.AuthenticateAsServerAsync(new SslServerAuthenticationOptions {
                    ServerCertificate = server, ClientCertificateRequired = true,
                    CertificateRevocationCheckMode = X509RevocationMode.NoCheck,
                    EnabledSslProtocols = SslProtocols.Tls12,
                    AllowTlsResume = false
                }, lifetime.Token);
                Interlocked.Increment(ref Accepted);
                await native.ConnectAsync(new UnixDomainSocketEndPoint(socket), lifetime.Token);
                using (var upstream = new NetworkStream(native, false)) {
                    Task upload = tls.CopyToAsync(upstream, lifetime.Token);
                    Task download = upstream.CopyToAsync(tls, lifetime.Token);
                    await Task.WhenAny(upload, download);
                    lifetime.Cancel();
                    native.Dispose();
                    try { await Task.WhenAll(upload, download); } catch { }
                }
            } catch (OperationCanceledException) { }
              catch (IOException) { }
              catch (SocketException) { }
              catch (Exception e) { Errors.Enqueue(e.GetType().Name + ": " + e.Message); }
        }
    }
    public void Dispose()
    {
        stop.Cancel(); listener.Stop();
        if (!accepting.Wait(5000)) throw new TimeoutException("Fixture TLS accept loop did not stop");
        if (!Task.WaitAll(workers.ToArray(), 10000)) throw new TimeoutException("Fixture TLS relays did not stop");
        server.Dispose(); ca.Dispose(); stop.Dispose();
    }
}
'@
}

# A short unique suffix keeps fixture AF_UNIX paths below 103 UTF-8 bytes.
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('we-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$shell = (Get-Process -Id $PID).Path
$script:execOwned = [Collections.Generic.List[object]]::new()
$script:execEnvironment = @{}
$mux = $null; $endpoint = $null; $tunnel = $null; $transport = $null; $unrelatedPane = $null
$ownershipGateway = $null; $inspectionOwnership = $null; $interactiveOwner = $null
$remoteIdentityPaths = [Collections.Generic.List[string]]::new()
$eventId = 'wezbox-exec-gui-' + [guid]::NewGuid().ToString('N')
$eventMonitor = $false
$script:freshGui = [Collections.Generic.HashSet[string]]::new()
$guiBaseline = [Collections.Generic.HashSet[string]]::new()
foreach ($gui in @(Get-Process -Name wezterm-gui -ErrorAction SilentlyContinue)) {
    try { $null = $guiBaseline.Add("$($gui.Id):$($gui.StartTime.ToUniversalTime().Ticks)") } finally { $gui.Dispose() }
}
function Watch-ExecGui {
    foreach ($gui in @(Get-Process -Name wezterm-gui -ErrorAction SilentlyContinue)) {
        try {
            $identity = "$($gui.Id):$($gui.StartTime.ToUniversalTime().Ticks)"
            if (-not $guiBaseline.Contains($identity)) { $null = $script:freshGui.Add($identity) }
        }
        finally { $gui.Dispose() }
    }
}
function Start-ExecOwned {
    param([string]$Executable, [string[]]$Arguments, [hashtable]$Environment = @{})
    $info = [Diagnostics.ProcessStartInfo]::new($Executable)
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true; $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    foreach ($key in $script:execEnvironment.Keys) { $info.Environment[$key] = $script:execEnvironment[$key] }
    foreach ($key in $Environment.Keys) { $info.Environment[$key] = $Environment[$key] }
    foreach ($key in @('WEZTERM_PANE', 'WEZTERM_UNIX_SOCKET', 'WEZTERM_EXECUTABLE')) { $null = $info.Environment.Remove($key) }
    $process = [Diagnostics.Process]::Start($info)
    $entry = [pscustomobject]@{ process = $process; pid = $process.Id; ticks = $process.StartTime.ToUniversalTime().Ticks
        executable = [IO.Path]::GetFullPath($Executable); stdout = [IO.MemoryStream]::new(); stderr = [IO.MemoryStream]::new(); outTask = $null; errTask = $null }
    $entry.outTask = $process.StandardOutput.BaseStream.CopyToAsync($entry.stdout)
    $entry.errTask = $process.StandardError.BaseStream.CopyToAsync($entry.stderr)
    $script:execOwned.Add($entry)
    $process.StandardInput.Close()
    return $entry
}
function Stop-ExecOwned {
    param($Entry)
    if (-not $Entry -or $Entry.process.HasExited) { return }
    $current = Get-Process -Id $Entry.pid -ErrorAction SilentlyContinue
    try {
        if (-not $current) { return }
        if ($current.StartTime.ToUniversalTime().Ticks -ne $Entry.ticks -or $current.Path -ine $Entry.executable) {
            throw "Refusing cleanup of changed process identity $($Entry.pid)"
        }
        $current.Kill()
        if (-not $current.WaitForExit(10000)) { throw "Owned process $($Entry.pid) did not exit" }
    }
    finally { if ($current) { $current.Dispose() } }
}
function Stop-ExecRemoteIdentity {
    param([string]$IdentityPath)
    if (-not (Test-Path -LiteralPath $IdentityPath)) { return }
    $identity = Get-Content -LiteralPath $IdentityPath -Raw | ConvertFrom-Json
    $current = Get-Process -Id $identity.pid -ErrorAction SilentlyContinue
    try {
        if (-not $current -or $current.StartTime.ToUniversalTime().Ticks -ne $identity.ticks) { return }
        if ($current.Path -ine $identity.executable -or $current.Path -ine $shell) {
            throw "Refusing remote fixture cleanup of changed executable $($identity.pid)"
        }
        $current.Kill()
        if (-not $current.WaitForExit(5000)) { throw "Owned remote fixture process $($identity.pid) did not stop" }
    }
    finally { if ($current) { $current.Dispose() } }
}
function Complete-ExecOwned {
    param($Entry, [int]$Seconds = 90)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (-not $Entry.process.WaitForExit(50)) {
        Watch-ExecGui
        if ($clock.Elapsed.TotalSeconds -ge $Seconds) {
            Stop-ExecOwned $Entry
            throw "Owned subprocess exceeded test deadline; stderr: $([Text.Encoding]::UTF8.GetString($Entry.stderr.ToArray()))"
        }
    }
    Assert-Exec ($Entry.outTask.Wait(5000) -and $Entry.errTask.Wait(5000)) 'Owned subprocess closes both raw output streams'
    return [pscustomobject]@{ exitCode = $Entry.process.ExitCode; stdout = $Entry.stdout.ToArray(); stderr = $Entry.stderr.ToArray() }
}
function Wait-ExecCondition {
    param([scriptblock]$Condition, [string]$Message, [int]$Seconds = 15)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        Watch-ExecGui
        $value = & $Condition
        if ($value) { return $value }
        Start-Sleep -Milliseconds 75
    } while ($clock.Elapsed.TotalSeconds -lt $Seconds)
    throw "Timed out: $Message"
}
function Invoke-ExecFixture {
    param([string[]]$Arguments, [switch]$Dispatch, [switch]$Raw, [hashtable]$Environment = @{})
    $scriptFile = if ($Dispatch) { 'WezboxCommand.ps1' } else { 'Exec.ps1' }
    $prefix = @('-NoLogo', '-NoProfile', '-File', (Join-Path $root "lib/$scriptFile"))
    if ($Dispatch) { $prefix += 'exec' }
    $entry = Start-ExecOwned $shell ($prefix + @('Fixture', '--remote-pwsh', $shell) + $Arguments) -Environment $Environment
    $captured = Complete-ExecOwned $entry
    if ($Raw) { return $captured }
    $text = [Text.Encoding]::UTF8.GetString($captured.stdout)
    try { $receipt = $text | ConvertFrom-Json }
    catch { throw "CLI did not return JSON (exit $($captured.exitCode)): $text ; stderr: $([Text.Encoding]::UTF8.GetString($captured.stderr))" }
    if (-not $receipt -or -not $receipt.PSObject.Properties['version']) {
        throw "CLI returned no versioned receipt (exit $($captured.exitCode)): $text ; stderr: $([Text.Encoding]::UTF8.GetString($captured.stderr))"
    }
    Assert-Exec ($receipt.version -eq 1 -and $receipt.id -cmatch '^[a-f0-9]{32}$') 'Production CLI returns a versioned execution receipt'
    return [pscustomobject]@{ exitCode = $captured.exitCode; receipt = $receipt; stdout = $captured.stdout; stderr = $captured.stderr }
}
function Get-ExecFixturePanes {
    $text = Invoke-WezboxExecCli $cli $cliConfig $clientSocket @('list', '--format', 'json')
    return @($text | ConvertFrom-Json)
}
function Assert-ExecPaneCleanup {
    param([string]$ExpectedPane, [int]$Seconds = 15)
    try {
        $null = Wait-ExecCondition {
            $panes = @(Get-ExecFixturePanes)
            $panes.Count -eq 1 -and [string]$panes[0].pane_id -ceq $ExpectedPane
        } 'only the unrelated pre-existing pane remains' -Seconds $Seconds
    }
    catch {
        $remaining = @(Get-ExecFixturePanes)
        $screens = foreach ($leftover in $remaining) {
            if ([string]$leftover.pane_id -cne $ExpectedPane) {
                "pane $($leftover.pane_id): " + (Invoke-WezboxExecCli $cli $cliConfig $clientSocket @('get-text', '--pane-id', [string]$leftover.pane_id))
            }
        }
        throw "Pane cleanup failed: $($remaining | ConvertTo-Json -Compress) at $((Get-PSCallStack | ForEach-Object { $_.ScriptLineNumber }) -join ','); $($screens -join '; ')"
    }
    Assert-Exec $true 'Completed invocation removes only its owned execution pane'
}
function Assert-ExecRemoteStopped {
    param([string]$IdentityPath)
    Assert-Exec (Test-Path -LiteralPath $IdentityPath) 'Remote command produced its fresh process identity'
    $identity = Get-Content -LiteralPath $IdentityPath -Raw | ConvertFrom-Json
    $null = Wait-ExecCondition {
        $current = Get-Process -Id $identity.pid -ErrorAction SilentlyContinue
        try { -not $current -or $current.StartTime.ToUniversalTime().Ticks -ne $identity.ticks }
        finally { if ($current) { $current.Dispose() } }
    } "bounded remote command process exits ($IdentityPath)"
    Assert-Exec $true 'Timed-out or output-capped command leaves no live owned process'
}

try {
    Protect-WezboxDirectory $scratch
    $dependency = Get-Content (Join-Path $source 'dependencies.json') -Raw | ConvertFrom-Json
    $WeztermDirectory = [IO.Path]::GetFullPath($WeztermDirectory)
    Assert-Exec ($dependency.wezterm.version -ceq '20240203-110809-5046fc22') 'Fixture targets the reviewed pinned WezTerm protocol version'
    $binaries = Join-Path $scratch 'cli-only'
    Protect-WezboxDirectory $binaries
    foreach ($name in @('wezterm.exe', 'wezterm-mux-server.exe', 'OpenConsole.exe', 'conpty.dll')) {
        $original = Join-Path $WeztermDirectory $name
        Assert-Exec ((Get-FileHash -LiteralPath $original -Algorithm SHA256).Hash -ieq $dependency.wezterm.files.$name) "Real fixture input $name matches pinned hash"
        Copy-Item -LiteralPath $original -Destination $binaries
        Assert-Exec ((Get-FileHash -LiteralPath (Join-Path $binaries $name) -Algorithm SHA256).Hash -ieq $dependency.wezterm.files.$name) "Isolated copy of $name retains pinned hash"
    }
    Assert-Exec (-not (Test-Path -LiteralPath (Join-Path $binaries 'wezterm-gui.exe'))) 'Isolated CLI directory deliberately has no GUI executable'
    $cli = Join-Path $binaries 'wezterm.exe'
    $root = Join-Path $scratch 'runtime'
    Protect-WezboxDirectory $root
    # Do NOT call Install-WezboxRuntime: it modifies the real user's persistent PATH.
    Copy-Item -LiteralPath (Join-Path $source 'lib') -Destination $root -Recurse
    Copy-Item -LiteralPath (Join-Path $source 'dependencies.json') -Destination $root
    foreach ($required in @('ExecRunner.ps1', 'ExecTransport.cs')) {
        Assert-Exec (Test-Path -LiteralPath (Join-Path $root "lib/$required")) "Production $required exists for opt-in real tests"
    }
    if (-not ('WezboxExecTransport' -as [type])) { Add-Type -Path (Join-Path $root 'lib/ExecTransport.cs') }
    $homeDirectory = Join-Path $scratch 'home'
    foreach ($directory in @($homeDirectory, "$homeDirectory/AppData/Roaming", "$homeDirectory/AppData/Local", "$scratch/temp")) {
        Protect-WezboxDirectory $directory
    }
    $username = 'wezbox-exec-fixture'
    $script:execEnvironment = @{
        USER = $username; USERNAME = $username; HOME = $homeDirectory; USERPROFILE = $homeDirectory
        APPDATA = "$homeDirectory/AppData/Roaming"; LOCALAPPDATA = "$homeDirectory/AppData/Local"
        TEMP = "$scratch/temp"; TMP = "$scratch/temp"; XDG_RUNTIME_DIR = "$scratch/temp"
        WEZBOX_TEST_LOGGED_OUT = '0'
        PATH = ((Split-Path $shell -Parent) + ';' + $binaries + ';' + $env:SystemRoot + '/System32;' + $env:SystemRoot)
    }
    $certificates = Join-Path $scratch 'certs'
    New-WezboxCertificates $certificates $username
    $muxSocket = Join-Path $scratch 'host.sock'
    $serverConfig = Join-Path $scratch 'host.lua'
    Write-WezboxServerConfig $serverConfig $certificates 19879 $shell
    # Reuse the production default_prog generator, but remove the native TLS
    # listener BEFORE startup; its lazy automatic PKI is unsafe for a shared user.
    $lua = [IO.File]::ReadAllText($serverConfig)
    $tlsSection = '(?s)  tls_servers = \{\{.*?  \}\},'
    Assert-Exec ([regex]::Matches($lua, $tlsSection).Count -eq 1) 'Fixture can remove exactly the generated native TLS section'
    $lua = [regex]::Replace($lua, $tlsSection, ('  tls_servers = {},' + "`n  unix_domains = {{ name = 'fixture', socket_path = " + (ConvertTo-WezboxLuaString $muxSocket) + ' }},'))
    $lua = $lua.Replace("'-NoLogo'", "'-NoLogo', '-NoProfile'")
    Assert-Exec ($lua.Contains('tls_servers = {},') -and -not $lua.Contains('pem_private_key') -and $lua.Contains('socket_path = ')) 'Mux startup config has no native TLS listener and has an explicit private socket'
    Write-WezboxText $serverConfig $lua
    $cliConfig = Join-Path $scratch 'cli.lua'
    Write-WezboxText $cliConfig 'return { unix_domains = {}, tls_clients = {}, automatically_reload_config = false }'
    try {
        $null = Register-CimIndicationEvent -Namespace root/cimv2 -Query "SELECT * FROM Win32_ProcessStartTrace WHERE ProcessName = 'wezterm-gui.exe'" -SourceIdentifier $eventId
        $eventMonitor = $true
    }
    catch { Write-Host "NOTE: GUI start-event monitoring unavailable: $($_.Exception.Message); sampling fresh PID/start ticks throughout subprocess waits instead." }
    $mux = Start-ExecOwned (Join-Path $binaries 'wezterm-mux-server.exe') @('--config-file', $serverConfig)
    $null = Wait-ExecCondition { Test-Path -LiteralPath $muxSocket } 'isolated native mux socket starts'
    Assert-Exec (-not $mux.process.HasExited) 'Pinned Windows headless mux runs without any GUI binary'
    $endpoint = [WezboxExecTestTlsEndpoint]::new($muxSocket, $certificates, $username)
    $fakeTunnel = Join-Path $scratch 'fake-tunnel.exe'
    Invoke-WezboxNative (Join-Path $env:SystemRoot 'Microsoft.NET/Framework64/v4.0.30319/csc.exe') @('/nologo', '/target:exe', "/out:$fakeTunnel", (Join-Path $PSScriptRoot 'ConnectionFixture.cs')) | Out-Null
    $advertisedPort = $endpoint.Port
    if ($SingleInteractiveClient) {
        if (-not ('WezboxOwnershipServer' -as [type])) { Add-Type -Path "$source/lib/Ownership.cs" }
        $ownershipGateway = [WezboxOwnershipServer]::new(0, $endpoint.Port, "$certificates/ca.pem",
            "$certificates/server.pem", "$certificates/server-key.pem", $username, "$scratch/owner.json")
        $advertisedPort = $ownershipGateway.Port
        $interactiveOwner = [WezboxOwnershipClient]::new($advertisedPort, $certificates, $null)
        Assert-Exec ($interactiveOwner.EnsureConnected($false)) 'First interactive client claims empty fixture host'
    }
    $script:execEnvironment.WEZBOX_TEST_TARGET = [string]$advertisedPort
    $profileDirectory = Join-Path $root 'profiles/Fixture'
    Protect-WezboxDirectory "$profileDirectory/certs"
    foreach ($name in @('ca.pem', 'client.pem', 'client-key.pem')) { Copy-Item -LiteralPath "$certificates/$name" -Destination "$profileDirectory/certs/$name" }
    $profile = [pscustomobject]@{ name = 'Fixture'; role = 'laptop'; port = 9879; tunnelId = 'fixture'; devtunnel = $fakeTunnel
        weztermDirectory = $binaries; pwsh = $shell; username = $username }
    if ($SingleInteractiveClient) { $profile | Add-Member -NotePropertyName singleInteractiveClient -NotePropertyValue $true }
    Save-WezboxJson "$profileDirectory/profile.json" $profile
    # Only this parent-process environment value is needed by the genuine tunnel
    # seam used for independent fixture inspection. Restore it in finally.
    $oldTarget = [Environment]::GetEnvironmentVariable('WEZBOX_TEST_TARGET')
    $oldLoggedOut = [Environment]::GetEnvironmentVariable('WEZBOX_TEST_LOGGED_OUT')
    $env:WEZBOX_TEST_TARGET = [string]$advertisedPort; $env:WEZBOX_TEST_LOGGED_OUT = '0'
    $tunnelDirectory = Join-Path $scratch 'inspection-tunnel'
    Protect-WezboxDirectory $tunnelDirectory
    $tunnel = Start-WezboxClientTunnel $profile $tunnelDirectory
    $script:execOwned.Add([pscustomobject]@{ process = $tunnel.process; pid = $tunnel.process.Id; ticks = $tunnel.process.StartTime.ToUniversalTime().Ticks
        executable = $fakeTunnel; stdout = $null; stderr = $null; outTask = $null; errTask = $null })
    $clientSocket = Join-Path $scratch 'client.sock'
    $inspectionPort = $tunnel.port
    if ($SingleInteractiveClient) {
        $inspectionOwnership = [WezboxOwnershipClient]::new($tunnel.port, $certificates, $null, $true)
        Assert-Exec ($inspectionOwnership.EnsureConnected($false)) 'Inspection headless transport does not claim GUI ownership'
        $inspectionPort = $inspectionOwnership.Port
    }
    $transport = [WezboxExecTransport]::new($clientSocket, $inspectionPort, "$certificates/ca.pem", "$certificates/client.pem", "$certificates/client-key.pem")
    $initialPanes = @(Get-ExecFixturePanes)
    Assert-Exec ($initialPanes.Count -ge 0) 'Fresh real pinned mux protocol list works through production tunnel and authenticated transport'
    # Native Windows mux may start a default shell on startup. These panes belong
    # to this just-created private mux, never to an existing connector.
    foreach ($initialPane in $initialPanes) {
        $null = Invoke-WezboxExecCli $cli $cliConfig $clientSocket @('kill-pane', '--pane-id', [string]$initialPane.pane_id)
    }
    $probe = Join-Path $scratch 'probe.ps1'
    Write-WezboxText $probe @'
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
function Identity([string]$Path) {
    $self = Get-Process -Id $PID
    try { [IO.File]::WriteAllText($Path, (@{pid=$PID; ticks=$self.StartTime.ToUniversalTime().Ticks; executable=$self.Path} | ConvertTo-Json -Compress)) }
    finally { $self.Dispose() }
}
switch -CaseSensitive ($args[0]) {
    'marker' {
        [IO.File]::AppendAllText($args[1], $args[2] + "`n", [Text.UTF8Encoding]::new($false))
        [Console]::OpenStandardOutput().Write([byte[]]@(0,1,13,10,27,255,65))
        [Console]::OpenStandardError().Write([byte[]]@(69,0,254,10))
        exit 0
    }
    'nonzero' { [Console]::OpenStandardOutput().Write([byte[]]@(110,111,10)); [Console]::OpenStandardError().Write([byte[]]@(101,114,114)); exit 23 }
    'argv' { [Console]::OpenStandardOutput().Write([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($args | Select-Object -Skip 1) -Compress))); exit 0 }
    'cwd' { [Console]::OpenStandardOutput().Write([Text.Encoding]::UTF8.GetBytes([Environment]::CurrentDirectory)); exit 0 }
    'stdin' { if ([Console]::OpenStandardInput().ReadByte() -ne -1) { exit 91 }; [Console]::Write('closed'); exit 0 }
    'pages' { $bytes = [byte[]]::new(102400); for ($i=0; $i -lt $bytes.Length; $i++) { $bytes[$i] = $i % 251 }; [Console]::OpenStandardOutput().Write($bytes); [Console]::OpenStandardError().Write([byte[]]@(255,0,254)); exit 0 }
    'uncertain' { Identity $args[1]; [IO.File]::AppendAllText($args[2], $args[3] + "`n", [Text.UTF8Encoding]::new($false)); Start-Sleep -Seconds 30; exit 0 }
    'timeout' { Identity $args[1]; Start-Sleep -Seconds 90; [IO.File]::WriteAllText($args[2], 'must not run'); exit 0 }
    'cap' { Identity $args[1]; $bytes = [byte[]]::new(4096); while ($true) { [Console]::OpenStandardOutput().Write($bytes); [Console]::OpenStandardError().Write($bytes) } }
    'hold' { Identity $args[1]; [Console]::WriteLine($args[2]); while ($true) { Start-Sleep -Seconds 1 } }
    default { exit 92 }
}
'@
    $holdIdentity = Join-Path $scratch 'unrelated-process.json'
    $remoteIdentityPaths.Add($holdIdentity)
    $holdToken = 'UNRELATED-' + [guid]::NewGuid().ToString('N')
    $unrelatedPane = (Invoke-WezboxExecCli $cli $cliConfig $clientSocket @('spawn', '--new-window', '--', $shell, '-NoProfile', '-File', $probe, 'hold', $holdIdentity, $holdToken)).Trim()
    Assert-Exec ($unrelatedPane -cmatch '^[0-9]+$') 'Fixture creates a pre-existing unrelated pane with a definite ID'
    $null = Wait-ExecCondition { Test-Path -LiteralPath $holdIdentity } 'unrelated process writes identity'
    $unrelatedIdentity = Get-Content -LiteralPath $holdIdentity -Raw | ConvertFrom-Json
    $null = Wait-ExecCondition { (Invoke-WezboxExecCli $cli $cliConfig $clientSocket @('get-text', '--pane-id', $unrelatedPane)).Contains($holdToken) } 'unrelated pane emits its fresh token'
    $marker = Join-Path $scratch 'fresh-marker.txt'
    $freshToken = [guid]::NewGuid().ToString('N')
    $executionId = [guid]::NewGuid().ToString('N')
    Assert-Exec (-not (Test-Path -LiteralPath $marker)) 'Fresh execution marker does not exist before submission'
    $result = Invoke-ExecFixture @('--json', '--id', $executionId, '--', $shell, '-NoProfile', '-File', $probe, 'marker', $marker, $freshToken) -Dispatch
    Assert-Exec ($result.exitCode -eq 0 -and $result.receipt.state -ceq 'completed' -and $result.receipt.id -ceq $executionId) 'Production dispatcher and runner complete a fresh real command successfully'
    Assert-Exec ([IO.File]::ReadAllText($marker) -ceq ($freshToken + "`n")) 'Fresh marker proves command ran exactly once rather than returning cached terminal text'
    Assert-ExecBytes ([Convert]::FromBase64String($result.receipt.stdout)) ([byte[]]@(0,1,13,10,27,255,65)) 'JSON transports exact binary stdout including NUL, ESC and invalid UTF8'
    Assert-ExecBytes ([Convert]::FromBase64String($result.receipt.stderr)) ([byte[]]@(69,0,254,10)) 'JSON transports exact distinct binary stderr'
    Assert-ExecPaneCleanup $unrelatedPane
    $status = Invoke-ExecFixture @('--json', '--status', $executionId)
    Assert-Exec ($status.exitCode -eq 0 -and $status.receipt.state -ceq 'completed' -and $status.receipt.stdout -ceq $result.receipt.stdout -and $status.receipt.stderr -ceq $result.receipt.stderr) 'Status retrieves the original remote receipt and output after pane cleanup'
    Assert-Exec ([IO.File]::ReadAllText($marker) -ceq ($freshToken + "`n")) 'Status never replays the marker command'
    $reused = Invoke-ExecFixture @('--json', '--id', $executionId, '--', $shell, '-NoProfile', '-File', $probe, 'marker', $marker, 'REPLAY-MUST-NOT-HAPPEN')
    Assert-Exec ($reused.receipt.state -ne 'running') 'A reused ID returns a receipt or rejects the conflicting request instead of a fresh run'
    Assert-Exec ([IO.File]::ReadAllText($marker) -ceq ($freshToken + "`n")) 'Conflicting argv under a reused ID never replays a side effect'
    Assert-ExecPaneCleanup $unrelatedPane
    $nonzero = Invoke-ExecFixture @('--json', '--', $shell, '-NoProfile', '-File', $probe, 'nonzero')
    Assert-Exec ($nonzero.exitCode -eq 23 -and $nonzero.receipt.exitCode -eq 23 -and $nonzero.receipt.state -ceq 'completed') 'Nonzero native exit status is not confused with transport failure'
    Assert-ExecBytes ([Convert]::FromBase64String($nonzero.receipt.stdout)) ([byte[]]@(110,111,10)) 'Nonzero command preserves stdout bytes'
    Assert-ExecBytes ([Convert]::FromBase64String($nonzero.receipt.stderr)) ([byte[]]@(101,114,114)) 'Nonzero command preserves stderr bytes'
    $roundtripArgs = @('space here', 'quote"inside', '雪☃café', '', 'trailing\', 'two\\"quotes', '--json', "literal;`$()&|")
    $argumentsResult = Invoke-ExecFixture (@('--json', '--', $shell, '-NoProfile', '-File', $probe, 'argv') + $roundtripArgs) -Dispatch
    $receivedArgs = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($argumentsResult.receipt.stdout)) | ConvertFrom-Json
    Assert-Exec ($argumentsResult.exitCode -eq 0 -and (ConvertTo-Json -InputObject @($receivedArgs) -Compress) -ceq (ConvertTo-Json -InputObject $roundtripArgs -Compress)) 'Subprocess dispatcher, bootstrap and remote process preserve exact argv including empty/Unicode/quotes'
    $multipage = Invoke-ExecFixture @('--json', '--', $shell, '-NoProfile', '-File', $probe, 'pages')
    $expectedLarge = [byte[]]::new(102400)
    for ($i = 0; $i -lt $expectedLarge.Length; $i++) { $expectedLarge[$i] = $i % 251 }
    Assert-Exec ($multipage.exitCode -eq 0 -and $multipage.receipt.state -ceq 'completed') "A 100KiB result completes the real multi-page delivery and ACK protocol (exit $($multipage.exitCode), receipt $($multipage.receipt | ConvertTo-Json -Compress), diagnostics $([Text.Encoding]::UTF8.GetString($multipage.stderr)))"
    Assert-ExecBytes ([Convert]::FromBase64String($multipage.receipt.stdout)) $expectedLarge 'Multi-page result reconstructs all 102400 arbitrary bytes exactly'
    Assert-ExecBytes ([Convert]::FromBase64String($multipage.receipt.stderr)) ([byte[]]@(255,0,254)) 'Multi-page result preserves independent binary stderr'
    Assert-ExecPaneCleanup $unrelatedPane
    if ($TakeoverSmoke) {
        if (-not $SingleInteractiveClient) { throw '-TakeoverSmoke requires -SingleInteractiveClient.' }
        Assert-Exec ($interactiveOwner.State -eq 'Ready' -and $interactiveOwner.EnsureConnected($false)) 'Headless smoke preserves original interactive owner'
        Watch-ExecGui
        Assert-Exec ($script:freshGui.Count -eq 0) "Owned headless smoke starts no fresh GUI process (observed: $($script:freshGui | ConvertTo-Json -Compress); baseline: $($guiBaseline | ConvertTo-Json -Compress))"
        Write-Host "PASS: $script:execChecks headless ownership smoke checks including exact 100KiB delivery and active interactive owner"
        return
    }
    $workingDirectory = Join-Path $scratch 'cwd space 雪'
    Protect-WezboxDirectory $workingDirectory
    $cwdResult = Invoke-ExecFixture @('--json', '--cwd', $workingDirectory, '--', $shell, '-NoProfile', '-File', $probe, 'cwd')
    Assert-Exec ($cwdResult.exitCode -eq 0 -and [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($cwdResult.receipt.stdout)) -ieq $workingDirectory) 'Remote working directory is exact and not a shell interpolation'
    $stdinResult = Invoke-ExecFixture @('--json', '--', $shell, '-NoProfile', '-File', $probe, 'stdin')
    Assert-Exec ($stdinResult.exitCode -eq 0 -and [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($stdinResult.receipt.stdout)) -ceq 'closed') 'Remote stdin is immediately closed rather than inherited or hanging'
    $timeoutIdentity = Join-Path $scratch 'timeout-process.json'
    $remoteIdentityPaths.Add($timeoutIdentity)
    $lateMarker = Join-Path $scratch 'after-timeout.txt'
    $timeoutResult = Invoke-ExecFixture @('--json', '--timeout-seconds', '2', '--', $shell, '-NoProfile', '-File', $probe, 'timeout', $timeoutIdentity, $lateMarker)
    Assert-Exec ($timeoutResult.exitCode -eq 124 -and $timeoutResult.receipt.state -ceq 'timedOut') 'Remote deadline has explicit timedOut state and exit 124'
    Assert-ExecRemoteStopped $timeoutIdentity
    Assert-Exec (-not (Test-Path -LiteralPath $lateMarker)) 'Timed-out process cannot continue to its delayed side effect'
    $capIdentity = Join-Path $scratch 'cap-process.json'
    $remoteIdentityPaths.Add($capIdentity)
    $capResult = Invoke-ExecFixture @('--json', '--max-output-bytes', '1024', '--', $shell, '-NoProfile', '-File', $probe, 'cap', $capIdentity)
    Assert-Exec ($capResult.exitCode -eq 126 -and $capResult.receipt.state -ceq 'outputLimit') 'Combined output overflow has explicit outputLimit state and exit 126'
    $capturedBytes = ([Convert]::FromBase64String($capResult.receipt.stdout)).Length + ([Convert]::FromBase64String($capResult.receipt.stderr)).Length
    Assert-Exec ($capturedBytes -le 1024) 'Combined captured stdout/stderr never exceeds requested cap'
    Assert-ExecRemoteStopped $capIdentity
    Assert-ExecPaneCleanup $unrelatedPane
    $raw = Invoke-ExecFixture @('--', $shell, '-NoProfile', '-File', $probe, 'nonzero') -Raw
    Assert-Exec ($raw.exitCode -eq 23) 'Non-JSON production launcher propagates native nonzero status'
    Assert-ExecBytes $raw.stdout ([byte[]]@(110,111,10)) 'Non-JSON stdout is an exact raw byte stream without formatting'
    $errorBytes = [Text.Encoding]::UTF8.GetString($raw.stderr)
    Assert-Exec ($errorBytes.EndsWith('err', [StringComparison]::Ordinal)) 'Non-JSON stderr retains command bytes after documented launcher diagnostics'
    $uncertainId = [guid]::NewGuid().ToString('N')
    $uncertainIdentity = Join-Path $scratch 'uncertain-process.json'
    $remoteIdentityPaths.Add($uncertainIdentity)
    $uncertainMarker = Join-Path $scratch 'uncertain-marker.txt'
    $uncertainToken = [guid]::NewGuid().ToString('N')
    $uncertain = Invoke-ExecFixture @('--json', '--id', $uncertainId, '--wait-seconds', '3', '--timeout-seconds', '5', '--', $shell, '-NoProfile', '-File', $probe, 'uncertain', $uncertainIdentity, $uncertainMarker, $uncertainToken)
    Assert-Exec ($uncertain.exitCode -eq 125 -and $uncertain.receipt.state -ceq 'unknown') 'Client result deadline reports unknown after possible submission, never automatic replay'
    Assert-Exec (Test-Path -LiteralPath $uncertainMarker) 'Uncertain outcome includes a command that demonstrably ran a fresh side effect'
    Assert-Exec ([IO.File]::ReadAllText($uncertainMarker) -ceq ($uncertainToken + "`n")) 'Uncertain command ran its marker exactly once'
    $uncertainStatus = Invoke-ExecFixture @('--json', '--status', $uncertainId)
    Assert-Exec ($uncertainStatus.receipt.state -in @('unknown', 'running', 'completed', 'timedOut', 'failed')) 'Status reconciles an uncertain ID without asserting the command never ran'
    Assert-Exec ([IO.File]::ReadAllText($uncertainMarker) -ceq ($uncertainToken + "`n")) 'Status of uncertain ID never replays the executed side effect'
    $uncertainReuse = Invoke-ExecFixture @('--json', '--id', $uncertainId, '--', $shell, '-NoProfile', '-File', $probe, 'marker', $uncertainMarker, 'UNCERTAIN-REPLAY-MUST-NOT-HAPPEN')
    Assert-Exec ([IO.File]::ReadAllText($uncertainMarker) -ceq ($uncertainToken + "`n")) 'Reusing an uncertain ID with new argv cannot replay a side effect'
    Assert-ExecRemoteStopped $uncertainIdentity
    $unknown = Invoke-ExecFixture @('--json', '--status', [guid]::NewGuid().ToString('N'))
    Assert-Exec ($unknown.receipt.state -ceq 'unknown' -and $unknown.exitCode -eq 125) 'Missing receipt is unknown rather than proof the command never ran'
    # On a lost client, workspace-verified cleanup is best effort. The runner's
    # bounded delivery watchdog must still release its pane without replay.
    Assert-ExecPaneCleanup $unrelatedPane -Seconds 45
    $panes = @(Get-ExecFixturePanes)
    Assert-Exec ($panes.Count -eq 1 -and [string]$panes[0].pane_id -ceq $unrelatedPane) 'Existing unrelated pane retains its original pane ID throughout exec/status/failures'
    $screen = Invoke-WezboxExecCli $cli $cliConfig $clientSocket @('get-text', '--pane-id', $unrelatedPane)
    Assert-Exec ($screen.Contains($holdToken)) 'Existing unrelated pane retains its fresh original terminal output'
    $unrelatedProcess = Get-Process -Id $unrelatedIdentity.pid -ErrorAction Stop
    try {
        Assert-Exec ($unrelatedProcess.StartTime.ToUniversalTime().Ticks -eq $unrelatedIdentity.ticks -and $unrelatedProcess.Path -ieq $unrelatedIdentity.executable -and -not $unrelatedProcess.HasExited) 'Existing unrelated command keeps its PID/start-time/executable identity and remains alive'
    }
    finally { $unrelatedProcess.Dispose() }
    Assert-Exec ($endpoint.Accepted -gt 3 -and $endpoint.Errors.IsEmpty) 'Independent production CLI invocations repeatedly authenticate through fixture mTLS'
    # The optional mode uses the real production session, token-stdin connector,
    # transport, runner and cleanup. ONLY the copied runtime's credential provider
    # is replaced; no live phone/broker/account/owner-login claim is made.
    $kettlebridgeDirectory = Join-Path $profileDirectory 'kettlebridge'
    Protect-WezboxDirectory "$kettlebridgeDirectory/certs"
    $kettlebridgeProfile = @{
        schema = 1; role = 'laptop'; authMode = 'kettlebridge'; name = 'Fixture'; target = 'Fixture'
        broker = 'https://fixture.invalid'; weztermVersion = $dependency.wezterm.version; weztermDirectory = $binaries
        devtunnel = $fakeTunnel; pwsh = $shell; tunnelId = 'unchanged-source'; port = 0
    }
    Save-WezboxJson "$kettlebridgeDirectory/profile.json" $kettlebridgeProfile
    foreach ($name in @('ca.pem', 'client.pem', 'client-key.pem')) { Copy-Item -LiteralPath "$certificates/$name" -Destination "$kettlebridgeDirectory/certs/$name" }
    $originalKettlebridge = @{}
    foreach ($path in @("$kettlebridgeDirectory/profile.json", "$kettlebridgeDirectory/certs/ca.pem", "$kettlebridgeDirectory/certs/client.pem", "$kettlebridgeDirectory/certs/client-key.pem")) {
        $originalKettlebridge[$path] = (Get-FileHash -LiteralPath $path).Hash
    }
    $fakeProvider = @'
function Get-WezboxKettlebridgeCredential {
    param($Session)
    foreach ($file in @('ca.pem', 'client.pem', 'client-key.pem')) {
        Copy-Item -LiteralPath (Join-Path $env:WEZBOX_EXEC_FIXTURE_CERTIFICATES $file) -Destination (Join-Path $Session.directory "certs/$file") -Force
    }
    $Session.profile.tunnelId = 'fixture'
    $Session.profile.port = 9879
    Save-WezboxJson $Session.profilePath $Session.profile
    return @{ token = 'test-only-credential-☃'; expiresAt = [DateTimeOffset]::UtcNow.AddHours(1).ToString('o') }
}
'@
    [IO.File]::AppendAllText((Join-Path $root 'lib/Kettlebridge.psm1'), "`n$fakeProvider`n", [Text.UTF8Encoding]::new($false))
    $kettlebridgeMarker = Join-Path $scratch 'kettlebridge-marker.txt'
    $kettlebridgeToken = [guid]::NewGuid().ToString('N')
    $optional = Invoke-ExecFixture @('--json', '--kettlebridge', '--', $shell, '-NoProfile', '-File', $probe, 'marker', $kettlebridgeMarker, $kettlebridgeToken) -Environment @{
        WEZBOX_TEST_LOGGED_OUT = '1'; WEZBOX_EXEC_FIXTURE_CERTIFICATES = $certificates
    }
    Assert-Exec ($optional.exitCode -eq 0 -and $optional.receipt.state -ceq 'completed') 'Kettlebridge fake-provider exec works through genuine token-stdin seam while legacy owner login is unavailable'
    Assert-Exec ([IO.File]::ReadAllText($kettlebridgeMarker) -ceq ($kettlebridgeToken + "`n")) 'Kettlebridge optional path executes its own fresh marker'
    foreach ($path in $originalKettlebridge.Keys) {
        Assert-Exec ((Get-FileHash -LiteralPath $path).Hash -ceq $originalKettlebridge[$path]) 'Optional exec never overwrites an existing connector profile or certificate'
    }
    Assert-ExecPaneCleanup $unrelatedPane
    $otherCertificates = Join-Path $scratch 'other-certs'
    New-WezboxCertificates $otherCertificates $username
    Assert-ExecThrows {
        $wrongCa = $null
        try { $wrongCa = [WezboxExecTransport]::new((Join-Path $scratch 'bad-ca.sock'), $endpoint.Port, "$otherCertificates/ca.pem", "$certificates/client.pem", "$certificates/client-key.pem") }
        finally { if ($wrongCa) { $wrongCa.Dispose() } }
    } 'Transport rejects client material not signed by its configured private CA'
    Assert-ExecThrows {
        $wrongKey = $null
        try { $wrongKey = [WezboxExecTransport]::new((Join-Path $scratch 'bad-key.sock'), $endpoint.Port, "$certificates/ca.pem", "$certificates/client.pem", "$otherCertificates/client-key.pem") }
        finally { if ($wrongKey) { $wrongKey.Dispose() } }
    } 'Transport refuses a mismatched client private key'
    $untrustedEndpoint = $null; $untrustedTransport = $null
    try {
        $untrustedEndpoint = [WezboxExecTestTlsEndpoint]::new($muxSocket, $otherCertificates, $username)
        $untrustedTransport = [WezboxExecTransport]::new((Join-Path $scratch 'bad-server.sock'), $untrustedEndpoint.Port, "$certificates/ca.pem", "$certificates/client.pem", "$certificates/client-key.pem")
        Assert-ExecThrows { $untrustedTransport.Probe() } 'Production TLS probe rejects a server from an unrelated private CA'
    }
    finally { if ($untrustedTransport) { $untrustedTransport.Dispose() }; if ($untrustedEndpoint) { $untrustedEndpoint.Dispose() } }
    $caCertificate = $null; $caKey = $null; $wrongHostKey = $null; $wrongHostCertificate = $null
    $wrongHostEndpoint = $null; $wrongHostTransport = $null
    try {
        $caCertificate = [Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPemFile("$certificates/ca.pem", "$certificates/ca-key.pem")
        $wrongHostKey = [Security.Cryptography.RSA]::Create(2048)
        $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=not-localhost.invalid', $wrongHostKey, [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $san = [Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new(); $san.AddDnsName('not-localhost.invalid'); $request.CertificateExtensions.Add($san.Build())
        $eku = [Security.Cryptography.OidCollection]::new(); $null = $eku.Add([Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.1'))
        $request.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($eku, $true))
        $serial = [Security.Cryptography.RandomNumberGenerator]::GetBytes(16); $serial[0] = 1
        $wrongHostCertificate = $request.Create($caCertificate, [DateTimeOffset]::UtcNow.AddMinutes(-1), [DateTimeOffset]::UtcNow.AddDays(1), $serial)
        Write-WezboxText "$certificates/wrong-host.pem" $wrongHostCertificate.ExportCertificatePem()
        Write-WezboxText "$certificates/wrong-host-key.pem" $wrongHostKey.ExportPkcs8PrivateKeyPem()
        $wrongHostEndpoint = [WezboxExecTestTlsEndpoint]::new($muxSocket, $certificates, $username, 'wrong-host')
        $wrongHostTransport = [WezboxExecTransport]::new((Join-Path $scratch 'wrong-host.sock'), $wrongHostEndpoint.Port, "$certificates/ca.pem", "$certificates/client.pem", "$certificates/client-key.pem")
        Assert-ExecThrows { $wrongHostTransport.Probe() } 'Production TLS probe rejects a CA-trusted server with the wrong hostname'
    }
    finally {
        if ($wrongHostTransport) { $wrongHostTransport.Dispose() }; if ($wrongHostEndpoint) { $wrongHostEndpoint.Dispose() }
        foreach ($certificateObject in @($wrongHostCertificate, $wrongHostKey, $caCertificate)) { if ($certificateObject) { $certificateObject.Dispose() } }
    }
    $records = @(Get-ChildItem -LiteralPath "$root/exec" -Filter '*.json')
    Assert-Exec ($records.Count -ge 10) 'Production client persists per-attempt local execution receipts'
    foreach ($recordFile in $records) {
        $record = Get-Content -LiteralPath $recordFile.FullName -Raw | ConvertFrom-Json
        Assert-Exec ($record.profile -ceq 'Fixture' -and $record.id -cmatch '^[a-f0-9]{32}$' -and $record.state -notin @('submitting', 'submitted')) 'Local receipts have stable ID/profile and a resolved or explicit uncertain outcome'
    }
    if ($SingleInteractiveClient) {
        Assert-Exec ($interactiveOwner.State -eq 'Ready') 'Headless commands preserve existing interactive ownership'
        Assert-Exec ($interactiveOwner.EnsureConnected($false)) 'Original GUI owner still resumes after all headless invocations'
    }
    Watch-ExecGui
    if ($eventMonitor) {
        Assert-Exec (@(Get-Event -SourceIdentifier $eventId -ErrorAction SilentlyContinue).Count -eq 0) 'OS process-start observer recorded no fresh WezTerm GUI starts'
    }
    Assert-Exec ($script:freshGui.Count -eq 0) "No fresh WezTerm GUI PID/start-time pair was observed during real fixture execution (observed: $($script:freshGui | ConvertTo-Json -Compress))"
    Write-Host "PASS: $script:execChecks exec checks including real pinned Windows CLI/mux, fixture mTLS, production tunnel/dispatcher/runner; no native Windows TLS listener or live service used"
}
catch {
    # Preserve the primary assertion when a later owned-file cleanup also fails.
    Write-Host "Headless fixture failure: $($_.Exception.Message)"
    throw
}
finally {
    if (Get-Variable oldTarget -ErrorAction SilentlyContinue) { $env:WEZBOX_TEST_TARGET = $oldTarget; $env:WEZBOX_TEST_LOGGED_OUT = $oldLoggedOut }
    # The unrelated pane belongs to this suite but must survive every tested
    # invocation. Close it only during final fixture teardown.
    if ($transport -and $unrelatedPane) {
        try { $null = Invoke-WezboxExecCli $cli $cliConfig $clientSocket @('kill-pane', '--pane-id', $unrelatedPane) }
        catch { }
    }
    foreach ($identityPath in $remoteIdentityPaths) { Stop-ExecRemoteIdentity $identityPath }
    if ($transport) { $transport.Dispose() }
    if ($inspectionOwnership) { $inspectionOwnership.Dispose() }
    if ($interactiveOwner) { $interactiveOwner.Dispose() }
    if ($ownershipGateway) { $ownershipGateway.Dispose() }
    # Stop ONLY processes this suite started, after checking PID, creation ticks,
    # and executable. Stopping the owned mux closes its own unrelated test pane.
    for ($i = $script:execOwned.Count - 1; $i -ge 0; $i--) {
        $entry = $script:execOwned[$i]
        try { Stop-ExecOwned $entry }
        finally {
            if ($entry.outTask) { $null = $entry.outTask.Wait(5000); $null = $entry.errTask.Wait(5000) }
            $entry.process.Dispose()
            if ($entry.stdout) { $entry.stdout.Dispose(); $entry.stderr.Dispose() }
        }
    }
    if ($endpoint) { $endpoint.Dispose() }
    if ($eventMonitor) { Unregister-Event -SourceIdentifier $eventId -ErrorAction SilentlyContinue }
    Get-Event -SourceIdentifier $eventId -ErrorAction SilentlyContinue | Remove-Event -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $scratch) {
        for ($attempt = 0; $attempt -lt 50; $attempt++) {
            try { Remove-Item -LiteralPath $scratch -Recurse -Force; break }
            catch { if ($attempt -eq 49) { throw }; Start-Sleep -Milliseconds 100 }
        }
    }
}
exit 0
