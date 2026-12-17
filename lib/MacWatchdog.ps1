[CmdletBinding()]
param(
    [Parameter(Mandatory)][int]$OwnerPid,
    [Parameter(Mandatory)][long]$OwnerStarted,
    [Parameter(Mandatory)][int]$LauncherPid,
    [Parameter(Mandatory)][long]$LauncherStarted,
    [Parameter(Mandatory)][string]$EndpointRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Keep process identity, native group validation and the stop protocol in the
# standalone C# policy. This process must inherit the worker's session/group.
try {
    Add-Type -Path (Join-Path $PSScriptRoot 'ProcessJob.cs')
    [WezboxProcessJob]::RunMacWatchdog($OwnerPid, $OwnerStarted, $LauncherPid, $LauncherStarted, $EndpointRoot)
}
catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
