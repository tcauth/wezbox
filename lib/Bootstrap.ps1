. "$PSScriptRoot/Platform.ps1"

function Initialize-WezboxRoot {
    param([string]$InstallRoot)
    $path = [IO.Path]::GetFullPath($InstallRoot)
    $separators = [char[]]@([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar)
    $protected = @([IO.Path]::GetPathRoot($path), $HOME,
        $env:USERPROFILE, $env:LOCALAPPDATA, $env:APPDATA, $env:ProgramFiles)
    if ((Get-WezboxPlatform).isMacOS) {
        $protected += @('/System', '/Library', '/Applications', '/usr', '/bin', '/sbin', '/private',
            "$HOME/Library", "$HOME/Library/Application Support")
    }
    $protected = @($protected | Where-Object { $_ } | ForEach-Object {
        [IO.Path]::GetFullPath($_).TrimEnd($separators)
    })
    if ($path.TrimEnd($separators) -in $protected) {
        throw 'Choose a dedicated Wezbox installation directory, not a home or system directory.'
    }
    $marker = Join-Path $path 'wezbox-install.json'
    Assert-WezboxNotLink $path
    Assert-WezboxNotLink $marker
    if (Test-Path -LiteralPath $path) {
        if (Test-Path -LiteralPath $marker) {
            if ((Get-Content $marker -Raw | ConvertFrom-Json).product -cne 'Wezbox') {
                throw 'The installation directory has an invalid Wezbox marker.'
            }
        }
        elseif (@(Get-ChildItem $path -Force).Count) {
            throw 'Refusing to modify a nonempty directory that is not a Wezbox installation.'
        }
    }
    if ((Get-WezboxPlatform).isMacOS) { Protect-WezboxPlatformDirectory $path }
    else { [IO.Directory]::CreateDirectory($path) | Out-Null }
    if (-not (Test-Path -LiteralPath $marker)) {
        Write-WezboxPlatformText $marker '{"product":"Wezbox","schema":1}'
    }
}

function Get-WezboxOSArchitecture {
    # Windows PowerShell's .NET Framework reports X64 under x64 emulation on ARM64.
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        $processor = Get-CimInstance Win32_Processor -ErrorAction Stop | Select-Object -First 1
        switch ([int]$processor.Architecture) {
            0 { return 'X86' }
            5 { return 'Arm' }
            9 { return 'X64' }
            12 { return 'Arm64' }
            default { return 'Unknown' }
        }
    }
    return [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()
}

function Assert-WezboxPlatform {
    param(
        [ValidateSet('DevBox', 'Laptop')][string]$Role = 'DevBox',
        [PlatformID]$Platform = [Environment]::OSVersion.Platform,
        [string]$Architecture
    )
    if ($Platform -ne 'Win32NT') {
        $native = Get-WezboxPlatform
        if ($Role -eq 'Laptop' -and $native.isMacOS) { return }
        throw 'Wezbox requires Windows for DevBox hosts.'
    }
    if (-not $Architecture) { $Architecture = Get-WezboxOSArchitecture }
    if ($Architecture -eq 'X64' -or ($Role -eq 'Laptop' -and $Architecture -eq 'Arm64')) { return }
    throw 'Wezbox supports Windows x64 only for DevBox hosts; laptops also support Windows ARM64 using x64 WezTerm under Windows emulation.'
}

function Test-WezboxPowerShell {
    param([string]$Executable)
    try {
        $version = & $Executable -NoProfile -Command '$PSVersionTable.PSVersion.ToString()' 2>$null
        return $LASTEXITCODE -eq 0 -and [version]$version -ge [version]'7.4'
    }
    catch { return $false }
}

function Get-WezboxPowerShell {
    param([string]$InstallRoot)
    $pwsh = Get-Command pwsh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $executable = if ($pwsh) { $pwsh.Source } else { $null }
    if ($executable -and -not (Test-WezboxPowerShell $executable)) { $executable = $null }
    if (-not $executable) {
        $dependency = (Get-Content "$PSScriptRoot\..\dependencies.json" -Raw | ConvertFrom-Json).powershell
        $directory = Join-Path $InstallRoot "tools\powershell-$($dependency.version)"
        $executable = Join-Path $directory 'pwsh.exe'
        if (-not (Test-Path $executable)) {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $archive = Join-Path ([IO.Path]::GetTempPath()) ("wezbox-" + [guid]::NewGuid() + '.zip')
            try {
                $url = "https://github.com/PowerShell/PowerShell/releases/download/v$($dependency.version)/PowerShell-$($dependency.version)-win-x64.zip"
                Invoke-WebRequest $url -OutFile $archive -UseBasicParsing
                if ((Get-FileHash $archive -Algorithm SHA256).Hash -ne $dependency.sha256) {
                    throw 'PowerShell download checksum mismatch.'
                }
                Expand-Archive $archive -DestinationPath $directory -Force
            }
            finally { if (Test-Path $archive) { Remove-Item $archive } }
        }
        if (-not (Test-WezboxPowerShell $executable)) {
            throw 'The portable x64 PowerShell bootstrap must run PowerShell 7.4 or later. Install a supported pwsh.exe or repair the portable installation.'
        }
    }
    return $executable
}

function Enter-WezboxPowerShell {
    param(
        [string]$Script, [System.Collections.IDictionary]$Parameters, [string]$InstallRoot,
        [ValidateSet('DevBox', 'Laptop')][string]$Role = 'DevBox'
    )
    Assert-WezboxPlatform -Role $Role
    if ((Get-WezboxPlatform).isMacOS -and $PSVersionTable.PSVersion -lt [version]'7.4') {
        throw 'Install PowerShell 7.4 or later on macOS, then rerun setup with pwsh.'
    }
    Initialize-WezboxRoot $InstallRoot
    if ($PSVersionTable.PSVersion -ge [version]'7.4') { return }
    if ($Parameters.Keys -contains 'PairingPassword') {
        throw 'Pass SecureString parameters from PowerShell 7.4 or later, or omit them to use the password prompt.'
    }
    $executable = Get-WezboxPowerShell $InstallRoot
    $arguments = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script)
    foreach ($key in $Parameters.Keys) {
        if ($Parameters[$key] -is [Management.Automation.SwitchParameter]) {
            if ($Parameters[$key].IsPresent) { $arguments += "-$key" }
        }
        else { $arguments += @("-$key", [string]$Parameters[$key]) }
    }
    & $executable @arguments
    # The version probe may leave a function-local LASTEXITCODE=0 in Windows
    # PowerShell. Use this invocation's success flag, not that stale probe value.
    if (-not $?) { exit 1 }
    exit 0
}
