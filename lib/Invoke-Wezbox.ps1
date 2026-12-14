[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Name,
    [Parameter(Position = 1)][string]$Connection,
    [ValidateSet('Connect', 'Mux', 'Health', 'ConnectionStatus')][string]$Mode = 'Connect',
    [string]$ProfilePath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\Wezbox.psm1" -Force -DisableNameChecking
$root = Split-Path $PSScriptRoot -Parent
$stop = $false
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
if ($Mode -eq 'ConnectionStatus') {
    if ($profile.role -ne 'laptop') { throw 'This is not a laptop profile.' }
    $socketName = [IO.Path]::GetFileName($env:WEZTERM_UNIX_SOCKET)
    if ($socketName -notmatch '^gui-sock-(\d+)$') { throw 'Missing WezTerm GUI socket identity.' }
    $guiId = [int]$Matches[1]
    Write-Host "$($profile.name) connection status"
    Write-Host 'This local tab keeps the window open while disconnected. Activate the window to reconnect.'
    # Identity is published once. Focus belongs to WezTerm's window event,
    # not a twice-per-second PowerShell heartbeat and JSON replacement.
    Save-WezboxJson "$directory\presence.json" @{
        socket = $env:WEZTERM_UNIX_SOCKET
        pid = $PID
        started = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
    }
    $guiProcess = Get-Process -Id $guiId -ErrorAction Stop
    try { $guiProcess.WaitForExit() }
    finally { $guiProcess.Dispose() }
    return
}
if ($Mode -eq 'Mux') {
    if ($profile.role -ne 'host') { throw 'This is not a host profile.' }
    Add-Type -Path "$PSScriptRoot\ProcessJob.cs"
    [WezboxProcessJob]::Attach()
    $env:USER = $profile.username
    $mux = Start-Process "$($profile.weztermDirectory)\wezterm-mux-server.exe" `
        -ArgumentList @('--config-file', "`"$($profile.config)`"") -NoNewWindow -PassThru `
        -RedirectStandardOutput "$directory\mux.stdout.log" -RedirectStandardError "$directory\mux.log"
    try {
        [WezboxProcessJob]::Include($mux)
        $mux.WaitForExit()
        exit $mux.ExitCode
    }
    finally { $mux.Dispose() }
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
$gui = $null
$forwarder = $null
$events = $null
try {
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { throw "Connection '$Name' is already running. Use 'wezbox stop $Name' before reconnecting." }
    Add-Type -Path "$PSScriptRoot\ProcessJob.cs"
    Add-Type -Path "$PSScriptRoot\Connection.cs"
    Add-Type -Path "$PSScriptRoot\ClientEvents.cs"
    [WezboxProcessJob]::Attach()
    $events = [WezboxClientEvents]::new($directory)
    Save-WezboxJson $pidFile @{ pid = $PID; started = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks }
    $tunnel = Start-WezboxClientTunnel $profile $directory
    $client = $tunnel.process
    $forwarder = [WezboxConnection]::new($tunnel.port)
    $presenceFile = "$directory\presence.json"
    $requestFile = "$directory\reconnect.json"
    $resultFile = "$directory\reconnect-result.json"
    Save-WezboxJson $presenceFile @{}
    Save-WezboxJson $requestFile @{ request = 0; restart = $false }
    Save-WezboxJson $resultFile @{ request = 0; ok = $true; restarted = $false }
    # WezTerm 20240203 watches the config's entire parent directory. Keeping
    # logs/IPC beside it reloads Lua on every heartbeat/tunnel log write.
    $configDirectory = Join-Path $directory 'gui'
    [IO.Directory]::CreateDirectory($configDirectory) | Out-Null
    $profile.config = Join-Path $configDirectory 'wezterm.lua'
    Save-WezboxJson $ProfilePath $profile
    Write-WezboxClientConfig $profile.config "$directory\certs" $Name $forwarder.Port `
        -PowerShell $profile.pwsh -ProfilePath $ProfilePath
    Write-Host "Opening $Name. Keep this helper running; Ctrl+C disconnects without stopping the remote shell."
    $info = [Diagnostics.ProcessStartInfo]::new("$($profile.weztermDirectory)\wezterm-gui.exe")
    $info.UseShellExecute = $false
    foreach ($argument in @('--config-file', $profile.config, 'start', '--always-new-process',
            '--no-auto-connect', '--class', "wezbox-$Name")) { $info.ArgumentList.Add($argument) }
    $gui = [Diagnostics.Process]::Start($info)
    [WezboxProcessJob]::Include($gui)
    $events.ObserveGui($gui)
    $events.ObserveTunnel($client)
    $lastRequest = 0
    $statusId = 0
    $pendingResult = $null
    while (-not $gui.HasExited) {
        $presence = Read-WezboxClientState $presenceFile
        if ($presence -and $presence.PSObject.Properties['pid'] -and $presence.pid -ne $statusId) {
            $status = Get-Process -Id $presence.pid -ErrorAction SilentlyContinue
            if ($status -and $status.StartTime.ToUniversalTime().Ticks -eq $presence.started) {
                [WezboxProcessJob]::Include($status)
                $statusId = $status.Id
            }
            if ($status) { $status.Dispose() }
        }
        if ($client -and $client.HasExited) { $forwarder.SetTarget(0, $true) }
        $request = Read-WezboxClientState $requestFile
        if ($request -and $null -eq $pendingResult) {
            if ($request.request -gt $lastRequest) {
                $lastRequest = $request.request
                # Foreground is checked on demand, not read from a heartbeat
                # that can be stale during GUI stalls or filesystem contention.
                if (-not [WezboxConnection]::IsForeground($gui.Id)) {
                    $pendingResult = @{ request = $lastRequest; inactive = $true; ok = $false }
                }
                else {
                    try {
                        $port = if ($client -and -not $client.HasExited) {
                            Get-WezboxForwardedPort (Read-WezboxSharedText "$directory\connect.stdout.log") $profile.port
                        } else { 0 }
                        $restarted = $request.restart -or -not $port -or -not (Test-WezboxPort $port)
                        if ($restarted) {
                            if ($client) {
                                $events.ObserveTunnel($null)
                                if (-not $client.HasExited) { Stop-Process -Id $client.Id }
                                $client.Dispose()
                                $client = $null
                            }
                            $forwarder.SetTarget(0, $true)
                            $tunnel = Start-WezboxClientTunnel $profile $directory
                            $client = $tunnel.process
                            $events.ObserveTunnel($client)
                            $port = $tunnel.port
                        }
                        $forwarder.SetTarget($port, $restarted)
                        $pendingResult = @{ request = $lastRequest; ok = $true; restarted = $restarted }
                    }
                    catch {
                        $pendingResult = @{ request = $lastRequest; ok = $false; error = $_.Exception.Message }
                        Write-Warning "Reconnect failed; the window stays open: $($_.Exception.Message)"
                    }
                }
            }
        }
        if ($null -ne $pendingResult) {
            try {
                Save-WezboxJson $resultFile $pendingResult
                $pendingResult = $null
                # A newer request may have arrived while publication was
                # blocked. Drain it before returning to the native event wait.
                continue
            }
            catch [IO.IOException], [UnauthorizedAccessException] {
                Write-Warning "Could not publish reconnect result; keeping the window open and retrying: $($_.Exception.Message)"
            }
        }
        # Only a failed atomic result publication needs a timed retry. Normal
        # operation sleeps in C# until an IPC file changes or an owned child exits.
        if (-not $gui.HasExited) {
            $events.Wait($(if ($null -ne $pendingResult) { 1000 } else { -1 }))
        }
    }
}
finally {
    if ($events) { $events.Dispose() }
    if ($forwarder) { $forwarder.Dispose() }
    if ($gui) {
        if (-not $gui.HasExited) { Stop-Process -Id $gui.Id -ErrorAction SilentlyContinue }
        $gui.Dispose()
    }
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
