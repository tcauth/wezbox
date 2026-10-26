[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Name,
    [Parameter(Position = 1)][string]$Connection,
    [ValidateSet('Connect', 'Mux', 'Health')][string]$Mode = 'Connect',
    [string]$ProfilePath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\Wezbox.psm1" -Force -DisableNameChecking
$root = Split-Path $PSScriptRoot -Parent
if ($Mode -eq 'Connect') {
    if ($Name -eq 'list') {
        Get-ChildItem "$root\profiles" -Filter profile.json -Recurse |
            ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json } |
            Select-Object name, role, tunnelId
        return
    }
    $stop = $Name -eq 'stop'
    if ($stop) { $Name = $Connection }
    Assert-WezboxName $Name
    $ProfilePath = "$root\profiles\$Name\profile.json"
}
$profile = Get-Content -LiteralPath $ProfilePath -Raw | ConvertFrom-Json
$directory = Split-Path $ProfilePath -Parent
if ($Mode -eq 'Mux') {
    if ($profile.role -ne 'host') { throw 'This is not a host profile.' }
    Add-Type -Path "$PSScriptRoot\ProcessJob.cs"
    [WezboxProcessJob]::Attach()
    $env:USER = $profile.username
    & "$($profile.weztermDirectory)\wezterm-mux-server.exe" --config-file $profile.config >> "$directory\mux.log" 2>&1
    exit $LASTEXITCODE
}
if ($Mode -eq 'Health') {
    if ($profile.role -ne 'host') { throw 'This is not a host profile.' }
    # Never restart a live mux: recovering transport must not kill shells.
    if (-not (Test-WezboxPort $profile.port)) {
        Start-ScheduledTask -TaskName "$($profile.taskPrefix)-Mux"
        return
    }
    $failureFile = "$directory\health-failures.txt"
    try {
        $tunnel = (Invoke-WezboxNative $profile.devtunnel @('show', $profile.tunnelId, '--json') | ConvertFrom-Json).tunnel
        if ($tunnel.hostConnections -gt 0) {
            Write-WezboxText $failureFile '0'
            return
        }
        $failures = if (Test-Path $failureFile) { [int][IO.File]::ReadAllText($failureFile) } else { 0 }
        Write-WezboxText $failureFile "$($failures + 1)"
        if ($failures -ge 1) {
            Stop-ScheduledTask -TaskName "$($profile.taskPrefix)-Tunnel"
            Start-ScheduledTask -TaskName "$($profile.taskPrefix)-Tunnel"
            Write-WezboxText $failureFile '0'
        }
    }
    catch {
        Write-WezboxText $failureFile '0'
        Add-Content "$directory\health.log" "$([DateTimeOffset]::Now.ToString('o')) $($_.Exception.Message)"
        throw
    }
    return
}
if ($profile.role -ne 'laptop') { throw 'Run this connection from a laptop profile.' }
$pidFile = "$directory\connector.json"
if ($stop) {
    if (-not (Test-Path $pidFile)) { return }
    $saved = Get-Content $pidFile -Raw | ConvertFrom-Json
    $process = Get-Process -Id $saved.pid -ErrorAction SilentlyContinue
    if ($process -and $process.StartTime.ToUniversalTime().Ticks -eq $saved.started) {
        Stop-Process -Id $saved.pid
    }
    return
}
Assert-WezboxTunnelLogin $profile.devtunnel
$mutex = [Threading.Mutex]::new($false, "Local\$(Get-WezboxTaskPrefix $root $Name)-Connect")
$locked = $false
$client = $null
try {
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { throw "Connection '$Name' is already running. Use 'wezbox stop $Name' before reconnecting." }
    Add-Type -Path "$PSScriptRoot\ProcessJob.cs"
    [WezboxProcessJob]::Attach()
    Save-WezboxJson $pidFile @{ pid = $PID; started = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks }
    $stdout = "$directory\connect.stdout.log"
    $stderr = "$directory\connect.stderr.log"
    $client = Start-Process $profile.devtunnel -ArgumentList @('connect', $profile.tunnelId) `
        -NoNewWindow -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    $port = 0
    for ($attempt = 0; $attempt -lt 120; $attempt++) {
        if ($client.HasExited) {
            throw "Dev Tunnel exited ($($client.ExitCode)): $(Read-WezboxSharedText $stderr)"
        }
        if (Test-Path $stdout) {
            $port = Get-WezboxForwardedPort (Read-WezboxSharedText $stdout) $profile.port
            if ($port -and (Test-WezboxPort $port)) { break }
        }
        Start-Sleep -Milliseconds 500
    }
    if (-not $port -or -not (Test-WezboxPort $port)) { throw "Tunnel was not ready after 60 seconds. See $stdout and $stderr" }
    Write-WezboxClientConfig $profile.config "$directory\certs" $Name $port
    Write-Host "Opening $Name. Keep this helper running; Ctrl+C disconnects without stopping the remote shell."
    & "$($profile.weztermDirectory)\wezterm-gui.exe" --config-file $profile.config connect --class "wezbox-$Name" $Name
    if ($LASTEXITCODE -ne 0) { throw "WezTerm exited with code $LASTEXITCODE." }
}
finally {
    if ($client) {
        if (-not $client.HasExited) { Stop-Process -Id $client.Id -ErrorAction SilentlyContinue }
        $client.Dispose()
    }
    if ($locked) {
        if (Test-Path $pidFile) { Remove-Item -LiteralPath $pidFile }
        $mutex.ReleaseMutex()
    }
    $mutex.Dispose()
}
