[CmdletBinding()]
param(
    [ValidateSet('DevBox', 'Laptop')][string]$Role,
    [ValidatePattern('^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')][string]$Repository = 'tcauth/wezbox'
)

$ErrorActionPreference = 'Stop'
if (-not $Role) {
    $Role = Read-Host 'Install on DevBox or Laptop?'
    if ($Role -notin @('DevBox', 'Laptop')) { throw 'Choose DevBox or Laptop.' }
}
$version = 'v0.1.0'
$temporary = Join-Path ([IO.Path]::GetTempPath()) ("wezbox-install-" + [guid]::NewGuid())
[IO.Directory]::CreateDirectory($temporary) | Out-Null
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $archive = Join-Path $temporary 'source.zip'
    Invoke-WebRequest "https://github.com/$Repository/archive/refs/tags/$version.zip" -OutFile $archive -UseBasicParsing
    Expand-Archive $archive -DestinationPath "$temporary\source"
    $entry = if ($Role -eq 'DevBox') { 'setup-devbox.ps1' } else { 'setup-laptop.ps1' }
    $scripts = @(Get-ChildItem "$temporary\source" -Filter $entry -Recurse)
    if ($scripts.Count -ne 1) { throw 'Unexpected source archive layout.' }
    & $scripts[0].FullName
}
finally {
    if (Test-Path $temporary) { Remove-Item -LiteralPath $temporary -Recurse -Force }
}
