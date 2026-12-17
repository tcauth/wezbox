# Synthetic setup scripts and local mocks only: no downloads, installs, PATH or service effects.
& {
    $installerRoot = Join-Path $scratch 'installer'
    $checkout = Join-Path $installerRoot 'checkout'
    $standalone = Join-Path $installerRoot 'standalone'
    $template = Join-Path $installerRoot 'template'
    foreach ($directory in @($checkout, $standalone, $template)) { [IO.Directory]::CreateDirectory($directory) | Out-Null }
    foreach ($directory in @($checkout, $standalone)) { Copy-Item "$source\install.ps1" "$directory\install.ps1" }
    $laptopSetup = @'
[CmdletBinding()]
param([string]$Name, [string]$InstallRoot = 'setup-default', [string]$PairingFile, [switch]$NoConnect, [switch]$Kettlebridge, [string]$Broker)
$installerState.Runs.Add(@{ Root = $PSScriptRoot; Parameters = $PSBoundParameters; InstallRoot = $InstallRoot; Role = 'Laptop' })
'@
    $devboxSetup = @'
[CmdletBinding()]
param([string]$Name, [string]$InstallRoot = 'setup-default', [int]$Port)
$installerState.Runs.Add(@{ Root = $PSScriptRoot; Parameters = $PSBoundParameters; InstallRoot = $InstallRoot; Role = 'DevBox' })
'@
    $legacySetup = @'
[CmdletBinding()]
param([string]$Name, [string]$InstallRoot = 'setup-default')
$installerState.Runs.Add(@{ Root = $PSScriptRoot; Parameters = $PSBoundParameters; InstallRoot = $InstallRoot; Role = 'Legacy' })
'@
    [IO.File]::WriteAllText("$checkout\setup-laptop.ps1", $laptopSetup)
    [IO.File]::WriteAllText("$checkout\setup-devbox.ps1", $devboxSetup)
    [IO.File]::WriteAllText("$template\setup-laptop.ps1", $legacySetup)
    [IO.File]::WriteAllText("$template\setup-devbox.ps1", $devboxSetup)
    $installerState = @{
        Runs = [Collections.Generic.List[object]]::new()
        Downloads = [Collections.Generic.List[object]]::new()
        AllowDownload = $false
        DuplicateEntry = $false
    }
    function Invoke-WebRequest {
        param([string]$Uri, [string]$OutFile, [switch]$UseBasicParsing)
        if (-not $installerState.AllowDownload) { throw 'Unexpected installer download.' }
        $installerState.Downloads.Add(@{ Uri = $Uri; OutFile = $OutFile })
        [IO.File]::WriteAllText($OutFile, 'inert archive placeholder')
    }
    function Expand-Archive {
        param([string]$Path, [string]$DestinationPath)
        $extracted = Join-Path $DestinationPath 'downloaded-source'
        [IO.Directory]::CreateDirectory($extracted) | Out-Null
        Copy-Item "$template\*.ps1" $extracted
        if ($installerState.DuplicateEntry) {
            [IO.Directory]::CreateDirectory("$extracted\duplicate") | Out-Null
            Copy-Item "$template\setup-laptop.ps1" "$extracted\duplicate"
        }
    }
    function Assert-InstallerRejects {
        param([string]$Installer, [hashtable]$Parameters, [string]$ExpectedError)
        $runs = $installerState.Runs.Count
        $downloads = $installerState.Downloads.Count
        $message = ''
        try { & $Installer @Parameters | Out-Null } catch { $message = $_.Exception.Message }
        Assert ($message.Contains($ExpectedError)) "Installer rejects request with useful error: $ExpectedError ($message)"
        Assert ($installerState.Runs.Count -eq $runs) 'Rejected installer request never executes setup'
        Assert ($installerState.Downloads.Count -eq $downloads) 'Invalid installer request never downloads source'
    }

    & "$checkout\install.ps1" -Role Laptop -Name Jarvis -Kettlebridge -Broker 'https://broker.example.test' -NoConnect -InstallRoot "$installerRoot\custom install"
    $run = $installerState.Runs[-1]
    Assert ($run.Root -eq $checkout -and $run.Role -eq 'Laptop') 'Checkout bootstrap uses co-located laptop setup instead of pinned release'
    Assert ($run.Parameters.Count -eq 5 -and $run.Parameters.Name -eq 'Jarvis' -and $run.Parameters.Kettlebridge -and $run.Parameters.NoConnect -and $run.Parameters.Broker -eq 'https://broker.example.test' -and $run.Parameters.InstallRoot -eq "$installerRoot\custom install") 'Forward all requested nonsecret Kettlebridge setup options'
    & "$checkout\install.ps1" -Role Laptop
    Assert ($installerState.Runs[-1].Parameters.Count -eq 0 -and $installerState.Runs[-1].InstallRoot -eq 'setup-default') 'Omitted setup options retain setup defaults'
    & "$checkout\install.ps1" -Role Laptop -PairingFile "$installerRoot\pairing file.wezbox" -NoConnect:$false
    $run = $installerState.Runs[-1]
    Assert ($run.Parameters.Count -eq 2 -and $run.Parameters.PairingFile -eq "$installerRoot\pairing file.wezbox" -and $run.Parameters.ContainsKey('NoConnect') -and -not $run.Parameters.NoConnect) 'Forward pairing-file paths and explicitly false switches without reinterpretation'
    & "$checkout\install.ps1" -Role DevBox -Name Work -Port 9879 -InstallRoot "$installerRoot\host install"
    $run = $installerState.Runs[-1]
    Assert ($run.Role -eq 'DevBox' -and $run.Root -eq $checkout -and $run.Parameters.Count -eq 3 -and $run.Parameters.Name -eq 'Work' -and $run.Parameters.Port -eq 9879 -and $run.Parameters.InstallRoot -eq "$installerRoot\host install") 'Forward host name, port and install root to co-located DevBox setup'
    Assert ($installerState.Downloads.Count -eq 0) 'Source checkout setup never downloads a release implicitly'

    foreach ($parameter in @('PairingFile', 'NoConnect', 'Kettlebridge', 'Broker')) {
        $parameters = @{ Role = 'DevBox'; Repository = 'example/repo' }
        $parameters[$parameter] = if ($parameter -in @('NoConnect', 'Kettlebridge')) { $true } else { 'value' }
        Assert-InstallerRejects "$checkout\install.ps1" $parameters "-$parameter is not supported for -Role DevBox"
    }
    Assert-InstallerRejects "$checkout\install.ps1" @{ Role = 'Laptop'; Port = 9879 } '-Port is not supported for -Role Laptop'
    Assert-InstallerRejects "$checkout\install.ps1" @{ Role = 'Laptop'; Broker = 'https://broker.example.test' } '-Broker requires -Kettlebridge'
    Assert-InstallerRejects "$checkout\install.ps1" @{ Role = 'Laptop'; Kettlebridge = $true; PairingFile = 'pairing.wezbox' } '-PairingFile cannot be used with -Kettlebridge'
    Assert-InstallerRejects "$standalone\install.ps1" @{ Role = 'Laptop'; Kettlebridge = $true } '-Kettlebridge requires a current source checkout or an explicit -Ref'
    Assert-InstallerRejects "$standalone\install.ps1" @{ Role = 'Laptop'; Kettlebridge = $true; Repository = 'example/repo' } '-Kettlebridge requires a current source checkout or an explicit -Ref'
    Assert-InstallerRejects "$checkout\install.ps1" @{ Role = 'Laptop'; Ref = 'main with spaces' } 'Ref'
    Assert-InstallerRejects "$checkout\install.ps1" @{ Role = 'Laptop'; Repository = '../invalid/repo' } 'Repository'
    Remove-Item "$checkout\setup-laptop.ps1"
    Assert-InstallerRejects "$checkout\install.ps1" @{ Role = 'Laptop' } 'Local source is missing setup-laptop.ps1'
    [IO.File]::WriteAllText("$checkout\setup-laptop.ps1", $legacySetup)
    Assert-InstallerRejects "$checkout\install.ps1" @{ Role = 'Laptop'; Kettlebridge = $true } 'Selected source does not support -Kettlebridge'
    [IO.File]::WriteAllText("$checkout\setup-laptop.ps1", $laptopSetup)

    $installerState.AllowDownload = $true
    & "$standalone\install.ps1" -Role Laptop -Name Legacy
    Assert ($installerState.Downloads[-1].Uri -eq 'https://github.com/tcauth/wezbox/archive/refs/tags/v0.1.0.zip') 'Standalone legacy bootstrap retains pinned v0.1.0 archive URL'
    Assert ($installerState.Runs[-1].Role -eq 'Legacy' -and $installerState.Runs[-1].Parameters.Name -eq 'Legacy') 'Downloaded legacy setup receives supported options'
    $remoteBootstrap = [scriptblock]::Create([IO.File]::ReadAllText("$standalone\install.ps1"))
    & $remoteBootstrap -Role DevBox
    Assert ($installerState.Downloads[-1].Uri -eq 'https://github.com/tcauth/wezbox/archive/refs/tags/v0.1.0.zip' -and $installerState.Runs[-1].Role -eq 'DevBox') 'In-memory bootstrap without co-located source retains pinned legacy behavior'
    Assert-InstallerRejects "$standalone\install.ps1" @{ Role = 'Laptop'; Kettlebridge = $true } '-Kettlebridge requires a current source checkout or an explicit -Ref'
    & "$checkout\install.ps1" -Role DevBox -Repository 'example/fork' -Name Work
    Assert ($installerState.Downloads[-1].Uri -eq 'https://github.com/example/fork/archive/refs/tags/v0.1.0.zip') 'Explicit repository overrides checkout but retains pinned ref when omitted'
    Assert ($installerState.Runs[-1].Root -ne $checkout -and $installerState.Runs[-1].Role -eq 'DevBox') 'Explicit source selection runs downloaded role setup, not checkout'
    [IO.File]::WriteAllText("$template\setup-laptop.ps1", $laptopSetup)
    & "$checkout\install.ps1" -Role Laptop -Repository 'example/fork' -Ref 'feature/kettlebridge' -Kettlebridge -Name Jarvis -NoConnect
    Assert ($installerState.Downloads[-1].Uri -eq 'https://github.com/example/fork/archive/feature%2Fkettlebridge.zip') 'Explicit source ref is URL encoded and overrides co-located source'
    Assert ($installerState.Runs[-1].Parameters.Kettlebridge -and $installerState.Runs[-1].Parameters.NoConnect -and $installerState.Runs[-1].Parameters.Name -eq 'Jarvis') 'Explicit feature source receives Kettlebridge parameters'
    $commit = '0123456789abcdef0123456789abcdef01234567'
    & "$standalone\install.ps1" -Role Laptop -Ref $commit -Kettlebridge -Name Jarvis
    Assert ($installerState.Downloads[-1].Uri -eq "https://github.com/tcauth/wezbox/archive/$commit.zip") 'Explicit commit refs use default repository'

    [IO.File]::WriteAllText("$template\setup-laptop.ps1", $legacySetup)
    $runs = $installerState.Runs.Count
    $errorMessage = ''
    try { & "$standalone\install.ps1" -Role Laptop -Ref 'v0.1.0' -Kettlebridge } catch { $errorMessage = $_.Exception.Message }
    Assert ($errorMessage.Contains('Selected source does not support -Kettlebridge') -and $installerState.Runs.Count -eq $runs) 'Explicit old source cannot silently ignore requested Kettlebridge feature'
    $installerState.DuplicateEntry = $true
    $errorMessage = ''
    try { & "$standalone\install.ps1" -Role Laptop } catch { $errorMessage = $_.Exception.Message }
    Assert ($errorMessage.Contains('Unexpected source archive layout') -and $installerState.Runs.Count -eq $runs) 'Ambiguous archive setup layout fails without running setup'
    foreach ($download in $installerState.Downloads) {
        Assert (-not (Test-Path -LiteralPath (Split-Path $download.OutFile -Parent))) 'Downloaded archive and extracted source are removed after success or failure'
    }
}
