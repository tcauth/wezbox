#Requires -Version 7.4
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ProfilePath,
    [Parameter(Mandatory)][ValidateSet(0, 8)][int]$StackReserveMiB
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne 'Win32NT' -or
    [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() -ne 'X64') {
    throw 'The mux stack workaround supports Windows x64 only.'
}
Import-Module "$PSScriptRoot\lib\Wezbox.psm1" -Force -DisableNameChecking
. "$PSScriptRoot\lib\MuxStack.ps1"
Set-WezboxMuxStack -ProfilePath $ProfilePath -StackReserveMiB $StackReserveMiB -SourceRoot $PSScriptRoot
Write-Host 'Selection saved for the next mux start (including automatic recovery). No running mux was changed.'
