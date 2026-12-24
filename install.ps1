[CmdletBinding()]
param(
    [ValidateSet('DevBox', 'Laptop')][string]$Role,
    [ValidatePattern('^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')][string]$Repository = 'tcauth/wezbox',
    [ValidateNotNullOrEmpty()][ValidatePattern('^\S+$')][string]$Ref,
    [string]$Name,
    [string]$InstallRoot,
    [ValidateRange(0, 65535)][int]$Port,
    [string]$PairingFile,
    [switch]$NoConnect,
    [switch]$SingleInteractiveClient,
    [switch]$Kettlebridge,
    [string]$Broker
)

$ErrorActionPreference = 'Stop'
if (-not $Role) {
    $Role = Read-Host 'Install on DevBox or Laptop?'
    if ($Role -notin @('DevBox', 'Laptop')) { throw 'Choose DevBox or Laptop.' }
}
$setupParameters = @{}
$allowed = if ($Role -eq 'DevBox') { @('Name', 'InstallRoot', 'Port', 'SingleInteractiveClient') } else { @('Name', 'InstallRoot', 'PairingFile', 'NoConnect', 'Kettlebridge', 'Broker') }
foreach ($parameter in @('Name', 'InstallRoot', 'Port', 'PairingFile', 'NoConnect', 'SingleInteractiveClient', 'Kettlebridge', 'Broker')) {
    if ($PSBoundParameters.ContainsKey($parameter)) {
        if ($parameter -notin $allowed) { throw "-$parameter is not supported for -Role $Role." }
        # Do not send a new, disabled option to feature-off older releases.
        if ($parameter -eq 'SingleInteractiveClient' -and -not $SingleInteractiveClient) { continue }
        $setupParameters[$parameter] = $PSBoundParameters[$parameter]
    }
}
if ($PSBoundParameters.ContainsKey('Broker') -and -not $Kettlebridge) { throw '-Broker requires -Kettlebridge.' }
if ($Kettlebridge -and $PSBoundParameters.ContainsKey('PairingFile')) { throw '-PairingFile cannot be used with -Kettlebridge.' }

$entry = if ($Role -eq 'DevBox') { 'setup-devbox.ps1' } else { 'setup-laptop.ps1' }
$download = $PSBoundParameters.ContainsKey('Repository') -or $PSBoundParameters.ContainsKey('Ref')
$localSetup = if ($PSScriptRoot) { Join-Path $PSScriptRoot $entry }
$temporary = $null
try {
    if (-not $download -and $localSetup -and (Test-Path -LiteralPath $localSetup -PathType Leaf)) {
        $setup = $localSetup
        Write-Host "Installing $Role from local source '$PSScriptRoot'."
    }
    else {
        if (-not $download -and $PSScriptRoot -and @('setup-devbox.ps1', 'setup-laptop.ps1' | Where-Object { Test-Path -LiteralPath (Join-Path $PSScriptRoot $_) }).Count) {
            throw "Local source is missing $entry. Use a complete checkout or select -Repository/-Ref explicitly."
        }
        if ($Kettlebridge -and -not $PSBoundParameters.ContainsKey('Ref')) {
            throw '-Kettlebridge requires a current source checkout or an explicit -Ref supporting Kettlebridge; the default v0.1.0 download does not support it.'
        }
        $archiveRef = if ($Ref) { [Uri]::EscapeDataString($Ref) } else { 'refs/tags/v0.1.0' }
        Write-Host "Installing $Role from $Repository ($archiveRef)."
        $temporary = Join-Path ([IO.Path]::GetTempPath()) ("wezbox-install-" + [guid]::NewGuid())
        [IO.Directory]::CreateDirectory($temporary) | Out-Null
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        $archive = Join-Path $temporary 'source.zip'
        Invoke-WebRequest "https://github.com/$Repository/archive/$archiveRef.zip" -OutFile $archive -UseBasicParsing
        Expand-Archive $archive -DestinationPath "$temporary\source"
        $scripts = @(Get-ChildItem "$temporary\source" -Filter $entry -Recurse -File)
        if ($scripts.Count -ne 1) { throw 'Unexpected source archive layout.' }
        $setup = $scripts[0].FullName
    }
    # Reject requested features absent from older source before running any setup code.
    $supported = (Get-Command -Name $setup -CommandType ExternalScript).Parameters
    foreach ($parameter in $setupParameters.Keys) {
        if (-not $supported.ContainsKey($parameter)) {
            throw "Selected source does not support -$parameter in $entry. Use a current checkout or an explicit -Ref supporting this option."
        }
    }
    & $setup @setupParameters
}
finally {
    if ($temporary -and (Test-Path -LiteralPath $temporary)) { Remove-Item -LiteralPath $temporary -Recurse -Force }
}
