Add-Type -Path "$source\lib\Connection.cs"
Add-Type -Path "$PSScriptRoot\ConnectionFixture.cs"
$first = [WezboxTestEcho]::new()
$second = [WezboxTestEcho]::new()
$forwarder = [WezboxConnection]::new($first.Port)
$tcp = $null
try {
    $frontend = $forwarder.Port
    $tcp = [Net.Sockets.TcpClient]::new('127.0.0.1', $frontend)
    $tcp.ReceiveTimeout = 5000
    $stream = $tcp.GetStream()
    $message = [Text.Encoding]::UTF8.GetBytes('before idle')
    $stream.Write($message)
    $received = [byte[]]::new($message.Length)
    $stream.ReadExactly($received)
    Assert ([Text.Encoding]::UTF8.GetString($received) -eq 'before idle') 'Forwarder preserves bytes'
    Start-Sleep -Milliseconds 3200
    $stream.Write($message)
    $stream.ReadExactly($received)
    Assert ([Text.Encoding]::UTF8.GetString($received) -eq 'before idle') 'Live forwarding has no connect-timeout idle limit'
    $forwarder.SetTarget(0, $true)
    Assert ($stream.ReadByte() -eq -1) 'Disconnecting a tunnel releases its old streams'
    $tcp.Dispose()
    $tcp = $null
    $forwarder.SetTarget($second.Port, $false)
    $tcp = [Net.Sockets.TcpClient]::new('127.0.0.1', $frontend)
    $tcp.ReceiveTimeout = 5000
    $stream = $tcp.GetStream()
    $stream.Write($message)
    $stream.ReadExactly($received)
    Assert ([Text.Encoding]::UTF8.GetString($received) -eq 'before idle') 'Same frontend follows a changed tunnel port'
    Assert-Throws { $forwarder.SetTarget(65536, $false) } 'Reject invalid forwarding target'
}
finally {
    if ($tcp) { $tcp.Dispose() }
    $forwarder.Dispose()
    $first.Dispose()
    $second.Dispose()
}
Assert (-not (Test-WezboxPort $frontend)) 'Forwarder disposal leaves no listener'
Assert ((Get-WezboxForwardedPort (
    "Forwarding from 127.0.0.1:9880 to host port 9879.`nForwarding from 127.0.0.1:9881 to host port 9879."
) 9879) -eq 9881) 'Use the latest forwarding address after recovery'
Assert ((Get-WezboxForwardedPort (
    "Forwarding from 127.0.0.1:9880 to host port 9879.`nConnection to client tunnel relay lost"
) 9879) -eq 0) 'Lost relay is not reusable'
Assert ((Get-WezboxForwardedPort (
    "Forwarding from 127.0.0.1:9880 to host port 9879.`nConnection to client tunnel relay lost`nConnection to client tunnel relay restored"
) 9879) -eq 9880) 'Restored relay is reusable'
Write-WezboxText "$scratch\state.json" '{incomplete'
Assert ($null -eq (Read-WezboxClientState "$scratch\state.json")) 'Incomplete IPC does not close the connector'
Assert ($null -eq (Read-WezboxClientState "$scratch\missing-state.json")) 'Atomic IPC replacement gap does not close the connector'
Save-WezboxJson "$scratch\state.json" @{ request = 0 }
$readLock = [WezboxTestReadLock]::new("$scratch\state.json", 100)
try {
    Save-WezboxJson "$scratch\state.json" @{ request = 1 }
    Assert ((Read-WezboxClientState "$scratch\state.json").request -eq 1) 'IPC replacement recovers from a reader denying rename access'
}
finally { $readLock.Dispose() }

