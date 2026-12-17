[CmdletBinding()]
param(
    [string]$Name,
    [ValidateRange(0, 65535)][int]$Port = 0,
    [string]$InstallRoot = "$env:LOCALAPPDATA\Wezbox",
    [Security.SecureString]$PairingPassword
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\Bootstrap.ps1"
Enter-WezboxPowerShell -Script $PSCommandPath -Parameters $PSBoundParameters -InstallRoot $InstallRoot -Role DevBox
Import-Module "$PSScriptRoot\lib\Wezbox.psm1" -Force -DisableNameChecking
Install-WezboxHost -Name $Name -Port $Port -InstallRoot $InstallRoot -SourceRoot $PSScriptRoot -PairingPassword $PairingPassword
