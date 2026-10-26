[CmdletBinding()]
param(
    [string]$PairingFile,
    [string]$Name,
    [string]$InstallRoot = "$env:LOCALAPPDATA\Wezbox",
    [Security.SecureString]$PairingPassword,
    [switch]$NoConnect
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\lib\Bootstrap.ps1"
Enter-WezboxPowerShell -Script $PSCommandPath -Parameters $PSBoundParameters -InstallRoot $InstallRoot
Import-Module "$PSScriptRoot\lib\Wezbox.psm1" -Force -DisableNameChecking
Install-WezboxLaptop -PairingFile $PairingFile -Name $Name -InstallRoot $InstallRoot -SourceRoot $PSScriptRoot -PairingPassword $PairingPassword -NoConnect:$NoConnect
