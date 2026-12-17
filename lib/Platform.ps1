function Get-WezboxPlatform {
    param([string]$OperatingSystem, [string]$Architecture)
    if (-not $OperatingSystem) {
        if ([Environment]::OSVersion.Platform -eq 'Win32NT') { $OperatingSystem = 'windows' }
        elseif ([Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::OSX)) {
            $OperatingSystem = 'macos'
        }
        else { $OperatingSystem = 'unsupported' }
    }
    if (-not $Architecture) {
        if (Get-Command Get-WezboxOSArchitecture -CommandType Function -ErrorAction SilentlyContinue) {
            $Architecture = Get-WezboxOSArchitecture
        }
        else { $Architecture = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() }
    }
    $OperatingSystem = $OperatingSystem.ToLowerInvariant()
    $Architecture = $Architecture.ToLowerInvariant()
    if ($OperatingSystem -eq 'windows') {
        if ($Architecture -notin @('x64', 'arm64')) { throw 'Windows x64 or ARM64 is required by Wezbox.' }
    }
    elseif ($OperatingSystem -eq 'macos') {
        if ($Architecture -notin @('x64', 'arm64')) { throw 'macOS laptop preparation requires x64 or arm64.' }
    }
    else { throw 'Wezbox supports Windows x64/ARM64 and macOS x64/arm64 laptops only.' }
    return [pscustomobject]@{
        os = $OperatingSystem
        architecture = $Architecture
        isWindows = $OperatingSystem -eq 'windows'
        isMacOS = $OperatingSystem -eq 'macos'
    }
}

function Get-WezboxDefaultRoot {
    param($Platform = (Get-WezboxPlatform), [string]$UserHome = $HOME,
        [string]$LocalApplicationData = $env:LOCALAPPDATA)
    if ($Platform.isWindows) {
        if (-not $LocalApplicationData) { throw 'LOCALAPPDATA is unavailable; specify -InstallRoot.' }
        return $LocalApplicationData.TrimEnd('\', '/') + '\Wezbox'
    }
    if (-not $UserHome) { throw 'The home directory is unavailable; specify -InstallRoot.' }
    return $UserHome.TrimEnd('/') + '/Library/Application Support/Wezbox'
}

function Assert-WezboxPlatformCapability {
    param([ValidateSet('Host', 'LaptopSetup', 'LaptopConnect')][string]$Capability,
        $Platform = (Get-WezboxPlatform))
    if ($Capability -eq 'Host' -and (-not $Platform.isWindows -or $Platform.architecture -ne 'x64')) {
        throw 'The Wezbox DevBox host requires Windows x64.'
    }
}

function Assert-WezboxLaptopSetup {
    param([switch]$Kettlebridge, [switch]$NoConnect, $Platform = (Get-WezboxPlatform))
    Assert-WezboxPlatformCapability LaptopSetup $Platform
    if ($Platform.isMacOS -and -not $Kettlebridge) {
        throw 'The experimental macOS client requires -Kettlebridge; legacy pairing remains Windows-only.'
    }
}

function Assert-WezboxPipeEndpoint {
    param([string]$Endpoint, $Platform = (Get-WezboxPlatform))
    $pattern = if ($Platform.isMacOS) { '\A/tmp/wezbox-[a-f0-9]{32}/bridge\z' } else { '\Awezbox-[a-f0-9]{32}\z' }
    if ($Endpoint -cnotmatch $pattern -or [Text.Encoding]::UTF8.GetByteCount($Endpoint) -gt 100) {
        throw 'Invalid local pipe identity.'
    }
}

function Assert-WezboxNotLink {
    param([string]$Path)
    $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if ($item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Refusing a symbolic-link or reparse-point path: $Path"
    }
}

function Protect-WezboxPlatformDirectory {
    param([string]$Path)
    Assert-WezboxNotLink $Path
    $platform = Get-WezboxPlatform
    if ($platform.isMacOS) {
        $mode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute
        [IO.Directory]::CreateDirectory($Path, $mode) | Out-Null
        [IO.File]::SetUnixFileMode($Path, $mode)
        return
    }
    [IO.Directory]::CreateDirectory($Path) | Out-Null
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl.SetOwner($sid)
    foreach ($identity in @($sid, [Security.Principal.SecurityIdentifier]::new('S-1-5-18'),
            [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $identity, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    }
    [IO.FileSystemAclExtensions]::SetAccessControl([IO.DirectoryInfo]::new($Path), $acl)
}

function Write-WezboxPlatformText {
    param([string]$Path, [string]$Text)
    if ((Get-WezboxPlatform).isWindows) {
        [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($false))
        return
    }
    Assert-WezboxNotLink $Path
    $mode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite
    if ([IO.File]::Exists($Path)) { [IO.File]::SetUnixFileMode($Path, $mode) }
    $options = [IO.FileStreamOptions]::new()
    $options.Mode = [IO.FileMode]::Create
    $options.Access = [IO.FileAccess]::Write
    $options.Share = [IO.FileShare]::None
    $options.UnixCreateMode = $mode
    $stream = [IO.FileStream]::new($Path, $options)
    $writer = [IO.StreamWriter]::new($stream, [Text.UTF8Encoding]::new($false))
    try { $writer.Write($Text) }
    finally { $writer.Dispose() }
}

function ConvertTo-WezboxShellString {
    param([string]$Value)
    return "'" + $Value.Replace("'", "'`"'`"'") + "'"
}

function Get-WezboxLauncherText {
    param([string]$PowerShell, [string]$Runtime, $Platform = (Get-WezboxPlatform))
    if ($Platform.isWindows) {
        return "@`"$PowerShell`" -NoLogo -NoProfile -ExecutionPolicy Bypass -File `"$Runtime`" %*`r`n"
    }
    return "#!/bin/sh`nexec $(ConvertTo-WezboxShellString $PowerShell) -NoLogo -NoProfile -File $(ConvertTo-WezboxShellString $Runtime) `"`$@`"`n"
}
