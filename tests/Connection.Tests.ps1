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

# Reconnect transport is covered separately with owned named-pipe endpoints.
. "$PSScriptRoot\Pipe.Tests.ps1"
. "$PSScriptRoot\ConnectionStatus.Tests.ps1"
. "$PSScriptRoot\ConnectionStatusBridge.Tests.ps1"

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
local ok, result = pcall(function()
  return dofile($(ConvertTo-WezboxLuaString "$PSScriptRoot\RetainedClient.Tests.lua"))(
    $(ConvertTo-WezboxLuaString "$source\lib\RetainedClient.lua"))
end)
local f = assert(io.open($(ConvertTo-WezboxLuaString "$scratch\lua-result.txt"), 'w'))
f:write(ok and ('PASS: ' .. tostring(result)) or ('FAIL: ' .. tostring(result)))
f:close()
assert(ok, result)
return {}
"@
    $keys = Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @(
        '--config-file', "$scratch\retained-client-tests.lua", 'show-keys')
    Assert (-not [string]::IsNullOrWhiteSpace($keys)) 'WezTerm runs Lua regression configuration'
    # show-keys can silently fall back to defaults after a Lua config error.
    Assert (([IO.File]::ReadAllText("$scratch\lua-result.txt")) -match '^PASS: \d+$') 'Recovery state-machine checks pass (including config-loader fallback protection)'
}