$clientRoot = "$scratch\ipc-client"
$clientDirectory = "$clientRoot\profiles\Work"
$clientProcess = $null
$clientEcho = [WezboxTestEcho]::new()
$originalTarget = $env:WEZBOX_TEST_TARGET
function Wait-ClientState {
    param([scriptblock]$Condition)
    for ($i = 0; $i -lt 100; $i++) {
        $value = & $Condition
        if ($value) { return $value }
        if ($clientProcess -and $clientProcess.HasExited) { throw 'Test connector exited unexpectedly.' }
        Start-Sleep -Milliseconds 100
    }
    throw 'Test client state did not become ready.'
}
try {
    $env:WEZBOX_TEST_TARGET = [string]$clientEcho.Port
    [IO.Directory]::CreateDirectory("$clientRoot\tools") | Out-Null
    [IO.Directory]::CreateDirectory("$clientRoot\lib") | Out-Null
    [IO.Directory]::CreateDirectory($clientDirectory) | Out-Null
    Copy-Item "$source\lib\*" "$clientRoot\lib"
    $runtimePath = "$clientRoot\lib\Invoke-Wezbox.ps1"
    $runtimeText = [IO.File]::ReadAllText($runtimePath)
    $runtimeText = $runtimeText.Replace('[WezboxConnection]::IsForeground($gui.Id)',
        "(Test-Path '$clientDirectory\focused')")
    Write-WezboxText $runtimePath $runtimeText
    $fake = "$clientRoot\tools\wezterm-gui.exe"
    Invoke-WezboxNative "$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe" @(
        '/nologo', '/target:exe', "/out:$fake", "$PSScriptRoot\ConnectionFixture.cs") | Out-Null
    Save-WezboxJson "$clientDirectory\profile.json" @{
        name = 'Work'; role = 'laptop'; port = 9879; tunnelId = 'test'
        devtunnel = $fake; pwsh = $shell; weztermDirectory = "$clientRoot\tools"
        config = "$clientDirectory\wezterm.lua"
    }
    $clientProcess = Start-TestProcess $shell @(
        '-NoProfile', '-File', "$clientRoot\lib\Invoke-Wezbox.ps1", 'Work')
    $resultFile = "$clientDirectory\reconnect-result.json"
    Wait-ClientState { Read-WezboxClientState $resultFile } | Out-Null
    $resultLock = [IO.FileStream]::new($resultFile, 'Open', 'Read', [IO.FileShare]::Read)
    try {
        Save-WezboxJson "$clientDirectory\reconnect.json" @{ request = 1; restart = $false }
        Start-Sleep -Seconds 1
        Assert (-not $clientProcess.HasExited) 'Prolonged result-file contention does not stop an inactive connector'
        Assert ((Read-WezboxClientState $resultFile).request -eq 0) 'Locked result keeps its last complete JSON'
    }
    finally { $resultLock.Dispose() }
    $inactive = Wait-ClientState {
        $value = Read-WezboxClientState $resultFile
        if ($value -and $value.request -eq 1) { return $value }
    }
    Assert $inactive.inactive 'Pending inactive result is published after unlock without another request'
    $resultLock = [IO.FileStream]::new($resultFile, 'Open', 'Read', [IO.FileShare]::Read)
    try {
        $oldPort = Get-WezboxForwardedPort (Read-WezboxSharedText "$clientDirectory\connect.stdout.log") 9879
        Write-WezboxText "$clientDirectory\focused" '1'
        Save-WezboxJson "$clientDirectory\reconnect.json" @{ request = 2; restart = $true }
        $recoveredPort = Wait-ClientState {
            $port = Get-WezboxForwardedPort (Read-WezboxSharedText "$clientDirectory\connect.stdout.log") 9879
            if ($port -and $port -ne $oldPort) { return $port }
        }
        Start-Sleep -Seconds 1
        Assert (-not $clientProcess.HasExited) 'Result contention after successful tunnel recovery does not stop the connector'
    }
    finally { $resultLock.Dispose() }
    $recovered = Wait-ClientState {
        $value = Read-WezboxClientState $resultFile
        if ($value -and $value.request -eq 2) { return $value }
    }
    Assert ($recovered.ok -and $recovered.restarted) 'Pending result preserves successful tunnel recovery'
    Assert ((Get-WezboxForwardedPort (Read-WezboxSharedText "$clientDirectory\connect.stdout.log") 9879) -eq $recoveredPort) 'Publishing pending state does not repeat tunnel recovery'
}
finally {
    $env:WEZBOX_TEST_TARGET = $originalTarget
    if ($clientProcess) {
        if (-not $clientProcess.HasExited) { Stop-Process -Id $clientProcess.Id }
        $clientProcess.WaitForExit(10000) | Out-Null
        $clientProcess.Dispose()
    }
    $clientEcho.Dispose()
}

Write-WezboxClientConfig "$scratch\retained.lua" $certs Work 19880 -PowerShell $shell `
    -ProfilePath "$scratch\profile with spaces.json"
if ($WeztermDirectory) {
    $keys = Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @('--config-file', "$scratch\retained.lua", 'show-keys')
    Assert (-not [string]::IsNullOrWhiteSpace($keys)) 'Actual WezTerm parses retained client configuration'
    Write-WezboxText "$scratch\window-title-tests.lua" @"
dofile($(ConvertTo-WezboxLuaString "$PSScriptRoot\WindowTitle.Tests.lua"))(
  $(ConvertTo-WezboxLuaString "$source\lib\RetainedClient.lua"))
return {}
"@
    $keys = Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @(
        '--config-file', "$scratch\window-title-tests.lua", 'show-keys')
    Assert (-not [string]::IsNullOrWhiteSpace($keys)) 'Window title formatter passes Lua regression tests'
    Write-WezboxText "$scratch\retained-client-tests.lua" @"
dofile($(ConvertTo-WezboxLuaString "$PSScriptRoot\RetainedClient.Tests.lua"))(
  $(ConvertTo-WezboxLuaString "$source\lib\RetainedClient.lua"))
return {}
"@
    $keys = Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @(
        '--config-file', "$scratch\retained-client-tests.lua", 'show-keys')
    Assert (-not [string]::IsNullOrWhiteSpace($keys)) 'Idle, focus-storm and asynchronous reconnect Lua regressions pass'
}
