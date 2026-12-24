[CmdletBinding()]
param(
    [string]$PairingFile,
    [string]$Name,
    [string]$InstallRoot,
    [Security.SecureString]$PairingPassword,
    [switch]$NoConnect,
    [switch]$Kettlebridge,
    [string]$Broker,
    [switch]$PhoneSelect
)

$ErrorActionPreference = 'Stop'
if ($PhoneSelect -and -not $Kettlebridge) { throw '-PhoneSelect requires -Kettlebridge.' }
. "$PSScriptRoot/lib/Bootstrap.ps1"
Assert-WezboxLaptopSetup -Kettlebridge:$Kettlebridge -NoConnect:$NoConnect
if (-not $InstallRoot) { $InstallRoot = Get-WezboxDefaultRoot }
Enter-WezboxPowerShell -Script $PSCommandPath -Parameters $PSBoundParameters -InstallRoot $InstallRoot -Role Laptop
Import-Module "$PSScriptRoot/lib/Wezbox.psm1" -Force -DisableNameChecking
if ($Kettlebridge) {
    Import-Module "$PSScriptRoot\lib\Kettlebridge.psm1" -Force -DisableNameChecking
    Install-WezboxKettlebridgeLaptop -Name $Name -Broker $Broker -InstallRoot $InstallRoot -SourceRoot $PSScriptRoot -NoConnect:$NoConnect -PhoneSelect:$PhoneSelect
    return
}
if ($Broker) { throw '-Broker requires -Kettlebridge.' }
Install-WezboxLaptop -PairingFile $PairingFile -Name $Name -InstallRoot $InstallRoot -SourceRoot $PSScriptRoot -PairingPassword $PairingPassword -NoConnect:$NoConnect
