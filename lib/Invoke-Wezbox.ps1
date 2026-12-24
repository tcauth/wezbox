[CmdletBinding()]
param(
    [Parameter(Position = 0)][string]$Name,
    [Parameter(Position = 1)][string]$Connection,
    [ValidateSet('Connect', 'Mux', 'Health', 'ConnectionStatus')][string]$Mode = 'Connect',
    [string]$ProfilePath,
    [string]$PipeName,
    [switch]$Kettlebridge,
    [string]$Broker,
    [Parameter(DontShow)][switch]$MacWorker,
    [Parameter(DontShow)][int]$LauncherPid,
    [Parameter(DontShow)][long]$LauncherStarted,
    [Parameter(DontShow)][string]$MacEndpointRoot,
    [Parameter(DontShow)][int]$OwnerPid,
    [Parameter(DontShow)][long]$OwnerStarted,
    [Parameter(ValueFromRemainingArguments)][string[]]$ExtraArguments
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\Wezbox.psm1" -Force -DisableNameChecking
$root = Split-Path $PSScriptRoot -Parent
# PowerShell -File does not bind GNU double-hyphen switches as bool parameters.
$flags = @($ExtraArguments | Where-Object { $null -ne $_ })
if ($Connection -like '--*') { $flags = @($Connection) + $flags; $Connection = $null }
for ($i = 0; $i -lt $flags.Count; $i++) {
    switch -CaseSensitive ($flags[$i]) {
        '--kettlebridge' {
            if ($Kettlebridge) { throw 'Duplicate Kettlebridge flag.' }
            $Kettlebridge = $true
        }
        '--broker' {
            if ($Broker -or ++$i -ge $flags.Count) { throw 'Specify --broker once, followed by its HTTPS origin.' }
            $Broker = $flags[$i]
        }
        default { throw 'Unsupported Wezbox argument.' }
    }
}
if ($Broker -and -not $Kettlebridge) { throw '--broker requires --kettlebridge.' }
if ($Kettlebridge -and $Mode -ne 'Connect') { throw 'Kettlebridge is a client connection mode.' }
if ($Mode -in @('Mux', 'Health')) { Assert-WezboxPlatformCapability Host }
elseif ($Mode -ne 'Connect' -or $Name -ne 'list') { Assert-WezboxPlatformCapability LaptopConnect }
$platform = Get-WezboxPlatform
if ($MacWorker -and (-not $platform.isMacOS -or $Mode -ne 'Connect' -or $Name -in @('list', 'stop'))) {
    throw 'Invalid Mac worker invocation.'
}
if ($platform.isMacOS -and $Mode -eq 'Connect' -and $Name -ne 'list') {
    if (-not $Kettlebridge) { throw 'The experimental macOS client requires --kettlebridge.' }
    if ($Name -ne 'stop') {
        Assert-WezboxName $Name
        if (-not ('WezboxProcessJob' -as [type])) { Add-Type -Path "$PSScriptRoot/ProcessJob.cs" }
        $shell = (Get-Process -Id $PID).Path
        if (-not $MacWorker) {
            $endpointRoot = '/tmp/wezbox-' + [guid]::NewGuid().ToString('N')
            $launcherIdentity = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
            $info = [Diagnostics.ProcessStartInfo]::new($shell)
            $info.UseShellExecute = $false
            $arguments = @('-NoLogo', '-NoProfile', '-File', $PSCommandPath, '-Name', $Name,
                '-Kettlebridge', '-MacWorker', '-LauncherPid', [string]$PID,
                '-LauncherStarted', [string]$launcherIdentity, '-MacEndpointRoot', $endpointRoot)
            if ($Broker) { $arguments += @('-Broker', $Broker) }
            foreach ($argument in $arguments) { $info.ArgumentList.Add($argument) }
            $worker = $null
            $workerStarted = 0L
            try {
                $worker = [Diagnostics.Process]::Start($info)
                $workerStarted = $worker.StartTime.ToUniversalTime().Ticks
                # Bounded waits let PowerShell unwind Ctrl+C and run the stop path.
                while (-not $worker.WaitForExit(250)) { }
                if ($worker.ExitCode -ne 0) { throw "The Mac connector exited with code $($worker.ExitCode)." }
            }
            finally {
                if ($worker) {
                    if (-not $worker.HasExited) {
                        try { [WezboxProcessJob]::RequestMacStop($endpointRoot, $worker.Id, $workerStarted) | Out-Null } catch { }
                        if (-not $worker.WaitForExit(5000) -and [WezboxProcessJob]::IsSameProcess($worker.Id, $workerStarted)) {
                            $worker.Kill()
                            $worker.WaitForExit(5000) | Out-Null
                        }
                    }
                    $worker.Dispose()
                }
            }
            return
        }
        [WezboxProcessJob]::AttachMac($shell, "$PSScriptRoot/MacWatchdog.ps1", $LauncherPid, $LauncherStarted, $MacEndpointRoot)
    }
}
$profile = $null
$stop = $false
if ($Mode -eq 'Connect') {
    if ($Name -eq 'list') {
        $profiles = Join-Path $root 'profiles'
        Get-ChildItem -LiteralPath $profiles -Filter profile.json -Recurse |
            Where-Object {
                $relative = [IO.Path]::GetRelativePath($profiles, $_.FullName).Replace('\', '/')
                ($relative -like '*/kettlebridge/profile.json') -eq [bool]$Kettlebridge
            } |
            ForEach-Object { Get-Content $_.FullName -Raw | ConvertFrom-Json } |
            Select-Object name, role, tunnelId
        return
    }
    $stop = $Name -eq 'stop'
    if ($stop) { $Name = $Connection }
    Assert-WezboxName $Name
    if ($Kettlebridge) {
        if ($platform.isMacOS -and $stop) {
            $ProfilePath = Join-Path $root "profiles/$Name/kettlebridge/profile.json"
            if (-not (Test-Path -LiteralPath $ProfilePath)) { return }
        }
        else {
            Import-Module "$PSScriptRoot/Kettlebridge.psm1" -DisableNameChecking
            $modeProfile = Get-WezboxKettlebridgeProfile $root $Name $Broker
            $profile = $modeProfile.profile
            $ProfilePath = $modeProfile.path
        }
    }
    else { $ProfilePath = "$root\profiles\$Name\profile.json" }
}
if (-not $profile) { $profile = Get-Content -LiteralPath $ProfilePath -Raw | ConvertFrom-Json }
$directory = Split-Path $ProfilePath -Parent
if ($Mode -eq 'ConnectionStatus') {
    if ($profile.role -ne 'laptop') { throw 'This is not a laptop profile.' }
    $socketName = [IO.Path]::GetFileName($env:WEZTERM_UNIX_SOCKET)
    if ($socketName -notmatch '^gui-sock-(\d+)$') { throw 'Missing WezTerm GUI socket identity.' }
    $guiId = [int]$Matches[1]
    Assert-WezboxPipeEndpoint $PipeName $platform
    Add-Type -Path "$PSScriptRoot/ClientEvents.cs"
    if ($platform.isMacOS) {
        if (-not $profile.PSObject.Properties['authMode'] -or $profile.authMode -cne 'kettlebridge' -or
            $OwnerPid -le 0 -or $OwnerStarted -le 0) { throw 'The Mac status helper requires its connector identity and Kettlebridge profile.' }
        [WezboxPipeBridge]::RunOwned($PipeName, $env:WEZTERM_UNIX_SOCKET, 340, $OwnerPid, $OwnerStarted, $profile.name)
    }
    else {
        # Windows owns this event-driven bridge by the GUI lifetime; macOS uses
        # the authenticated connector identity and bridge binding above.
        $owner = Get-Process -Id $guiId -ErrorAction Stop
        try {
            $ownerStarted = $owner.StartTime.ToUniversalTime().Ticks
            $responseSeconds = if ($profile.PSObject.Properties['authMode'] -and $profile.authMode -ceq 'kettlebridge') { 340 } else { 80 }
            [WezboxPipeBridge]::RunOwned($PipeName, $env:WEZTERM_UNIX_SOCKET, $responseSeconds, $guiId, $ownerStarted, $profile.name)
        }
        finally { $owner.Dispose() }
    }
    return
}
if ($Mode -eq 'Mux') {
    if ($profile.role -ne 'host') { throw 'This is not a host profile.' }
    Add-Type -Path "$PSScriptRoot\ProcessJob.cs"
    [WezboxProcessJob]::Attach()
    $env:USER = $profile.username
    $exclusive = $profile.PSObject.Properties['singleInteractiveClient'] -and $profile.singleInteractiveClient -eq $true
    $gateway = $null
    $mux = Start-Process "$($profile.weztermDirectory)\wezterm-mux-server.exe" `
        -ArgumentList @('--config-file', "`"$($profile.config)`"") -NoNewWindow -PassThru `
        -RedirectStandardOutput "$directory\mux.stdout.log" -RedirectStandardError "$directory\mux.log"
    try {
        [WezboxProcessJob]::Include($mux)
        if ($exclusive) {
            Add-Type -Path "$PSScriptRoot/Ownership.cs"
            if (-not $profile.PSObject.Properties['muxPort'] -or $profile.muxPort -eq $profile.port) {
                throw 'Single interactive client mode requires a separate private mux port.'
            }
            $ready = $false
            for ($attempt = 0; $attempt -lt 120; $attempt++) {
                if ($mux.HasExited) { throw 'Private mux exited before ownership gateway startup.' }
                if (Test-WezboxPort $profile.muxPort) { $ready = $true; break }
                Start-Sleep -Milliseconds 250
            }
            if (-not $ready) { throw 'Private mux did not become ready for the ownership gateway.' }
            $certs = Join-Path $directory 'certs'
            $gateway = [WezboxOwnershipServer]::new([int]$profile.port, [int]$profile.muxPort,
                (Join-Path $certs 'ca.pem'), (Join-Path $certs 'server.pem'),
                (Join-Path $certs 'server-key.pem'), [string]$profile.username,
                (Join-Path $directory 'interactive-owner.json'))
        }
        $mux.WaitForExit()
        exit $mux.ExitCode
    }
    finally {
        if ($gateway) { $gateway.Dispose() }
        if (-not $mux.HasExited) { $mux.Kill(); $null = $mux.WaitForExit(5000) }
        $mux.Dispose()
    }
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
$pidFile = Join-Path $directory 'connector.json'
if ($stop) {
    if (-not (Test-Path -LiteralPath $pidFile)) { return }
    $saved = Get-Content -LiteralPath $pidFile -Raw | ConvertFrom-Json
    $process = Get-Process -Id $saved.pid -ErrorAction SilentlyContinue
    try {
        if ($process -and $process.StartTime.ToUniversalTime().Ticks -eq $saved.started) {
            if ($platform.isMacOS) {
                if (-not $saved.PSObject.Properties['endpointRoot']) { throw 'Missing Mac supervisor endpoint.' }
                if (-not ('WezboxProcessJob' -as [type])) { Add-Type -Path "$PSScriptRoot/ProcessJob.cs" }
                if (-not [WezboxProcessJob]::RequestMacStop($saved.endpointRoot, $saved.pid, $saved.started)) {
                    throw 'The Mac supervisor did not acknowledge stop; no persisted process group was signalled.'
                }
                if (-not $process.WaitForExit(10000)) { throw 'The Mac supervisor acknowledged stop but the connector has not exited.' }
            }
            else { Stop-Process -Id $saved.pid }
        }
    }
    finally { if ($process) { $process.Dispose() } }
    return
}
if (-not $Kettlebridge) { Assert-WezboxTunnelLogin $profile.devtunnel }
$modeName = if ($Kettlebridge) { "$Name-kettlebridge" } else { $Name }
$mutexName = "$(Get-WezboxTaskPrefix $root $modeName)-Connect"
if ($platform.isWindows) { $mutexName = "Local\$mutexName" }
$mutex = [Threading.Mutex]::new($false, $mutexName)
$session = $null
$locked = $false
$client = $null
$gui = $null
$forwarder = $null
$events = $null
$environment = $null
$relayLog = $null
$ownership = $null
$ownershipTarget = 0
$displacedNotified = $false
$displacedFile = Join-Path $directory 'interactive-displaced.json'
try {
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (-not $locked) { throw "Connection '$Name' is already running. Use 'wezbox stop $Name' before reconnecting." }
    if (-not ('WezboxProcessJob' -as [type])) { Add-Type -Path "$PSScriptRoot/ProcessJob.cs" }
    Add-Type -Path "$PSScriptRoot/Connection.cs"
    Add-Type -Path "$PSScriptRoot/ClientEvents.cs"
    Add-Type -Path "$PSScriptRoot/Ownership.cs"
    [WezboxDiagnostics]::Configure((Join-Path $directory 'recovery.jsonl'))
    [WezboxDiagnostics]::Write('supervisor', 'started', $PID)
    try { $environment = [WezboxEnvironment]::new() }
    catch {
        # Unsupported environment observations must not break main's Mac client.
        if ($platform.isWindows) { throw }
        [WezboxDiagnostics]::Write('environment', 'gate-unavailable')
    }
    if ($platform.isWindows) { [WezboxProcessJob]::Attach() }
    $PipeName = if ($platform.isMacOS) { Join-Path ([WezboxProcessJob]::MacEndpointRoot) 'bridge' }
        else { 'wezbox-' + [guid]::NewGuid().ToString('N') }
    $responseSeconds = if ($Kettlebridge) { 330 } else { 75 }
    $events = [WezboxClientEvents]::new($PipeName, $responseSeconds, $platform.isMacOS)
    $connectorStarted = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
    $savedIdentity = @{ pid = $PID; started = $connectorStarted }
    if ($platform.isMacOS) { $savedIdentity.endpointRoot = [WezboxProcessJob]::MacEndpointRoot }
    Save-WezboxJson $pidFile $savedIdentity
    if ($Kettlebridge) { $session = New-WezboxKettlebridgeSession $profile $directory $ProfilePath }
    $tunnel = Start-WezboxClientTunnel $profile $directory -Session $session
    $client = $tunnel.process
    [WezboxDiagnostics]::Write('tunnel', 'started', $client.Id)
    try { $relayLog = [WezboxTunnelLogObserver]::new((Join-Path $directory 'connect.stdout.log')) }
    catch { [WezboxDiagnostics]::Write('relay', 'observer-unavailable') }
    # This nonsecret local profile identity survives normal launcher restarts.
    # It cannot authenticate by itself; the existing mTLS user cert is required.
    $clientIdentityPath = Join-Path $directory 'interactive-client-id.json'
    if (Test-Path -LiteralPath $clientIdentityPath) {
        $clientIdentity = Read-WezboxClientState $clientIdentityPath
        if (-not $clientIdentity -or -not $clientIdentity.PSObject.Properties['id'] -or
            $clientIdentity.id -cnotmatch '^[a-f0-9]{32}$') { throw 'Invalid local interactive client identity.' }
        $interactiveClientId = [string]$clientIdentity.id
    }
    else {
        $interactiveClientId = [guid]::NewGuid().ToString('N')
        Save-WezboxJson $clientIdentityPath @{ version = 1; id = $interactiveClientId }
    }
    $ownership = [WezboxOwnershipClient]::new([int]$tunnel.port, (Join-Path $directory 'certs'),
        $events.OwnershipChangedCallback, $false, $interactiveClientId)
    $ownershipTarget = [int]$tunnel.port
    # Startup may acquire an empty host, but never silently evicts an owner.
    # This also handles relaunch after displacement while the old device slept.
    if (-not $ownership.EnsureConnected($false) -and $ownership.State -ne 'Displaced') {
        throw 'Authenticated interactive connection could not be established.'
    }
    if ($profile.PSObject.Properties['singleInteractiveClient'] -and $profile.singleInteractiveClient -eq $true -and -not $ownership.Supported) {
        throw 'This profile requires single-client ownership but the host did not negotiate it.'
    }
    $forwarder = [WezboxConnection]::new($ownership.Port)
    $presenceFile = Join-Path $directory 'presence.json'
    Save-WezboxJson $presenceFile @{}
    # WezTerm 20240203 watches the config's entire parent directory. Keeping
    # logs/IPC beside it reloads Lua on every heartbeat/tunnel log write.
    $configDirectory = Join-Path $directory 'gui'
    [IO.Directory]::CreateDirectory($configDirectory) | Out-Null
    $profile.config = Join-Path $configDirectory 'wezterm.lua'
    Save-WezboxJson $ProfilePath $profile
    Write-WezboxClientConfig $profile.config (Join-Path $directory 'certs') $Name $forwarder.Port `
        -PowerShell $profile.pwsh -ProfilePath $ProfilePath -PipeName $PipeName -OwnerPid $PID -OwnerStarted $connectorStarted
    Write-Host "Opening $Name. Keep this helper running; Ctrl+C disconnects without stopping the remote shell."
    $guiExecutable = Join-Path $profile.weztermDirectory $(if ($platform.isMacOS) { 'wezterm-gui' } else { 'wezterm-gui.exe' })
    $info = [Diagnostics.ProcessStartInfo]::new($guiExecutable)
    $info.UseShellExecute = $false
    foreach ($argument in @('--config-file', $profile.config, 'start', '--always-new-process',
            '--no-auto-connect', '--class', "wezbox-$modeName")) { $info.ArgumentList.Add($argument) }
    $gui = [Diagnostics.Process]::Start($info)
    [WezboxProcessJob]::Include($gui)
    $guiStarted = $gui.StartTime.ToUniversalTime().Ticks
    $events.ObserveGui($gui)
    $events.ObserveTunnel($client)
    $lastRequest = 0
    $lastResult = $null
    while (-not $gui.HasExited) {
        if ($ownership.State -eq 'Displaced' -and -not $displacedNotified) {
            # Revocation is authoritative even when the GUI is in the background.
            # Never restart/reclaim here: only a confirmed local request may do so.
            $forwarder.SetTarget(0, $true)
            $events.NotifyDisplaced()
            $displacedNotified = $true
            Save-WezboxJson $displacedFile @{ version = 1; reason = 'another-client-signed-in' }
            [WezboxDiagnostics]::Write('ownership', 'displaced')
        }
        if ($client -and $client.HasExited) {
            [WezboxDiagnostics]::Write('tunnel', 'process-exited', $client.ExitCode)
            $events.ObserveTunnel($null)
            $client.Dispose()
            $client = $null
            $ownership.SetTarget(0)
            $ownershipTarget = 0
            $forwarder.SetTarget(0, $true)
        }
        $request = $events.TakeRequest()
        if ($request) {
            if ($request.Hello) {
                $status = Get-Process -Id $request.ClientPid -ErrorAction SilentlyContinue
                try {
                    $valid = $status -and $status.StartTime.ToUniversalTime().Ticks -eq $request.Started -and
                        [IO.Path]::GetFileName($request.Socket) -eq "gui-sock-$($gui.Id)"
                    if ($valid -and $platform.isMacOS) {
                        $valid = $request.PeerPid -eq $request.ClientPid -and
                            [WezboxConnection]::IsGuiBridge($gui.Id, $guiStarted, $status.Id, $request.Started, $request.Socket)
                    }
                    if ($valid) { $valid = $events.BindBridge($request) }
                    if ($valid) {
                        if ($platform.isWindows) { [WezboxProcessJob]::Include($status) }
                        Save-WezboxJson $presenceFile @{
                            socket = $request.Socket; pid = $status.Id; started = $request.Started
                        }
                    }
                    $request.Complete((@{ request = 0; ok = [bool]$valid; displaced = ($ownership.State -eq 'Displaced') } | ConvertTo-Json -Compress))
                }
                finally { if ($status) { $status.Dispose() } }
                continue
            }
            if ($request.Id -eq $lastRequest -and $lastResult) {
                $request.Complete($lastResult)
                continue
            }
            if ($request.Id -lt $lastRequest) {
                $request.Complete((@{ request = $request.Id; ok = $false; error = 'Stale request.' } | ConvertTo-Json -Compress))
                continue
            }
            if ($request.Id -gt $lastRequest) {
                $lastRequest = $request.Id
                # Foreground is checked on demand, not read from a heartbeat
                # that can be stale during GUI stalls or filesystem contention.
                if (-not [WezboxConnection]::IsForeground($gui.Id)) {
                    $result = @{ request = $lastRequest; inactive = $true; ok = $false }
                }
                elseif (($displacedNotified -or $ownership.State -eq 'Displaced') -and -not $request.Takeover) {
                    $result = @{ request = $lastRequest; displaced = $true; ok = $false }
                }
                elseif ($environment -and -not $environment.CanRecover) {
                    [WezboxDiagnostics]::Write('recovery', 'deferred-environment', [int]$lastRequest)
                    $result = @{ request = $lastRequest; deferred = $true; ok = $false }
                }
                else {
                    try {
                        $port = if ($client -and -not $client.HasExited) {
                            Get-WezboxForwardedPort (Read-WezboxSharedText (Join-Path $directory 'connect.stdout.log')) $profile.port
                        } else { 0 }
                        # Expiry limits new connections, not an already-established TLS
                        # session. The provider reapproves when transport recovery really
                        # needs a new tunnel; ordinary focus must not tear down live shells.
                        $restarted = $request.restart -or -not $port -or -not (Test-WezboxPort $port)
                        if ($restarted) {
                            $reason = if ($request.restart) { 'persistent-stall' } elseif (-not $port) { 'no-forwarded-port' } else { 'listener-unavailable' }
                            [WezboxDiagnostics]::Write('tunnel-restart', $reason, [int]$lastRequest)
                            if ($client) {
                                $events.ObserveTunnel($null)
                                if (-not $client.HasExited) { Stop-Process -Id $client.Id }
                                $client.Dispose()
                                $client = $null
                            }
                            $forwarder.SetTarget(0, $true)
                            if ($relayLog) { $relayLog.Dispose(); $relayLog = $null }
                            $tunnel = Start-WezboxClientTunnel $profile $directory -Session $session
                            $client = $tunnel.process
                            [WezboxDiagnostics]::Write('tunnel', 'started', $client.Id)
                            try { $relayLog = [WezboxTunnelLogObserver]::new((Join-Path $directory 'connect.stdout.log')) }
                            catch { [WezboxDiagnostics]::Write('relay', 'observer-unavailable') }
                            $events.ObserveTunnel($client)
                            $port = $tunnel.port
                        }
                        if ([int]$port -ne $ownershipTarget) {
                            $ownership.SetTarget([int]$port)
                            $ownershipTarget = [int]$port
                        }
                        # Automatic retries resume the same identity; true is
                        # emitted only by the explicit confirmation callback.
                        if (-not $ownership.EnsureConnected([bool]$request.Takeover)) {
                            if ($ownership.State -eq 'Displaced') {
                                $forwarder.SetTarget(0, $true)
                                $events.NotifyDisplaced()
                                $displacedNotified = $true
                                Save-WezboxJson $displacedFile @{ version = 1; reason = 'another-client-signed-in' }
                                $result = @{ request = $lastRequest; displaced = $true; ok = $false }
                            }
                            else { throw 'Ownership control connection unavailable.' }
                        }
                        else {
                            if ($request.Takeover) {
                                $events.ClearDisplaced()
                                $displacedNotified = $false
                                if (Test-Path -LiteralPath $displacedFile) { Remove-Item -LiteralPath $displacedFile }
                            }
                            $forwarder.SetTarget($ownership.Port, $restarted -or [bool]$request.Takeover)
                            $result = @{ request = $lastRequest; ok = $true; restarted = ($restarted -or [bool]$request.Takeover) }
                        }
                    }
                    catch {
                        [WezboxDiagnostics]::Write('recovery', 'helper-failed', [int]$lastRequest)
                        $result = @{ request = $lastRequest; ok = $false; error = 'Tunnel recovery failed; see connector diagnostics.' }
                        Write-Warning "Reconnect failed; the window stays open: $($_.Exception.Message)"
                    }
                }
            }
        }
        if ($request) {
            $lastResult = $result | ConvertTo-Json -Compress
            $request.Complete($lastResult)
            continue
        }
        if (-not $gui.HasExited) { $events.Wait() }
    }
}
finally {
    if ($session) { $session.grant = $null; $session.key.Dispose() }
    if ($events) { $events.Dispose() }
    if ($environment) { $environment.Dispose() }
    if ($relayLog) { $relayLog.Dispose() }
    if ($forwarder) { $forwarder.Dispose() }
    if ($ownership) { $ownership.Dispose() }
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
