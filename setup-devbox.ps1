[CmdletBinding()]
param(
    [string]$Name,
    [ValidateRange(0, 65535)][int]$Port = 0,
    [string]$InstallRoot = "$env:LOCALAPPDATA\Wezbox",
    [switch]$SingleInteractiveClient,
    [Security.SecureString]$PairingPassword
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\Bootstrap.ps1"
# Refuse live legacy-host conversion before bootstrap tool/root writes as well.
if ($SingleInteractiveClient) {
    if (-not $Name) { $Name = Read-Host 'Name for this DevBox (for example, Work)'; $PSBoundParameters['Name'] = $Name }
    Import-Module "$PSScriptRoot\lib\Wezbox.psm1" -Force -DisableNameChecking
    Assert-WezboxHostTakeoverAvailable -Name $Name -InstallRoot $InstallRoot -SingleInteractiveClient
}
Enter-WezboxPowerShell -Script $PSCommandPath -Parameters $PSBoundParameters -InstallRoot $InstallRoot -Role DevBox
Import-Module "$PSScriptRoot\lib\Wezbox.psm1" -Force -DisableNameChecking
Install-WezboxHost -Name $Name -Port $Port -InstallRoot $InstallRoot -SourceRoot $PSScriptRoot -PairingPassword $PairingPassword -SingleInteractiveClient:$SingleInteractiveClient
