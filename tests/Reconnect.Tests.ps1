[CmdletBinding()]
param([Parameter(Mandatory)][string]$WeztermDirectory, [switch]$Kettlebridge, [switch]$SingleInteractiveClient, [switch]$TakeoverOnly, [switch]$ConfirmTakeover, [string]$EvidenceDirectory)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
Import-Module "$source\lib\Wezbox.psm1" -Force -DisableNameChecking
$scratch = Join-Path ([IO.Path]::GetTempPath()) ("wezbox-reconnect-" + [guid]::NewGuid())
$shell = (Get-Process -Id $PID).Path
$server = $null
$connector = $null
$gui = $null
$tunnel = $null
$gateway = $null
$otherOwner = $null
$requestLock = $null
$resultLock = $null
$script:checks = 0
$originalSocket = $env:WEZTERM_UNIX_SOCKET
$originalUser = $env:USER
$originalTarget = $env:WEZBOX_TEST_TARGET
$originalLoggedOut = $env:WEZBOX_TEST_LOGGED_OUT
$originalStallFile = $env:WEZBOX_TEST_STALL_FILE
if ($ConfirmTakeover -and -not $SingleInteractiveClient) { throw '-ConfirmTakeover requires -SingleInteractiveClient.' }

function Assert {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:checks++
}

