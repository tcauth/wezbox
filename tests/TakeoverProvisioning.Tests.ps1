[CmdletBinding()]
param([string]$SourceRoot = (Split-Path $PSScriptRoot -Parent))

# Standalone provisioning tests: owned scratch files and mocked host/tools/tasks only.
# Safe on ARM64 laptops; this deliberately does not run the Windows x64 host suite.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$checks = 0
function Assert([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:checks++
}
function Assert-Throws([scriptblock]$Action, [string]$Expected) {
    $message = ''
    try { & $Action | Out-Null } catch { $message = $_.Exception.Message }
    Assert ($message.Contains($Expected)) "Expected refusal '$Expected' ($message)"
}
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('wezbox-takeover-provisioning-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($scratch) | Out-Null
Import-Module "$SourceRoot/lib/Wezbox.psm1" -Force -DisableNameChecking
try {
    foreach ($file in @('setup-devbox.ps1', 'install.ps1', 'lib/Wezbox.psm1', 'tests/TakeoverProvisioning.Tests.ps1')) {
        $errors = $null
        [Management.Automation.Language.Parser]::ParseFile((Join-Path $SourceRoot $file), [ref]$null, [ref]$errors) | Out-Null
        Assert ($errors.Count -eq 0) "PowerShell parses $file ($errors)"
    }
    Assert ((Get-Command "$SourceRoot/setup-devbox.ps1").Parameters.ContainsKey('SingleInteractiveClient')) 'Host setup exposes opt-in switch'
    Assert ((Get-Command Install-WezboxHost).Parameters.ContainsKey('SingleInteractiveClient')) 'Host module exposes opt-in switch'
    $runtime = (Get-Command Install-WezboxRuntime).ScriptBlock.ToString()
    Assert ($runtime.Contains("'Ownership.cs'")) 'Runtime installer deploys ownership transport source'

    $module = Get-Module Wezbox
    & $module {
        param($Scratch, $Source, [scriptblock]$Check)
        # A cached module's session state does not inherit helper functions from
        # the caller's current script scope. Pass the assertion explicitly.
        function Assert([bool]$Condition, [string]$Message) { & $Check $Condition $Message }
        function Assert-Throws([scriptblock]$Action, [string]$Expected) {
            $message = ''
            try { & $Action | Out-Null } catch { $message = $_.Exception.Message }
            Assert ($message.Contains($Expected)) "Expected refusal '$Expected' ($message)"
        }
        $script:fake = @{
            mutations = 0; tools = 0; runtime = 0; certs = 0; taskRunning = $false
            active = @(); tunnels = @{}; registered = 0; started = 0; payload = $null
        }
        $realCertificates = (Get-Command New-WezboxCertificates).ScriptBlock
        $realRegister = (Get-Command Register-WezboxTasks).ScriptBlock
        function script:Assert-WezboxPlatformCapability { }
        function script:Assert-WezboxLaptopSetup { }
        function script:Initialize-WezboxRoot {
            param($InstallRoot)
            $script:fake.mutations++
            foreach ($name in @('', 'profiles', 'exports')) { [IO.Directory]::CreateDirectory((Join-Path $InstallRoot $name)) | Out-Null }
        }
        function script:Protect-WezboxDirectory {
            param($Path)
            $script:fake.mutations++
            [IO.Directory]::CreateDirectory($Path) | Out-Null
        }
        function script:Get-WezboxTools {
            $script:fake.tools++; $script:fake.mutations++
            return @{ directory = "$Scratch/fake-tools"; version = (Get-Content "$Source/dependencies.json" -Raw | ConvertFrom-Json).wezterm.version
                devtunnel = 'fake-devtunnel'; pwsh = 'fake-pwsh' }
        }
        function script:Assert-WezboxTunnelLogin { }
        function script:Install-WezboxRuntime { $script:fake.runtime++; $script:fake.mutations++ }
        function script:New-WezboxCertificates {
            param($Directory, $Username)
            $script:fake.certs++; $script:fake.mutations++
            & $realCertificates $Directory $Username
        }
        function script:Register-WezboxTasks { $script:fake.registered++ }
        function script:Get-ScheduledTask {
            param($TaskName)
            $name = ($TaskName -split '-')[-2]
            return @{ State = $(if ($script:fake.taskRunning) { 'Running' } else { 'Ready' })
                Description = "Wezbox managed profile: $(Join-Path $Scratch "host/profiles/$name/profile.json")" }
        }
        function script:Start-ScheduledTask { $script:fake.started++ }
        function script:Test-WezboxPort { param($Port); return $Port -in $script:fake.active }
        function script:Invoke-WezboxNative {
            param($Executable, $Arguments)
            switch ($Arguments[0]) {
                'create' {
                    $id = "$($Arguments[1]).usw2"
                    $script:fake.tunnels[$id] = 0
                    return (@{ tunnel = @{ tunnelId = $id } } | ConvertTo-Json -Depth 5)
                }
                'show' {
                    $port = $script:fake.tunnels[$Arguments[1]]
                    return (@{ tunnel = @{ accessControl = @(); ports = @(if ($port) { @{ portNumber = $port } }); hostConnections = 1 } } | ConvertTo-Json -Depth 6)
                }
                'port' {
                    $port = [int]$Arguments[4]
                    $script:fake.tunnels[$Arguments[2]] = $port
                    $script:fake.active += $port
                    return '{}'
                }
                'access' { return '{"accessControlEntries":[]}' }
                default { throw "Unexpected native operation: $($Arguments[0])" }
            }
        }
        $hostRoot = Join-Path $Scratch 'host'
        $password = ConvertTo-SecureString 'test-only-long-passphrase' -AsPlainText -Force
        $common = @{ InstallRoot = $hostRoot; SourceRoot = $Source; PairingPassword = $password }
        Install-WezboxHost @common -Name Legacy -Port 19879
        $legacyPath = Join-Path $hostRoot 'profiles/Legacy/profile.json'
        $legacy = Get-Content $legacyPath -Raw | ConvertFrom-Json
        Assert (-not $legacy.PSObject.Properties['singleInteractiveClient'] -and -not $legacy.PSObject.Properties['muxPort']) 'Default provisioning retains legacy profile shape'
        Assert ([IO.File]::ReadAllText("$hostRoot/profiles/Legacy/wezterm.lua").Contains("127.0.0.1:19879")) 'Default mux still binds advertised port'
        $legacyPayload = Unprotect-WezboxPairing (Get-Content "$hostRoot/exports/Legacy.wezbox" -Raw | ConvertFrom-Json) $password
        Assert ($legacyPayload.schema -eq 1 -and -not $legacyPayload.PSObject.Properties['singleInteractiveClient']) 'Default pairing remains legacy schema 1 without added metadata'
        Assert-WezboxPairing $legacyPayload $legacy.weztermVersion
        Install-WezboxHost @common -Name Legacy
        $legacy = Get-Content $legacyPath -Raw | ConvertFrom-Json
        Assert (-not $legacy.PSObject.Properties['singleInteractiveClient'] -and -not $legacy.PSObject.Properties['muxPort']) 'Default legacy rerun never opts in implicitly'

        Install-WezboxHost @common -Name Enabled -Port 19880 -SingleInteractiveClient
        $enabledPath = Join-Path $hostRoot 'profiles/Enabled/profile.json'
        $enabled = Get-Content $enabledPath -Raw | ConvertFrom-Json
        Assert ($enabled.singleInteractiveClient -is [bool] -and $enabled.singleInteractiveClient) 'Opt-in persists a true boolean'
        Assert ($enabled.port -eq 19880 -and $enabled.muxPort -ne $enabled.port -and $enabled.muxPort -gt 0 -and $enabled.muxPort -le 65535) 'Enabled host retains advertised port and separate allocated backend port'
        Assert (-not (Test-WezboxPort $enabled.muxPort)) 'Backend allocation is not an already active mocked listener'
        $config = [IO.File]::ReadAllText("$hostRoot/profiles/Enabled/wezterm.lua")
        Assert ($config.Contains("127.0.0.1:$($enabled.muxPort)") -and -not $config.Contains('127.0.0.1:19880')) 'Enabled native mux config binds backend, not advertised gateway port'
        $enabledPayload = Unprotect-WezboxPairing (Get-Content "$hostRoot/exports/Enabled.wezbox" -Raw | ConvertFrom-Json) $password
        Assert ($enabledPayload.schema -eq 1 -and $enabledPayload.singleInteractiveClient -is [bool] -and $enabledPayload.singleInteractiveClient) 'Opt-in pairing adds boolean without schema change'
        Assert-WezboxPairing $enabledPayload $enabled.weztermVersion
        $backend = $enabled.muxPort
        $script:fake.taskRunning = $true
        Install-WezboxHost @common -Name Enabled
        Install-WezboxHost @common -Name Enabled -SingleInteractiveClient:$false
        $enabled = Get-Content $enabledPath -Raw | ConvertFrom-Json
        Assert ($enabled.singleInteractiveClient -and $enabled.muxPort -eq $backend) 'Omitted and explicitly false flags never downgrade existing opt-in or replace backend'

        foreach ($taskOnly in @($false, $true)) {
            $script:fake.active = if ($taskOnly) { @() } else { @(19879) }
            $script:fake.taskRunning = $taskOnly
            $before = $script:fake.mutations
            $hashes = @(Get-ChildItem "$hostRoot/profiles/Legacy" -Recurse -File | ForEach-Object { (Get-FileHash $_.FullName).Hash }) -join '|'
            Assert-Throws { Install-WezboxHost @common -Name Legacy -SingleInteractiveClient } 'Cannot enable -SingleInteractiveClient'
            Assert ($script:fake.mutations -eq $before) 'Live legacy conversion refuses before root/tools/runtime/certificate mutation'
            Assert (((@(Get-ChildItem "$hostRoot/profiles/Legacy" -Recurse -File | ForEach-Object { (Get-FileHash $_.FullName).Hash })) -join '|') -ceq $hashes) 'Refused conversion preserves profile, config and every certificate byte'
        }
        $script:fake.taskRunning = $false
        $script:fake.active = @(19879, 19880) # setup readiness only; clear for conversion preflight below
        $key = [IO.File]::ReadAllText("$hostRoot/profiles/Legacy/certs/client-key.pem")
        $script:fake.active = @(19880)
        # A stopped legacy profile may convert; readiness is simulated after task start.
        function script:Start-ScheduledTask { $script:fake.started++; $script:fake.active += 19879 }
        Install-WezboxHost @common -Name Legacy -SingleInteractiveClient
        $converted = Get-Content $legacyPath -Raw | ConvertFrom-Json
        Assert ($converted.singleInteractiveClient -and $converted.muxPort -ne 19879) 'Stopped legacy PSCustomObject upgrades additively'
        Assert ([IO.File]::ReadAllText("$hostRoot/profiles/Legacy/certs/client-key.pem") -ceq $key) 'Stopped-host conversion retains existing client identity'

        foreach ($value in @($true, $false)) {
            $candidate = $enabledPayload | ConvertTo-Json -Depth 10 | ConvertFrom-Json
            $candidate.singleInteractiveClient = $value
            Assert-WezboxPairing $candidate $enabled.weztermVersion
            Assert $true 'Pairing accepts true and false boolean metadata'
        }
        foreach ($value in @('true', 'false', 1, 0, $null, @(), @{})) {
            $candidate = $enabledPayload | ConvertTo-Json -Depth 10 | ConvertFrom-Json
            $candidate.singleInteractiveClient = $value
            Assert-Throws { Assert-WezboxPairing $candidate $enabled.weztermVersion } 'expected a boolean'
        }
        $tablePayload = @{}
        foreach ($property in $enabledPayload.PSObject.Properties) { $tablePayload[$property.Name] = $property.Value }
        Assert-WezboxPairing $tablePayload $enabled.weztermVersion
        $tablePayload.singleInteractiveClient = 'true'
        Assert-Throws { Assert-WezboxPairing $tablePayload $enabled.weztermVersion } 'expected a boolean'
        foreach ($name in @('Enabled', 'Legacy')) {
            Install-WezboxLaptop -Name $name -PairingFile "$hostRoot/exports/$name.wezbox" -InstallRoot "$Scratch/laptop" -SourceRoot $Source -PairingPassword $password -NoConnect
            $laptop = Get-Content "$Scratch/laptop/profiles/$name/profile.json" -Raw | ConvertFrom-Json
            Assert ($laptop.singleInteractiveClient -is [bool] -and $laptop.singleInteractiveClient) 'Laptop retains additive pairing ownership metadata'
        }
        Save-WezboxJson "$Scratch/legacy.wezbox" (Protect-WezboxPairing $legacyPayload $password)
        Install-WezboxLaptop -Name Old -PairingFile "$Scratch/legacy.wezbox" -InstallRoot "$Scratch/laptop" -SourceRoot $Source -PairingPassword $password -NoConnect
        $old = Get-Content "$Scratch/laptop/profiles/Old/profile.json" -Raw | ConvertFrom-Json
        Assert (-not $old.PSObject.Properties['singleInteractiveClient']) 'Laptop still accepts and preserves legacy pairing shape'

        # Exercise the actual task registration loop with entirely mocked task cmdlets.
        function script:New-ScheduledTaskPrincipal { return @{} }
        function script:New-ScheduledTaskTrigger { return @{} }
        function script:New-ScheduledTaskSettingsSet { return @{} }
        function script:New-ScheduledTaskAction { return @{} }
        function script:Register-ScheduledTask { throw 'Running task must not be re-registered' }
        $script:fake.taskRunning = $true
        & $realRegister $enabled $enabledPath $hostRoot
        Assert $true 'Running managed tasks are skipped, not replaced or stopped'
    } $scratch $SourceRoot ${function:Assert}

    # Bootstrap forwarding tests use inert setup fixtures, never a real install.
    $checkout = Join-Path $scratch 'bootstrap'
    [IO.Directory]::CreateDirectory($checkout) | Out-Null
    Copy-Item "$SourceRoot/install.ps1" "$checkout/install.ps1"
    $state = @{ runs = @() }
    $oldSetup = @'
[CmdletBinding()]
param([string]$Name, [string]$InstallRoot, [int]$Port)
$state.runs += ,$PSBoundParameters
'@
    [IO.File]::WriteAllText("$checkout/setup-devbox.ps1", $oldSetup)
    & "$checkout/install.ps1" -Role DevBox -Name Work
    & "$checkout/install.ps1" -Role DevBox -SingleInteractiveClient:$false
    Assert ($state.runs.Count -eq 2 -and $state.runs[1].Count -eq 0) 'Feature-off bootstrap remains compatible with old source, including explicit false'
    Assert-Throws { & "$checkout/install.ps1" -Role DevBox -SingleInteractiveClient } 'Selected source does not support -SingleInteractiveClient'
    Assert ($state.runs.Count -eq 2) 'Unsupported opt-in fails before executing old setup'
    Assert-Throws { & "$checkout/install.ps1" -Role Laptop -SingleInteractiveClient } '-SingleInteractiveClient is not supported for -Role Laptop'
    $newSetup = $oldSetup.Replace('[int]$Port)', '[int]$Port, [switch]$SingleInteractiveClient)')
    [IO.File]::WriteAllText("$checkout/setup-devbox.ps1", $newSetup)
    & "$checkout/install.ps1" -Role DevBox -Name Work -SingleInteractiveClient
    Assert ($state.runs[-1].Count -eq 2 -and $state.runs[-1].SingleInteractiveClient) 'Bootstrap forwards enabled opt-in and only explicitly requested approved options'

    # Ensure setup's preflight precedes the bootstrap that can write tools/root.
    $setupText = [IO.File]::ReadAllText("$SourceRoot/setup-devbox.ps1")
    Assert ($setupText.IndexOf('Assert-WezboxHostTakeoverAvailable') -lt $setupText.IndexOf('Enter-WezboxPowerShell')) 'Setup refuses running-host conversion before bootstrap mutations'
    Write-Host "PASS: $checks takeover provisioning checks (mocked host; no services or tools installed)."
}
finally {
    Remove-Module Wezbox -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}
