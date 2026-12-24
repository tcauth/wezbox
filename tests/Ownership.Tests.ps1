# Standalone isolated integration suite. Run with native PowerShell 7.4+.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$ownershipSource = Split-Path $PSScriptRoot -Parent
$ownershipScratch = Join-Path ([IO.Path]::GetTempPath()) ('wezbox-ownership-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($ownershipScratch) | Out-Null
try {
    Write-Host ('Ownership integration runtime: {0}; {1}' -f $PSVersionTable.PSVersion, [Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture)
    # Compile together: the fixture intentionally uses internal wire helpers as well as the public API.
    Add-Type -Path @((Join-Path $ownershipSource 'lib/Ownership.cs'), (Join-Path $PSScriptRoot 'OwnershipFixture.cs'))
    $ownershipResults = [WezboxOwnershipTests]::Run($ownershipScratch)
    foreach ($ownershipResult in $ownershipResults) { Write-Host $ownershipResult }
    Write-Host ('Ownership integration: {0} checks passed.' -f $ownershipResults.Count)
}
finally {
    Remove-Item -LiteralPath $ownershipScratch -Recurse -Force -ErrorAction SilentlyContinue
}
