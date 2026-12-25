[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
Import-Module "$source/lib/Kettlebridge.psm1" -Force -DisableNameChecking
$script:checks = 0
function Assert([bool]$Value, [string]$Message) { if (-not $Value) { throw "FAIL: $Message" }; $script:checks++ }

# Profile identity is the target name, not the broker. Jarvis already exists
# on a broker; a phone-selected Friday target on the same broker is a new
# profile and must be created, reusing installation-wide laptop tools.
$root = Join-Path ([IO.Path]::GetTempPath()) ('wezbox-profile-' + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory (Join-Path $root 'profiles/Jarvis/kettlebridge') -Force | Out-Null
    @{ wezterm = @{ version = 'test-version' } } | ConvertTo-Json |
        Set-Content -LiteralPath (Join-Path $root 'dependencies.json')
    @{
        schema = 1; role = 'laptop'; authMode = 'kettlebridge'; name = 'Jarvis'; target = 'Jarvis'
        broker = 'https://broker.example.devtunnels.ms'; weztermVersion = 'test-version'
        weztermDirectory = 'C:\tools\wezterm'; devtunnel = 'C:\tools\devtunnel.exe'; pwsh = 'C:\tools\pwsh.exe'
        config = 'C:\profiles\Jarvis\kettlebridge\gui\wezterm.lua'; tunnelId = 'tunnel'; port = 1234
    } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $root 'profiles/Jarvis/kettlebridge/profile.json')

    $created = Get-WezboxKettlebridgeProfile $root 'Friday' 'https://broker.example.devtunnels.ms'
    Assert ($created.profile.name -ceq 'Friday') 'New Friday profile created on the same broker as Jarvis'
    Assert ($created.profile.target -ceq 'Friday') 'Friday profile target is Friday'
    Assert ($created.profile.broker -ceq 'https://broker.example.devtunnels.ms') 'Friday profile keeps the selected broker'
    Assert ($created.profile.pwsh -ceq 'C:\tools\pwsh.exe') 'Laptop tools reused from the existing Jarvis profile'
    Assert (Test-Path -LiteralPath (Join-Path $root 'profiles/Friday/kettlebridge/profile.json')) 'Friday profile persisted'
    Assert (Test-Path -LiteralPath (Join-Path $root 'laptop-tools.json')) 'Installation-wide laptop tools persisted for future profiles'
    $jarvis = Get-Content -LiteralPath (Join-Path $root 'profiles/Jarvis/kettlebridge/profile.json') -Raw | ConvertFrom-Json
    Assert ($jarvis.target -ceq 'Jarvis' -and $jarvis.tunnelId -ceq 'tunnel') 'Existing Jarvis profile untouched'

    # Same name on a different broker is still rejected by the bootstrap
    # caller; creating a profile with no tools anywhere still fails closed.
    $empty = Join-Path $root 'empty'
    New-Item -ItemType Directory $empty | Out-Null
    Copy-Item -LiteralPath (Join-Path $root 'dependencies.json') -Destination (Join-Path $empty 'dependencies.json')
    $failed = $false
    try { Get-WezboxKettlebridgeProfile $empty 'Friday' 'https://broker.example.devtunnels.ms' | Out-Null }
    catch { $failed = $_.Exception.Message -match 'Install prerequisites first' }
    Assert $failed 'No existing laptop tools still requires prerequisite setup'
}
finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host "PASS: $script:checks kettlebridge profile checks"
