function Initialize-WezboxRoot {
    param([string]$InstallRoot)
    $path = [IO.Path]::GetFullPath($InstallRoot).TrimEnd('\')
    $protected = @([IO.Path]::GetPathRoot($path).TrimEnd('\'), $HOME,
        $env:USERPROFILE, $env:LOCALAPPDATA, $env:APPDATA, $env:ProgramFiles)
    if ($path -in $protected) { throw 'Choose a dedicated Wezbox installation directory, not a home or system directory.' }
    $marker = Join-Path $path 'wezbox-install.json'
    if (Test-Path $path) {
        if ((Get-Item $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'The installation directory must not be a reparse point.'
        }
        if (Test-Path $marker) {
            if ((Get-Content $marker -Raw | ConvertFrom-Json).product -cne 'Wezbox') {
                throw 'The installation directory has an invalid Wezbox marker.'
            }
        }
        elseif (@(Get-ChildItem $path -Force).Count) {
            throw 'Refusing to modify a nonempty directory that is not a Wezbox installation.'
        }
    }
    [IO.Directory]::CreateDirectory($path) | Out-Null
    if (-not (Test-Path $marker)) {
        [IO.File]::WriteAllText($marker, '{"product":"Wezbox","schema":1}')
    }
}

function Enter-WezboxPowerShell {
    param([string]$Script, [System.Collections.IDictionary]$Parameters, [string]$InstallRoot)
    if ([Environment]::OSVersion.Platform -ne 'Win32NT' -or
        [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() -ne 'X64') {
        throw 'Wezbox currently supports Windows x64 only.'
    }
    Initialize-WezboxRoot $InstallRoot
    if ($PSVersionTable.PSVersion -ge [version]'7.4') { return }
    if ($Parameters.Keys -contains 'PairingPassword') {
        throw 'Pass SecureString parameters from PowerShell 7.4 or later, or omit them to use the password prompt.'
    }
    $pwsh = Get-Command pwsh.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $executable = if ($pwsh) { $pwsh.Source } else { $null }
    if ($executable) {
        $version = & $executable -NoProfile -Command '$PSVersionTable.PSVersion.ToString()'
        if ([version]$version -lt [version]'7.4') { $executable = $null }
    }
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
    }
    $arguments = @('-NoLogo', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script)
    foreach ($key in $Parameters.Keys) {
        if ($Parameters[$key] -is [Management.Automation.SwitchParameter]) {
            if ($Parameters[$key].IsPresent) { $arguments += "-$key" }
        }
        else { $arguments += @("-$key", [string]$Parameters[$key]) }
    }
    & $executable @arguments
    exit $LASTEXITCODE
}