function Wait-Condition {
    param([scriptblock]$Condition, [int]$Seconds = 30)
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($Seconds)
    do {
        try {
            $value = & $Condition
            if ($value) { return $value }
        } catch { }
        Start-Sleep -Milliseconds 250
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    throw 'Test condition did not become true.'
}

function Start-IsolatedProcess {
    param([string]$Executable, [string[]]$Arguments)
    $info = [Diagnostics.ProcessStartInfo]::new($Executable)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    return [Diagnostics.Process]::Start($info)
}

try {
    Protect-WezboxDirectory $scratch
    $username = [Security.Principal.WindowsIdentity]::GetCurrent().Name.Split('\')[-1]
    New-WezboxCertificates "$scratch\certs" $username
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $serverPort = $listener.LocalEndpoint.Port
    $listener.Stop()
    Write-WezboxServerConfig "$scratch\server.lua" "$scratch\certs" $serverPort $shell
    $env:USER = $username
    $env:WEZBOX_TEST_TARGET = "$serverPort"
    $env:WEZBOX_TEST_STALL_FILE = Join-Path $scratch 'stall-tunnel-pid.txt'
    $server = Start-IsolatedProcess "$WeztermDirectory\wezterm-mux-server.exe" @(
        '--config-file', "$scratch\server.lua")
    Wait-Condition { Test-WezboxPort $serverPort } | Out-Null
    if ($SingleInteractiveClient) {
        Add-Type -Path "$source/lib/Ownership.cs"
        $gateway = [WezboxOwnershipServer]::new(0, $serverPort, "$scratch/certs/ca.pem",
            "$scratch/certs/server.pem", "$scratch/certs/server-key.pem", $username, "$scratch/owner.json")
        $env:WEZBOX_TEST_TARGET = [string]$gateway.Port
    }
    $root = "$scratch\laptop"
    $directory = if ($Kettlebridge) { "$root\profiles\Work\kettlebridge" } else { "$root\profiles\Work" }
    Protect-WezboxDirectory "$root\lib"
    Protect-WezboxDirectory "$directory\certs"
    Copy-Item "$source\lib\*" "$root\lib"
    Copy-Item "$source\dependencies.json" "$root\dependencies.json"
    foreach ($file in @('ca.pem', 'client.pem', 'client-key.pem')) {
        Copy-Item "$scratch\certs\$file" "$directory\certs\$file"
    }
    $focus = "$scratch\focused.txt"
    Write-WezboxText $focus '0'
    # Instrument only this temporary runtime's OS foreground adapter.
    $runtime = "$root\lib\Invoke-Wezbox.ps1"
    $text = [IO.File]::ReadAllText($runtime)
    $adapter = '[WezboxConnection]::IsForeground($gui.Id)'
    Assert ($text.Contains($adapter)) 'Test can locate the foreground adapter'
    Write-WezboxText $runtime ($text.Replace($adapter, "([IO.File]::ReadAllText('$focus') -eq '1')"))
    $fixture = "$scratch\fake-tunnel.exe"
    Invoke-WezboxNative "$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe" @(
        '/nologo', '/target:exe', "/out:$fixture", "$PSScriptRoot\ConnectionFixture.cs") | Out-Null
    $profilePath = "$directory\profile.json"
    $profileData = @{
        name = 'Work'; role = 'laptop'; port = 9879; tunnelId = 'test'
        devtunnel = $fixture; pwsh = $shell; weztermDirectory = $WeztermDirectory
        config = "$directory\wezterm.lua"
    }
    $connectorArguments = @('-NoProfile', '-File', $runtime, 'Work')
    if ($Kettlebridge) {
        $profileData.schema = 1; $profileData.authMode = 'kettlebridge'; $profileData.target = 'Work'
        $profileData.broker = 'https://isolated.example'
        $profileData.weztermVersion = (Get-Content "$source\dependencies.json" -Raw | ConvertFrom-Json).wezterm.version
        # Replace only this task-owned copy's approval boundary; native token-stdin,
        # supervision, forwarder, GUI, and mTLS stay real. Never use an account or broker.
        $module = "$root\lib\Kettlebridge.psm1"
        $injection = @'
function New-WezboxKettlebridgeSession {
    param($Profile, [string]$Directory, [string]$ProfilePath)
    $key = [Security.Cryptography.RSA]::Create(3072)
    return @{key=$key; profile=$Profile; directory=$Directory; profilePath=$ProfilePath
        grant=@{expiresAt=[DateTimeOffset]::UtcNow.AddHours(1).ToString('o')}
        credentialProvider={ param($Session)
            if ([WezboxKettlebridge]::Deadline($Session.grant.expiresAt) -le [DateTimeOffset]::UtcNow.AddSeconds(5)) {
                [IO.File]::AppendAllText((Join-Path $Session.directory 'approval-count.txt'), "approval`n")
                $Session.grant=@{expiresAt=[DateTimeOffset]::UtcNow.AddHours(1).ToString('o')}
            }
            return @{token='test-only-credential-☃'}
        }}
}
'@
        [IO.File]::AppendAllText($module, "`n$injection`n", [Text.UTF8Encoding]::new($false))
        # Expire the in-memory grant on demand without touching the public profile.
        $text = [IO.File]::ReadAllText($runtime)
        $expiry = '$restarted = $request.restart -or -not $port -or -not (Test-WezboxPort $port)'
        Assert ($text.Contains($expiry)) 'Test can locate the credential-expiry decision'
        $text = $text.Replace($expiry, @'
if ($session -and (Test-Path "$directory\expire-test-grant")) {
                            $session.grant.expiresAt = [DateTimeOffset]::UtcNow.AddSeconds(-1).ToString('o')
                            Remove-Item "$directory\expire-test-grant"
                        }
                        $restarted = $request.restart -or -not $port -or -not (Test-WezboxPort $port)
'@)
        Write-WezboxText $runtime $text
        $connectorArguments += '--kettlebridge'
        $env:WEZBOX_TEST_LOGGED_OUT = '1'
    }
    if ($SingleInteractiveClient) { $profileData.singleInteractiveClient = $true }
    Save-WezboxJson $profilePath $profileData
    $connector = Start-IsolatedProcess $shell $connectorArguments
    $presence = Wait-Condition {
        $value = Read-WezboxClientState "$directory\presence.json"
        if ($value -and $value.PSObject.Properties['socket']) { return $value }
    }
    $profile = Read-WezboxClientState $profilePath
    $config = $profile.config
    Assert ((Split-Path $config -Parent) -eq "$directory\gui") 'Config is isolated from mutable IPC and tunnel logs'
    # Instrument focus only in this isolated generated Lua configuration.
    $lua = [IO.File]::ReadAllText($config)
    $lua = $lua.Replace("  pipe = ", @"
  is_focused = function()
    local f = io.open($(ConvertTo-WezboxLuaString $focus), 'rb')
    if not f then return false end
    local value = f:read('*a'); f:close(); return value == '1'
  end,
  pipe =
"@)
    $reloadCounter = "$directory\reload-count.txt"
    $lua = $lua.Replace("local wezterm = require 'wezterm'", @"
local wezterm = require 'wezterm'
local count_file = $(ConvertTo-WezboxLuaString $reloadCounter)
local f = io.open(count_file, 'rb')
local count = f and tonumber(f:read('*a')) or 0
if f then f:close() end
f = assert(io.open(count_file, 'wb')); f:write(tostring(count + 1)); f:close()
"@)
    Write-WezboxText $config $lua
    $guiId = [int]([IO.Path]::GetFileName($presence.socket).Replace('gui-sock-', ''))
    $gui = Get-Process -Id $guiId
    $env:WEZTERM_UNIX_SOCKET = $presence.socket
    function Get-Panes {
        return @(Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @(
            '--config-file', $config, 'cli', '--no-auto-start', 'list', '--format', 'json') |
            ConvertFrom-Json)
    }
    $before = @(Wait-Condition {
        $rows = @(Get-Panes)
        if ($rows.Count -eq 2) { return $rows }
    })
    $gui.Refresh()
    $window = $gui.MainWindowHandle
    Assert ($window -ne [IntPtr]::Zero) 'Real retained GUI has a native window'
    function Assert-WindowTitle {
        param([string]$Expected)
        Wait-Condition {
            $gui.Refresh()
            $gui.MainWindowTitle -ceq $Expected
        } | Out-Null
        Assert ($gui.MainWindowTitle -ceq $Expected) "Native window title is $Expected"
    }
    $connectionPane = @($before | Where-Object { $_.tab_title -eq 'Connection' })[0]
    Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @('--config-file', $config,
        'cli', '--no-auto-start', 'activate-pane', '--pane-id', "$($connectionPane.pane_id)") | Out-Null
    Assert-WindowTitle 'WezBox [Work] — Connection'
    $presenceTime = (Get-Item "$directory\presence.json").LastWriteTimeUtc
    Start-Sleep -Seconds 3
    Assert ((Get-Item "$directory\presence.json").LastWriteTimeUtc -eq $presenceTime) 'Window identity has no periodic presence writes'
    Assert (-not $connector.HasExited) 'Event-driven connector remains live while idle'
    $remote = @($before | Where-Object { $_.tab_title -ne 'Connection' })[0]
    Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @('--config-file', $config,
        'cli', '--no-auto-start', 'set-tab-title', '--tab-id', "$($remote.tab_id)", 'Remote work') | Out-Null
    Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @('--config-file', $config,
        'cli', '--no-auto-start', 'activate-pane', '--pane-id', "$($remote.pane_id)") | Out-Null
    Assert-WindowTitle 'WezBox [Work] — Remote work'
    # Drive a real owned native resize and inspect the resulting status pane.
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WezboxReconnectWindow {
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int width, int height, uint flags);
}
'@
    [void][WezboxReconnectWindow]::SetWindowPos($window, [IntPtr]::Zero, 0, 0, 1100, 700, 0x16)
    Wait-Condition {
        $text = Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @('--config-file', $config,
            'cli', '--no-auto-start', 'get-text', '--pane-id', "$($connectionPane.pane_id)")
        $text.Contains('[READY] WezBox - Work')
    } | Out-Null
    Assert $true 'Event-driven banner renders READY after real window resize'
    if ($EvidenceDirectory) {
        [IO.Directory]::CreateDirectory($EvidenceDirectory) | Out-Null
        Add-Type -AssemblyName System.Drawing
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WezboxReconnectCapture {
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out Rect r);
    [DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr h, IntPtr dc, uint flags);
}
'@
        $rect = [WezboxReconnectCapture+Rect]::new()
        if (-not [WezboxReconnectCapture]::GetWindowRect($window, [ref]$rect)) { throw 'Owned screenshot rectangle unavailable' }
        $bitmap = [Drawing.Bitmap]::new($rect.Right - $rect.Left, $rect.Bottom - $rect.Top)
        $graphics = [Drawing.Graphics]::FromImage($bitmap)
        $dc = $graphics.GetHdc()
        try {
            Assert ([WezboxReconnectCapture]::PrintWindow($window, $dc, 2)) 'Owned application window screenshot captured'
        } finally { $graphics.ReleaseHdc($dc); $graphics.Dispose() }
        try { $bitmap.Save((Join-Path $EvidenceDirectory 'isolated-reconnect.png'), [Drawing.Imaging.ImageFormat]::Png) }
        finally { $bitmap.Dispose() }
    }
    $gui.Refresh()
    $privateBefore = $gui.PrivateMemorySize64
    $reloads = [IO.File]::ReadAllText($reloadCounter)
    for ($i = 0; $i -lt 50; $i++) {
        Save-WezboxJson "$directory\unrelated-state.json" @{ value = $i }
        Add-Content "$directory\connect.stdout.log" 'test unrelated tunnel diagnostic'
    }
    Start-Sleep -Seconds 3
    $gui.Refresh()
    Assert ([IO.File]::ReadAllText($reloadCounter) -eq $reloads) 'IPC and tunnel log writes do not reload the GUI config'
    Assert (($gui.PrivateMemorySize64 - $privateBefore) -lt 64MB) 'IPC-write burst has bounded GUI private-memory growth'
    $marker = 'wezbox-retained-' + [guid]::NewGuid().ToString('N')
    Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @('--config-file', $config,
        'cli', '--no-auto-start', 'send-text', '--pane-id', "$($remote.pane_id)",
        "--no-paste", "Write-Output '$marker'`r") | Out-Null
    Wait-Condition {
        (Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @('--config-file', $config,
            'cli', '--no-auto-start', 'get-text', '--pane-id', "$($remote.pane_id)")).Contains($marker)
    } | Out-Null
    $paneIds = @((Get-Panes).pane_id | Sort-Object)
    [IO.File]::AppendAllText($config, "`n-- isolated hot-reload validation`n")
    Wait-Condition { [IO.File]::ReadAllText($reloadCounter) -ne $reloads } | Out-Null
    Assert ((@((Get-Panes).pane_id | Sort-Object) -join ',') -eq ($paneIds -join ',')) 'Config hot reload preserves existing local and remote pane identities'
    $tunnelPort = Get-WezboxForwardedPort (Read-WezboxSharedText "$directory\connect.stdout.log") 9879
    $owner = @(Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $tunnelPort -State Listen)[0].OwningProcess
    $tunnel = Get-Process -Id $owner
    if (-not $TakeoverOnly) {
    if ($Kettlebridge) {
        # Expiry must not interrupt a still-working TLS session on ordinary focus.
        Write-WezboxText "$directory\expire-test-grant" 'expire task-only credential'
        Write-WezboxText $focus '1'
        # Healthy focus now correctly makes no supervisor request. Leave the
        # fixture marker pending until transport recovery actually needs one.
        Start-Sleep -Seconds 3
        Assert (Test-Path "$directory\expire-test-grant") 'Healthy focus does not even probe the supervisor'
        $tunnel.Refresh()
        Assert (-not $tunnel.HasExited) 'Focus after credential expiry preserves the healthy tunnel'
        Assert (-not (Test-Path "$directory\approval-count.txt")) 'Healthy attached session does not request reapproval'
        Write-WezboxText $focus '0'
        Start-Sleep -Seconds 3
    }
    Stop-Process -Id $tunnel.Id
    $tunnel.WaitForExit()
    Start-Sleep -Seconds 65
    $gui.Refresh()
    Assert (-not $gui.HasExited -and $gui.MainWindowHandle -eq $window) 'Same window survives beyond the mux client timeout'
    Assert (@(Get-Panes | Where-Object { $_.tab_title -eq 'Connection' }).Count -eq 1) 'Inactive window retains its local status tab'
    Assert-WindowTitle 'WezBox [Work] — Connection'
    Assert ((Get-WezboxForwardedPort (Read-WezboxSharedText "$directory\connect.stdout.log") 9879) -eq $tunnelPort) 'Inactive window does not restart its tunnel'
    Assert (-not $connector.HasExited) 'Connector survives tunnel process termination'
    Assert (-not (Test-Path "$directory\reconnect.json") -and
        -not (Test-Path "$directory\reconnect-result.json")) 'Reconnect uses no request/result files'
    # Even locked legacy filenames must not participate in named-pipe recovery.
    Write-WezboxText "$directory\reconnect.json" 'legacy-locked'
    Write-WezboxText "$directory\reconnect-result.json" 'legacy-locked'
    $requestLock = [IO.FileStream]::new("$directory\reconnect.json", 'Open', 'Read', [IO.FileShare]::None)
    $resultLock = [IO.FileStream]::new("$directory\reconnect-result.json", 'Open', 'Read', [IO.FileShare]::None)
    if ($Kettlebridge) { Write-WezboxText "$directory\expire-test-grant" 'expire task-only credential' }
    Write-WezboxText $focus '1'
    $after = @(Wait-Condition {
        $rows = @(Get-Panes)
        if ($rows.Count -eq 2) { return $rows }
    })
    $gui.Refresh()
    Assert ($gui.MainWindowHandle -eq $window) 'Foreground transition reconnects into the same native window'
    Assert ($after[0].window_id -eq $before[0].window_id) 'Recovery preserves the local mux window'
    # Local pane IDs change during attachment; verify the settled transcript.
    $content = Wait-Condition {
        $remote = @((Get-Panes) | Where-Object { $_.tab_title -ne 'Connection' })[0]
        $value = Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @('--config-file', $config,
            'cli', '--no-auto-start', 'get-text', '--pane-id', "$($remote.pane_id)")
        if ($value.Contains($marker)) { return $value }
    }
    Assert ($content.Contains($marker)) 'Existing remote shell transcript survives tunnel recovery'
    if ($Kettlebridge) {
        Assert (([IO.File]::ReadAllLines("$directory\approval-count.txt")).Count -eq 1) 'Expired credential invokes approval boundary exactly once'
        Assert (-not (Read-WezboxSharedText "$directory\connect.stdout.log").Contains('test-only-credential')) 'Native token stdout is discarded before disk'
        Assert (-not (Read-WezboxSharedText "$directory\connect.stderr.log").Contains('test-only-credential')) 'Native token stderr is discarded before disk'
    }
    $requestLock.Dispose(); $requestLock = $null
    $resultLock.Dispose(); $resultLock = $null
    Assert ([IO.File]::ReadAllText("$directory\reconnect.json") -eq 'legacy-locked' -and
        [IO.File]::ReadAllText("$directory\reconnect-result.json") -eq 'legacy-locked') 'Locked legacy files are never read or overwritten'
    Assert-WindowTitle 'WezBox [Work] — Remote work'
    $newPort = Get-WezboxForwardedPort (Read-WezboxSharedText "$directory\connect.stdout.log") 9879
    Assert ($newPort -ne $tunnelPort) 'Recovery follows a changed tunnel forwarding port'
    $tunnel.Dispose()
    $owner = @(Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $newPort -State Listen)[0].OwningProcess
    $tunnel = Get-Process -Id $owner
    # Keep both the fake tunnel process and its forwarding port alive, but stop
    # delivering mux bytes. Recovery must not depend on process exit or focus.
    Write-WezboxText $env:WEZBOX_TEST_STALL_FILE "$($tunnel.Id)"
    Assert (Test-WezboxPort $newPort) 'Stalled tunnel still passes the local TCP-listener check'
    # Tardiness is measured for outstanding mux requests, not a deliberately
    # quiet shell. Queue input in this disposable shell to demand a response.
    $remote = @(Get-Panes | Where-Object { $_.tab_title -eq 'Remote work' })[0]
    Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @('--config-file', $config,
        'cli', '--no-auto-start', 'send-text', '--pane-id', "$($remote.pane_id)",
        "# stalled-transport-test`r") | Out-Null
    $stalledPid = $tunnel.Id
    $stalledStarted = $tunnel.StartTime
    $serverStarted = $server.StartTime
    Wait-Condition { $tunnel.HasExited } 120 | Out-Null
    Assert $tunnel.HasExited 'Focused stalled session replaces its live-but-unresponsive tunnel automatically'
    Assert ((Get-Process -Id $server.Id).StartTime -eq $serverStarted) 'Stall recovery never restarts the remote mux'
    $recoveredContent = Wait-Condition {
        $rows = @(Get-Panes | Where-Object { $_.tab_title -eq 'Remote work' })
        if ($rows.Count -ne 1) { return $null }
        $text = Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @('--config-file', $config,
            'cli', '--no-auto-start', 'get-text', '--pane-id', "$($rows[0].pane_id)")
        if ($text.Contains($marker)) { return $text }
    } 90
    Assert ($recoveredContent.Contains($marker)) 'Shell transcript survives the listening-but-stalled tunnel'
    $gui.Refresh()
    Assert ($gui.MainWindowHandle -eq $window) 'Stall recovery retains the existing GUI window'
    $tunnel.Dispose()
    $recoveredPort = Get-WezboxForwardedPort (Read-WezboxSharedText "$directory\connect.stdout.log") 9879
    $owner = @(Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort $recoveredPort -State Listen)[0].OwningProcess
    $tunnel = Get-Process -Id $owner
    Assert ($tunnel.Id -ne $stalledPid -or $tunnel.StartTime -ne $stalledStarted) 'Recovered connection owns a fresh tunnel process'
    }
    if ($SingleInteractiveClient) {
        Write-WezboxText $focus '1'
        $otherOwner = [WezboxOwnershipClient]::new($gateway.Port, "$scratch/certs", $null)
        Assert $otherOwner.Supported 'Second logical client negotiated ownership transport'
        Assert ($otherOwner.EnsureConnected($true)) 'Explicit second-client sign-in claims ownership'
        $takeoverStage = 'displacement banner'
        Wait-Condition {
            $text = Invoke-WezboxNative "$WeztermDirectory/wezterm.exe" @('--config-file', $config,
                'cli', '--no-auto-start', 'get-text', '--pane-id', "$($connectionPane.pane_id)")
            ($text -replace '\s+', ' ').Contains('Disconnected because another client signed in.')
        } | Out-Null
        Assert $true 'Existing GUI displays authoritative displacement reason'
        if ($EvidenceDirectory) {
            $rect = [WezboxReconnectCapture+Rect]::new()
            [void][WezboxReconnectCapture]::GetWindowRect($window, [ref]$rect)
            $bitmap = [Drawing.Bitmap]::new($rect.Right - $rect.Left, $rect.Bottom - $rect.Top)
            $graphics = [Drawing.Graphics]::FromImage($bitmap); $dc = $graphics.GetHdc()
            try { [void][WezboxReconnectCapture]::PrintWindow($window, $dc, 2) }
            finally { $graphics.ReleaseHdc($dc); $graphics.Dispose() }
            try { $bitmap.Save((Join-Path $EvidenceDirectory 'displaced-client.png'), [Drawing.Imaging.ImageFormat]::Png) }
            finally { $bitmap.Dispose() }
        }
        $takeoverStage = 'visible local reason pane'
        # Pinned WezTerm can keep a local failed-attach Connecting... tab. It is
        # not a remote connection; assert the actual visible pane instead.
        Assert-WindowTitle 'WezBox [Work] — Connection'
        Assert $true 'Displaced GUI visibly selects the local reason pane'
        $startTicks = $server.StartTime.ToUniversalTime().Ticks
        $tunnelIdentity = $tunnel.StartTime.ToUniversalTime().Ticks
        $recoveryText = Read-WezboxSharedText "$directory/recovery.jsonl"
        Start-Sleep -Seconds 8
        Assert ($otherOwner.State -eq 'Ready') 'Focused old GUI cannot automatically steal ownership back'
        Assert ($server.StartTime.ToUniversalTime().Ticks -eq $startTicks) 'Takeover leaves original mux server alive'
        Assert (-not $tunnel.HasExited -and $tunnel.StartTime.ToUniversalTime().Ticks -eq $tunnelIdentity) 'Displaced client does not restart its tunnel'
        Assert (Test-Path "$directory/interactive-displaced.json") 'Displacement latch persists across launcher restarts'
        Assert ((Read-WezboxSharedText "$directory/recovery.jsonl") -eq $recoveryText) 'Displaced idle window performs no periodic transport recovery'
        if ($ConfirmTakeover) {
            # Real key input needs an actual foreground window; posted modifier
            # messages do not update OS keyboard state. Check the owned HWND/PID
            # immediately before every chord and restore the old foreground later.
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WezboxTakeoverKeys {
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int mode);
}
'@
            $previousForeground = [WezboxTakeoverKeys]::GetForegroundWindow()
            [void][WezboxTakeoverKeys]::ShowWindow($window, 9)
            [void][WezboxReconnectWindow]::SetWindowPos($window, [IntPtr]::Zero, 0, 0, 1400, 850, 0x16)
            [void][WezboxTakeoverKeys]::SetForegroundWindow($window)
            $keySender = New-Object -ComObject WScript.Shell
            function Send-OwnedKeys([string]$Keys) {
                [uint32]$ownerPid = 0
                [void][WezboxTakeoverKeys]::GetWindowThreadProcessId($window, [ref]$ownerPid)
                if ($ownerPid -ne $gui.Id -or $gui.HasExited -or
                    [WezboxTakeoverKeys]::GetForegroundWindow() -ne $window) {
                    throw 'Owned fixture is not foreground; no keyboard input sent.'
                }
                $keySender.SendKeys($Keys)
            }
            function Open-TakeoverConfirmation { Send-OwnedKeys '^+r' }
            function Save-OwnedScreenshot([string]$Name) {
                if (-not $EvidenceDirectory) { return }
                $rect = [WezboxReconnectCapture+Rect]::new()
                if (-not [WezboxReconnectCapture]::GetWindowRect($window, [ref]$rect)) { throw 'Owned screenshot rectangle unavailable.' }
                $bitmap = [Drawing.Bitmap]::new($rect.Right - $rect.Left, $rect.Bottom - $rect.Top)
                $graphics = [Drawing.Graphics]::FromImage($bitmap); $dc = $graphics.GetHdc()
                try {
                    if (-not [WezboxReconnectCapture]::PrintWindow($window, $dc, 2)) { throw 'Owned screenshot capture failed.' }
                } finally { $graphics.ReleaseHdc($dc); $graphics.Dispose() }
                try { $bitmap.Save((Join-Path $EvidenceDirectory $Name), [Drawing.Imaging.ImageFormat]::Png) }
                finally { $bitmap.Dispose() }
            }
            $takeoverStage = 'real confirmation cancellation'
            Open-TakeoverConfirmation
            Start-Sleep -Milliseconds 600
            Save-OwnedScreenshot 'takeover-confirmation.png'
            # Enter on the first/default Cancel choice must not affect ownership.
            Send-OwnedKeys '{ENTER}'
            Start-Sleep -Milliseconds 500
            Assert ($otherOwner.State -eq 'Ready') 'Default real confirmation choice does not evict other owner'
            $takeoverStage = 'real confirmed reconnect'
            Open-TakeoverConfirmation
            Start-Sleep -Milliseconds 400
            Send-OwnedKeys '{DOWN}'
            Send-OwnedKeys '{ENTER}'
            Wait-Condition { $otherOwner.State -eq 'Displaced' } | Out-Null
            Assert $true 'Explicit real GUI reconnect confirmation displaces the other owner'
            Wait-Condition {
                $rows = @(Get-Panes | Where-Object { $_.tab_title -eq 'Remote work' })
                if ($rows.Count -ne 1) { return $false }
                $text = Invoke-WezboxNative "$WeztermDirectory/wezterm.exe" @('--config-file', $config,
                    'cli', '--no-auto-start', 'get-text', '--pane-id', "$($rows[0].pane_id)")
                $text.Contains($marker)
            } | Out-Null
            Assert $true 'Confirmed takeover reattaches the existing remote shell transcript'
            Assert (-not (Test-Path "$directory/interactive-displaced.json")) 'Confirmed takeover clears persisted local displacement marker'
            Assert-WindowTitle 'WezBox [Work] — Remote work'
            Save-OwnedScreenshot 'takeover-reconnected.png'
        }
    }
    Stop-Process -Id $connector.Id
    $connector.WaitForExit()
    Assert ($gui.WaitForExit(10000)) 'Explicit connector stop ends its owned GUI'
    $modeLabel = if ($Kettlebridge) { 'Kettlebridge with fake approval/service boundary' } else { 'legacy fixture' }
    $scenario = if ($TakeoverOnly) { 'ownership displacement, visible reason, no automatic reclaim, live mux preserved' }
        else { 'named-pipe bridge, retained GUI, >60-second outage and remote shell preservation' }
    Write-Host "PASS: $script:checks checks ($modeLabel): $scenario"
}
catch {
    Write-Host "Reconnect test failure: $($_.Exception.Message)"
    if (Get-Variable takeoverStage -ErrorAction SilentlyContinue) { Write-Host "Takeover stage: $takeoverStage"; Write-Host ($_.ScriptStackTrace) }
    # Distinguish process exit from a changed HWND without masking the original failure.
    try {
        if ($gui) {
            $gui.Refresh()
            $expectedWindow = Get-Variable window -ValueOnly -ErrorAction SilentlyContinue
            Write-Host ("GUI pid={0}, exited={1}, expected HWND={2}, actual HWND={3}, title='{4}'" -f
                $gui.Id, $gui.HasExited, $expectedWindow, $gui.MainWindowHandle, $gui.MainWindowTitle)
            if ($gui.HasExited) { Write-Host "GUI exit code: $($gui.ExitCode)" }
        }
        if ($connector) {
            $connector.Refresh()
            Write-Host "Connector pid=$($connector.Id), exited=$($connector.HasExited)"
            if ($connector.HasExited) { Write-Host "Connector exit code: $($connector.ExitCode)" }
        }
    }
    catch { Write-Host "Could not collect process diagnostics: $($_.Exception.Message)" }
    foreach ($name in @('presence.json', 'connect.stderr.log')) {
        $path = "$directory\$name"
        if (Test-Path $path) { Write-Host "$name : $(Read-WezboxSharedText $path)" }
    }
    if ($gui -and -not $gui.HasExited) {
        Write-Host (Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @('--config-file', $config,
            'cli', '--no-auto-start', 'get-text', '--pane-id', '0'))
    }
    throw
}
finally {
    if ((Get-Variable previousForeground -ErrorAction SilentlyContinue) -and
        [WezboxTakeoverKeys]::GetForegroundWindow() -eq $window) {
        [void][WezboxTakeoverKeys]::SetForegroundWindow($previousForeground)
    }
    if ($otherOwner) { $otherOwner.Dispose() }
    if ($gateway) { $gateway.Dispose() }
    if ($requestLock) { $requestLock.Dispose() }
    if ($resultLock) { $resultLock.Dispose() }
    $env:WEZTERM_UNIX_SOCKET = $originalSocket
    $env:USER = $originalUser
    $env:WEZBOX_TEST_TARGET = $originalTarget
    $env:WEZBOX_TEST_LOGGED_OUT = $originalLoggedOut
    $env:WEZBOX_TEST_STALL_FILE = $originalStallFile
    foreach ($process in @($connector, $gui, $tunnel, $server)) {
        if ($process) {
            if (-not $process.HasExited) { Stop-Process -Id $process.Id -ErrorAction SilentlyContinue }
            $process.WaitForExit(10000) | Out-Null
            $process.Dispose()
        }
    }
    for ($attempt = 0; (Test-Path $scratch); $attempt++) {
        try { Remove-Item -LiteralPath $scratch -Recurse -Force; break }
        catch {
            if ($attempt -ge 99) { throw }
            Start-Sleep -Milliseconds 100
        }
    }
}
