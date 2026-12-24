[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
Import-Module "$source/lib/Wezbox.psm1" -Force -DisableNameChecking
$scratch = Join-Path ([IO.Path]::GetTempPath()) ("wezbox-platform-" + [guid]::NewGuid())
$script:checks = 0

function Assert {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:checks++
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Message, [string]$Expected)
    $threw = $false
    try { & $Action | Out-Null }
    catch { $threw = -not $Expected -or $_.Exception.Message.Contains($Expected) }
    Assert $threw $Message
}

try {
    $native = Get-WezboxPlatform
    $windows = Get-WezboxPlatform windows X64
    $mac = Get-WezboxPlatform macos Arm64
    Assert ($windows.isWindows -and $windows.architecture -ceq 'x64') 'Recognize Windows x64'
    Assert ($mac.isMacOS -and $mac.architecture -ceq 'arm64') 'Recognize Apple Silicon'
    Assert ((Get-WezboxPlatform macos X64).architecture -ceq 'x64') 'Recognize Intel macOS'
    $windowsArm = Get-WezboxPlatform windows Arm64
    Assert ($windowsArm.isWindows -and $windowsArm.architecture -ceq 'arm64') 'Preserve Windows ARM64 laptop support'
    Assert-Throws { Assert-WezboxPlatformCapability Host $windowsArm } 'Keep Windows ARM64 hosts unsupported' 'requires Windows x64'
    Assert-Throws { Get-WezboxPlatform macos X86 } 'Reject unsupported Mac architectures'
    Assert-Throws { Get-WezboxPlatform linux X64 } 'Do not claim Linux support'
    Assert ((Get-WezboxDefaultRoot $windows -LocalApplicationData 'C:\Users\test\AppData\Local') -ceq
        'C:\Users\test\AppData\Local\Wezbox') 'Keep the Windows default root'
    Assert ((Get-WezboxDefaultRoot $mac -UserHome "/Users/O'Brien") -ceq
        "/Users/O'Brien/Library/Application Support/Wezbox") 'Use the Mac application-data root'
    Assert-Throws { Get-WezboxDefaultRoot $windows -LocalApplicationData '' } 'Require an explicit root without LOCALAPPDATA'
    foreach ($capability in @('Host', 'LaptopSetup', 'LaptopConnect')) {
        Assert-WezboxPlatformCapability $capability $windows
        $script:checks++
    }
    Assert-WezboxPlatformCapability LaptopSetup $mac
    $script:checks++
    Assert-Throws { Assert-WezboxPlatformCapability Host $mac } 'Do not port the remote host implicitly' 'requires Windows'
    Assert-WezboxPlatformCapability LaptopConnect $mac
    $script:checks++
    Assert-WezboxLaptopSetup -Kettlebridge -NoConnect -Platform $mac
    $script:checks++
    Assert-WezboxLaptopSetup -Kettlebridge -Platform $mac
    $script:checks++
    Assert-Throws { Assert-WezboxLaptopSetup -NoConnect -Platform $mac } 'Keep legacy Mac onboarding disabled' 'requires -Kettlebridge'
    $macEndpoint = '/tmp/wezbox-' + ('a' * 32) + '/bridge'
    Assert-WezboxPipeEndpoint $macEndpoint $mac
    $script:checks++
    foreach ($endpoint in @('/tmp/other/bridge', ('/tmp/wezbox-' + ('a' * 32) + '/stop'), ('wezbox-' + ('a' * 32)))) {
        Assert-Throws { Assert-WezboxPipeEndpoint $endpoint $mac } 'Reject unexpected Mac endpoint paths'
    }
    Assert-Throws { Assert-WezboxPipeEndpoint $macEndpoint $windows } 'Do not broaden Windows pipe identities'

    $quote = "'" + [char]34 + "'" + [char]34 + "'"
    Assert ((ConvertTo-WezboxShellString "O'Brien") -ceq ("'O" + $quote + "Brien'")) 'Escape apostrophes for a POSIX shell'
    $launcher = Get-WezboxLauncherText "/Applications/Power Shell's/pwsh" "/Users/O'Brien/App Support/Invoke-Wezbox.ps1" $mac
    Assert ($launcher.StartsWith("#!/bin/sh`nexec '")) 'Generate a POSIX exec launcher'
    Assert ($launcher.Contains('"$@"') -and -not $launcher.Contains('ExecutionPolicy')) 'Preserve shell argv without Windows-only options'
    Assert (-not $launcher.Contains("`r")) 'Use Unix line endings in shell launchers'
    $windowsLauncher = Get-WezboxLauncherText 'C:\Program Files\pwsh.exe' 'C:\Wezbox\lib\Invoke-Wezbox.ps1' $windows
    Assert ($windowsLauncher -ceq '@"C:\Program Files\pwsh.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "C:\Wezbox\lib\Invoke-Wezbox.ps1" %*' + "`r`n") 'Keep the Windows command launcher'

    Protect-WezboxDirectory $scratch
    $root = Join-Path $scratch "O'Brien install"
    Initialize-WezboxRoot $root
    Initialize-WezboxRoot $root
    Assert (Test-Path -LiteralPath (Join-Path $root 'wezbox-install.json')) 'Initialize a dedicated root idempotently'
    Assert-Throws { Initialize-WezboxRoot ($HOME + [IO.Path]::DirectorySeparatorChar) } 'Refuse home even with a trailing separator'
    Assert-Throws { Initialize-WezboxRoot ([IO.Path]::GetPathRoot($root)) } 'Refuse the filesystem root'
    $unrelated = Join-Path $scratch 'unrelated'
    Protect-WezboxDirectory $unrelated
    Write-WezboxText (Join-Path $unrelated 'keep.txt') 'unrelated'
    Assert-Throws { Initialize-WezboxRoot $unrelated } 'Do not adopt an unrelated nonempty directory'
    $textPath = Join-Path $root 'private.txt'
    Write-WezboxText $textPath 'private text'
    Assert ([IO.File]::ReadAllText($textPath) -ceq 'private text') 'Write UTF-8 text through the platform helper'
    Assert ([IO.File]::ReadAllBytes($textPath)[0] -eq [byte][char]'p') 'Do not add a byte-order mark'
    $jsonPath = Join-Path $root 'profile.json'
    Save-WezboxJson $jsonPath @{ schema = 1 }
    Assert ((Get-Content -LiteralPath $jsonPath -Raw | ConvertFrom-Json).schema -eq 1) 'Keep atomic JSON writes'
    Assert (-not (Test-Path -LiteralPath "$jsonPath.new")) 'Do not retain temporary JSON files'
    $config = Join-Path $root 'wezterm.lua'
    $certs = Join-Path $root "cert's"
    $endpoint = if ($native.isMacOS) { $macEndpoint } else { 'wezbox-' + ('a' * 32) }
    Write-WezboxClientConfig $config $certs Work 19880 -PowerShell (Get-Process -Id $PID).Path `
        -ProfilePath $jsonPath -PipeName $endpoint -OwnerPid $PID -OwnerStarted (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
    $lua = [IO.File]::ReadAllText($config)
    Assert ($lua.Contains((ConvertTo-WezboxLuaString (Join-Path $certs 'client-key.pem')))) 'Use native certificate paths in Lua'
    Assert ($lua.Contains("expected_cn = 'localhost'") -and -not $lua.Contains('accept_invalid_hostnames')) 'Preserve mTLS hostname verification'
    Assert ($lua.Contains('RetainedClient.lua') -and $lua.Contains('ConnectionStatus')) 'Keep the shared retained-window adapter'

    $fixture = Join-Path $scratch 'installed fixture'
    [IO.Directory]::CreateDirectory($fixture) | Out-Null
    Copy-Item -LiteralPath "$source/lib" -Destination $fixture -Recurse
    Copy-Item -LiteralPath "$source/dependencies.json" -Destination $fixture
    foreach ($entry in @(@('Work', 'LegacyOnly'), @('Work/kettlebridge', 'ApprovedOnly'), @('kettlebridge', 'NamedKettlebridge'))) {
        $directory = Join-Path $fixture "profiles/$($entry[0])"
        Protect-WezboxDirectory $directory
        Save-WezboxJson (Join-Path $directory 'profile.json') @{ name = $entry[1]; role = 'laptop'; tunnelId = 'fixture' }
    }
    $shell = (Get-Process -Id $PID).Path
    $runtime = Join-Path $fixture 'lib/Invoke-Wezbox.ps1'
    $listing = Invoke-WezboxNative $shell @('-NoProfile', '-File', $runtime, 'list')
    Assert ($listing.Contains('LegacyOnly') -and $listing.Contains('NamedKettlebridge') -and
        -not $listing.Contains('ApprovedOnly')) 'List legacy profiles with native separators, including an alias named kettlebridge'
    $listing = Invoke-WezboxNative $shell @('-NoProfile', '-File', $runtime, 'list', '--kettlebridge')
    Assert ($listing.Contains('ApprovedOnly') -and -not $listing.Contains('LegacyOnly') -and
        -not $listing.Contains('NamedKettlebridge')) 'Keep Kettlebridge and legacy listings separate'

    $tools = Join-Path $scratch 'fake Mac tools'
    Protect-WezboxDirectory $tools
    $version = '20240203-110809-5046fc22'
    Write-WezboxText (Join-Path $tools 'wezterm') "wezterm $version"
    Write-WezboxText (Join-Path $tools 'wezterm-gui') "wezterm-gui $version"
    $tunnel = Join-Path $tools 'devtunnel'
    Write-WezboxText $tunnel 'never execute this test fixture'
    $module = Get-Module Wezbox
    try {
        $resolved = & $module {
            param($Directory, $Version, $Tunnel)
            function script:Invoke-WezboxNative {
                param($Executable, $Arguments)
                if ($Arguments.Count -ne 1 -or $Arguments[0] -cne '--version') { throw 'Unexpected native invocation.' }
                return [IO.File]::ReadAllText($Executable)
            }
            Get-WezboxMacLaptopTools -Version $Version -WeztermDirectories @($Directory) -Devtunnel $Tunnel
        } $tools $version $tunnel
        Assert ($resolved.directory -ceq $tools -and $resolved.devtunnel -ceq $tunnel) 'Resolve preinstalled Mac tools without executing or downloading them'
        Assert ($resolved.version -ceq $version) 'Preserve the pinned mux/client version'
        Assert-Throws { Get-WezboxMacLaptopTools $version -WeztermDirectories @("$tools/missing") -Devtunnel $tunnel } 'Reject absent Mac WezTerm' 'does not download'
        Write-WezboxText (Join-Path $tools 'wezterm-gui') 'wezterm-gui wrong-version'
        Assert-Throws { Get-WezboxMacLaptopTools $version -WeztermDirectories @($tools) -Devtunnel $tunnel } 'Reject a mismatched GUI version' 'pinned WezTerm'
        Write-WezboxText (Join-Path $tools 'wezterm-gui') "wezterm-gui $version"
        Write-WezboxText (Join-Path $tools 'wezterm') 'wezterm wrong-version'
        Assert-Throws { Get-WezboxMacLaptopTools $version -WeztermDirectories @($tools) -Devtunnel $tunnel } 'Reject a mismatched CLI version' 'pinned WezTerm'
        Write-WezboxText (Join-Path $tools 'wezterm') "wezterm $version"
        # The official macOS 20240203 wezterm-gui prints a fixed placeholder instead of its version.
        $unversionedGui = 'wezterm-gui someone forgot to call assign_version_info'
        Write-WezboxText (Join-Path $tools 'wezterm-gui') $unversionedGui
        $resolved = Get-WezboxMacLaptopTools $version -WeztermDirectories @($tools) -Devtunnel $tunnel
        Assert ($resolved.directory -ceq $tools) 'Accept the official unversioned 20240203 macOS GUI when the CLI matches'
        Assert-Throws { Get-WezboxMacLaptopTools '20230712-072601-f4abf8fd' -WeztermDirectories @($tools) -Devtunnel $tunnel } 'Accept the unversioned GUI only for the 20240203 pin' 'pinned WezTerm'
        Write-WezboxText (Join-Path $tools 'wezterm') 'wezterm someone forgot to call assign_version_info'
        Assert-Throws { Get-WezboxMacLaptopTools $version -WeztermDirectories @($tools) -Devtunnel $tunnel } 'Still require a versioned CLI with the unversioned GUI' 'pinned WezTerm'
        Write-WezboxText (Join-Path $tools 'wezterm') "wezterm $version"
        Write-WezboxText (Join-Path $tools 'wezterm-gui') "wezterm-gui $version"
        Assert-Throws { Get-WezboxMacLaptopTools $version -WeztermDirectories @($tools) -Devtunnel "$tools/missing" } 'Reject an absent Dev Tunnel CLI' 'No login or download'
    }
    finally {
        Remove-Module Wezbox -Force
        Import-Module "$source/lib/Wezbox.psm1" -Force -DisableNameChecking
    }

    if ($native.isMacOS) {
        $privateDirectory = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute
        $privateFile = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite
        Assert ([IO.File]::GetUnixFileMode($root) -eq $privateDirectory) 'Private Mac directories are mode 0700'
        Assert ([IO.File]::GetUnixFileMode($textPath) -eq $privateFile) 'New private Mac files are mode 0600'
        [IO.File]::SetUnixFileMode($textPath, ($privateFile -bor [IO.UnixFileMode]::OtherRead))
        Write-WezboxText $textPath 'still private'
        Assert ([IO.File]::GetUnixFileMode($textPath) -eq $privateFile) 'Tighten existing private-file permissions'
        Assert ([IO.File]::GetUnixFileMode($jsonPath) -eq $privateFile) 'Atomic JSON replacement stays private'
        $link = Join-Path $scratch 'file-link'
        New-Item -ItemType SymbolicLink -Path $link -Target $textPath | Out-Null
        Assert-Throws { Write-WezboxText $link 'do not follow' } 'Do not overwrite a symbolic-link target'
        Assert ([IO.File]::ReadAllText($textPath) -ceq 'still private') 'Keep the symbolic-link target unchanged'
        $directoryLink = Join-Path $scratch 'directory-link'
        New-Item -ItemType SymbolicLink -Path $directoryLink -Target $root | Out-Null
        Assert-Throws { Initialize-WezboxRoot $directoryLink } 'Reject linked install roots'
        $dangling = Join-Path $scratch 'dangling-link'
        [IO.File]::CreateSymbolicLink($dangling, "$scratch/nonexistent") | Out-Null
        Assert-Throws { Write-WezboxText $dangling 'do not create' } 'Reject dangling links too'
        Assert-Throws { Invoke-WezboxNative $shell @('-NoProfile', '-File', $runtime, 'NotInstalled') } 'Reject legacy Mac connections before reading a profile or requesting approval' 'requires --kettlebridge'
        Assert-Throws { Invoke-WezboxNative $shell @('-NoProfile', '-File', "$source/setup-laptop.ps1", '-Name', 'Work', '-InstallRoot', "$scratch/not-created") } 'Reject legacy Mac setup before installing' 'requires -Kettlebridge'
        Assert (-not (Test-Path -LiteralPath "$scratch/not-created")) 'Unsupported setup has no installation side effects'

        $beforePath = $env:PATH
        try {
            foreach ($binary in @('wezterm', 'wezterm-gui', 'devtunnel')) {
                $path = Join-Path $tools $binary
                $body = if ($binary -eq 'devtunnel') { "#!/bin/sh`nexit 91`n" }
                    else { "#!/bin/sh`nprintf '%s\n' '$binary $version'`n" }
                Write-WezboxText $path $body
                [IO.File]::SetUnixFileMode($path, $privateDirectory)
            }
            $env:PATH = "$tools$([IO.Path]::PathSeparator)$env:PATH"
            $prepared = Invoke-WezboxNative $shell @('-NoProfile', '-File', "$source/setup-laptop.ps1",
                '-Name', 'Work', '-InstallRoot', $root, '-Kettlebridge', '-NoConnect', '-Broker', 'https://broker.example.invalid')
            Assert ($prepared.Contains('Experimental macOS client')) 'Setup reports the experimental Mac acceptance boundary'
            $profile = Get-Content -LiteralPath (Join-Path $root 'profiles/Work/kettlebridge/profile.json') -Raw | ConvertFrom-Json
            Assert ($profile.authMode -ceq 'kettlebridge' -and $profile.broker -ceq 'https://broker.example.invalid') 'Prepare nonsecret mode metadata without contacting the broker'
            Assert (-not (Test-Path -LiteralPath (Join-Path $root 'profiles/Work/kettlebridge/certs'))) 'Preparation does not mint keys or certificates'
            Assert ([IO.File]::GetUnixFileMode((Join-Path $root 'profiles/Work/kettlebridge/profile.json')) -eq $privateFile) 'Prepared profile metadata is owner-only'
            $executable = Join-Path $root 'bin/wezbox'
            Assert ([IO.File]::GetUnixFileMode($executable) -eq $privateDirectory) 'The Mac launcher is owner-executable only'
            $listing = Invoke-WezboxNative $executable @('list', '--kettlebridge')
            Assert ($listing.Contains('Work')) 'Execute the installed POSIX launcher with an apostrophe in its path'
            Assert ([IO.File]::ReadAllText((Join-Path $root 'lib/Platform.ps1')).Contains('Get-WezboxPlatform')) 'Include the platform helper in installed runtimes'
            $prepared = Invoke-WezboxNative $shell @('-NoProfile', '-File', "$source/setup-laptop.ps1",
                '-Name', 'Work', '-InstallRoot', $root, '-Kettlebridge', '-NoConnect', '-Broker', 'https://broker.example.invalid')
            Assert ($prepared.Contains('Installed optional mode')) 'Mac preparation is repeatable'
        }
        finally { $env:PATH = $beforePath }
    }
    Write-Host "PASS: $script:checks platform checks ($($native.os)/$($native.architecture)); macOS-only contracts run only on macOS"
}
finally {
    if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force }
}
