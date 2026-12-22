[CmdletBinding()]
param([string]$SourceRoot = (Split-Path $PSScriptRoot -Parent))
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -Path "$SourceRoot\lib\Connection.cs"
Add-Type -Path "$PSScriptRoot\ConnectionFixture.cs"
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('wezbox-diagnostics-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($scratch) | Out-Null
$checks = 0
function Assert([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:checks++
}
function Read-Diagnostics {
    $stream = [IO.File]::Open("$scratch\recovery.jsonl", 'Open', 'Read', ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
    $reader = [IO.StreamReader]::new($stream)
    try { return $reader.ReadToEnd() } finally { $reader.Dispose() }
}
function Wait-Diagnostic([string]$Pattern) {
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds(5)
    do {
        if ((Test-Path "$scratch\recovery.jsonl") -and (Read-Diagnostics).Contains($Pattern)) { return }
        Start-Sleep -Milliseconds 25
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    throw "Missing diagnostic: $Pattern; observed=$((Read-Diagnostics))"
}
$environment = $observer = $echo = $forwarder = $client = $null
try {
    [WezboxDiagnostics]::Configure("$scratch\recovery.jsonl")
    $environment = [WezboxEnvironment]::new()
    $flags = [Reflection.BindingFlags]'Instance,NonPublic'
    $power = $environment.GetType().GetMethod('OnPower', $flags)
    $null = $power.Invoke($environment, @([IntPtr]::Zero, [uint32]4, [IntPtr]::Zero))
    Assert (-not $environment.CanRecover) 'Suspend event prevents recovery'
    $null = $power.Invoke($environment, @([IntPtr]::Zero, [uint32]18, [IntPtr]::Zero))
    Assert (-not $environment.CanRecover) 'Resume event applies network grace'
    Start-Sleep -Milliseconds 5100
    Assert ($environment.CanRecover -eq [Net.NetworkInformation.NetworkInterface]::GetIsNetworkAvailable()) 'Recovery allowed after grace iff networking available'
    $environment.Dispose(); $environment = $null

    [IO.File]::WriteAllText("$scratch\provider.log", '')
    $observer = [WezboxTunnelLogObserver]::new("$scratch\provider.log")
    [IO.File]::AppendAllText("$scratch\provider.log", "not-for-diagnostics PRIVATE-TEST-TEXT`nConnection to client tunnel relay closed. Connection lost.`n")
    $observer.ReadChanges()
    Wait-Diagnostic 'connection-lost'
    [IO.File]::AppendAllText("$scratch\provider.log", 'Connection to client tunnel relay res')
    $observer.ReadChanges()
    [IO.File]::AppendAllText("$scratch\provider.log", "tored.`n")
    $observer.ReadChanges()
    Wait-Diagnostic 'restored'
    $observer.Dispose(); $observer = $null
    $text = (Read-Diagnostics)
    Assert (-not $text.Contains('PRIVATE-TEST-TEXT')) 'Observer records markers only, never raw provider text'
    $rows = @($text -split "`n" | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
    Assert (@($rows | Where-Object reason -eq 'restored').Count -eq 1) 'Partial lines and duplicate watcher notifications do not duplicate events'

    $echo = [WezboxTestEcho]::new()
    $forwarder = [WezboxConnection]::new($echo.Port)
    $client = [Net.Sockets.TcpClient]::new('127.0.0.1', $forwarder.Port)
    $client.ReceiveTimeout = 5000
    $stream = $client.GetStream(); $stream.WriteByte(42)
    Assert ($stream.ReadByte() -eq 42) 'Diagnostic forwarder preserves stream bytes'
    $client.Client.Shutdown([Net.Sockets.SocketShutdown]::Send)
    Wait-Diagnostic 'client-eof'
    $client.Dispose(); $client = $null
    $client = [Net.Sockets.TcpClient]::new('127.0.0.1', $forwarder.Port)
    $client.ReceiveTimeout = 5000
    $stream = $client.GetStream(); $stream.WriteByte(43)
    Assert ($stream.ReadByte() -eq 43) 'Second diagnostic stream established'
    $forwarder.SetTarget(0, $true)
    Wait-Diagnostic 'local-close-request'
    Assert ($stream.ReadByte() -eq -1) 'Requested local close releases stream'
    $client.Dispose(); $client = $null
    $forwarder.Dispose(); $forwarder = $null
    $echo.Dispose(); $echo = $null

    [IO.File]::WriteAllText("$scratch\recovery.jsonl", ('x' * 1048576))
    [WezboxDiagnostics]::Write('test', 'rotation')
    Assert (Test-Path "$scratch\recovery.jsonl.1") 'Diagnostics rotate at bounded size'
    Assert ((Get-Item "$scratch\recovery.jsonl").Length -lt 1024) 'New diagnostic file remains bounded'
    [WezboxDiagnostics]::Configure("$scratch\missing\no-file.jsonl")
    [WezboxDiagnostics]::Write('test', 'unwritable')
    Assert $true 'Diagnostic write failure does not throw into transport'
    Write-Host "PASS: $checks diagnostic and environment checks"
}
finally {
    if ($client) { $client.Dispose() }
    if ($forwarder) { $forwarder.Dispose() }
    if ($echo) { $echo.Dispose() }
    if ($observer) { $observer.Dispose() }
    if ($environment) { $environment.Dispose() }
    [WezboxDiagnostics]::Configure($null)
    Remove-Item -LiteralPath $scratch -Recurse -Force
}
