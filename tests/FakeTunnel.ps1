# Invoked via an owner-executable /bin/sh wrapper on macOS, never through a
# PowerShell pipeline. Leave Console stdin untouched: the shared C# entrypoint
# validates exact UTF-8/no-BOM credential bytes, the newline and terminal EOF.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Add-Type -Path (Join-Path $PSScriptRoot 'ConnectionFixture.cs')
exit [WezboxFakeTunnel]::Main([string[]]$args)
