# Keep bootstrap mocks local; no downloads, runtime installation or setup writes.
& {
    . "$source\lib\Bootstrap.ps1"
    foreach ($role in @('DevBox', 'Laptop')) {
        foreach ($architecture in @('X64', 'Arm64', 'X86', 'Arm', 'Unknown')) {
            $accepted = $true
            try { Assert-WezboxPlatform -Role $role -Platform Win32NT -Architecture $architecture }
            catch { $accepted = $false }
            $expected = $architecture -eq 'X64' -or ($role -eq 'Laptop' -and $architecture -eq 'Arm64')
            Assert ($accepted -eq $expected) "Platform policy: Windows $architecture $role"
            Assert-Throws { Assert-WezboxPlatform -Role $role -Platform Unix -Architecture $architecture } "Reject non-Windows $architecture $role"
        }
    }
    Assert-Throws { Assert-WezboxPlatform -Platform Win32NT -Architecture Arm64 } 'Default role does not enable ARM64 hosts'
    $architecture = Get-WezboxOSArchitecture
    Assert ($architecture -eq [Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString()) 'Native architecture detection matches PowerShell 7'

    $shell = (Get-Process -Id $PID).Path
    Assert (Test-WezboxPowerShell $shell) 'Accept installed PowerShell 7.4+ regardless of process architecture'
    foreach ($case in @(
        @{ name = 'old'; version = '7.3.12'; code = 0 },
        @{ name = 'invalid'; version = 'not-a-version'; code = 0 },
        @{ name = 'failed'; version = '7.4.0'; code = 1 }
    )) {
        $fakeShell = "$scratch\$($case.name)-pwsh.ps1"
        [IO.File]::WriteAllText($fakeShell, "'$($case.version)'`nexit $($case.code)")
        Assert (-not (Test-WezboxPowerShell $fakeShell)) "Reject $($case.name) PowerShell probe"
    }
    Assert (-not (Test-WezboxPowerShell "$scratch\missing-pwsh.exe")) 'Reject unavailable PowerShell executable'

    & {
        $dependency = (Get-Content "$source\dependencies.json" -Raw | ConvertFrom-Json).powershell
        $portable = "$scratch\portable\tools\powershell-$($dependency.version)\pwsh.exe"
        [IO.Directory]::CreateDirectory((Split-Path $portable -Parent)) | Out-Null
        [IO.File]::WriteAllText($portable, 'test placeholder, never executed')
        $installed = 'installed-pwsh.exe'
        $installedSupported = $true
        $portableSupported = $true
        $probes = [Collections.Generic.List[string]]::new()
        function Get-Command { return @{ Source = $installed } }
        function Test-WezboxPowerShell {
            param([string]$Executable)
            $probes.Add($Executable)
            if ($Executable -eq $installed) { return $installedSupported }
            if ($Executable -eq $portable) { return $portableSupported }
            throw "Unexpected PowerShell probe: $Executable"
        }
        function Invoke-WebRequest { throw 'Bootstrap tests must not download runtimes.' }
        Assert ((Get-WezboxPowerShell "$scratch\portable") -eq $installed) 'Prefer supported installed PowerShell to portable x64 fallback'
        Assert ($probes.Count -eq 1 -and $probes[0] -eq $installed) 'Installed PowerShell is verified before selection'
        $installedSupported = $false
        $probes.Clear()
        Assert ((Get-WezboxPowerShell "$scratch\portable") -eq $portable) 'Reuse existing portable x64 bootstrap if installed PowerShell is too old'
        Assert ($probes.Count -eq 2 -and $probes[1] -eq $portable) 'Verify existing portable bootstrap before relaunch'
        $installed = $null
        Assert ((Get-WezboxPowerShell "$scratch\portable") -eq $portable) 'Reuse existing portable bootstrap when no installed pwsh is found'
        $portableSupported = $false
        Assert-Throws { Get-WezboxPowerShell "$scratch\portable" } 'Reject an unusable existing portable bootstrap without relaunching'
    }

    # Exercise the actual PS5.1 handoff using only an existing supported pwsh.
    $windowsPowerShell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $detected = Invoke-WezboxNative $windowsPowerShell @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', ". '$source\lib\Bootstrap.ps1'; Get-WezboxOSArchitecture")
    Assert ($detected -eq $architecture) 'Windows PowerShell detects native architecture even under x64 emulation'
    $expectedBootstrapError = if ($architecture -eq 'X64') { 'Use a name starting' } else { 'Windows x64 only' }
    $hostProbe = "$scratch\bootstrap-host.ps1"
    [IO.File]::WriteAllText($hostProbe, @"
`$ErrorActionPreference = 'Stop'
function Get-Command { return @{ Source = '$shell' } }
& '$source\setup-devbox.ps1' -Name 'invalid name' -InstallRoot '$scratch\bootstrap host'
exit `$LASTEXITCODE
"@)
    $bootstrapRejectedName = $false
    $bootstrapFailure = 'Setup unexpectedly succeeded.'
    try {
        Invoke-WezboxNative $windowsPowerShell @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $hostProbe) | Out-Null
    }
    catch { $bootstrapFailure = $_.Exception.Message; $bootstrapRejectedName = $bootstrapFailure.Contains($expectedBootstrapError) }
    Assert $bootstrapRejectedName "Windows PowerShell host bootstrap respects native architecture and name validation: $bootstrapFailure"

    $laptopProbe = "$scratch\bootstrap-laptop.ps1"
    [IO.File]::WriteAllText($laptopProbe, @"
param([string]`$InstallRoot)
`$ErrorActionPreference = 'Stop'
. '$source\lib\Bootstrap.ps1'
if (`$PSVersionTable.PSVersion.Major -lt 6) {
    function Get-Command { return @{ Source = '$shell' } }
}
Enter-WezboxPowerShell -Script `$PSCommandPath -Parameters `$PSBoundParameters -InstallRoot `$InstallRoot -Role Laptop
Write-Output 'laptop-bootstrap-ok'
"@)
    $output = Invoke-WezboxNative $windowsPowerShell @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        $laptopProbe, '-InstallRoot', "$scratch\bootstrap laptop")
    Assert ($output -eq 'laptop-bootstrap-ok') 'Windows PowerShell laptop bootstrap relaunches in existing supported pwsh'

    $laptopRejectedName = $false
    try {
        # Invalid name fails before tools, broker calls, PATH updates or profile installation.
        Invoke-WezboxNative $shell @('-NoProfile', '-File', "$source\setup-laptop.ps1", '-Kettlebridge',
            '-Name', 'invalid name', '-InstallRoot', "$scratch\bootstrap kettlebridge") | Out-Null
    }
    catch { $laptopRejectedName = $_.Exception.Message.Contains('Use a name starting') }
    Assert $laptopRejectedName 'Kettlebridge laptop entry point accepts native platform and reaches name validation'

    $invalidLaptopProbe = "$scratch\bootstrap-invalid-laptop.ps1"
    [IO.File]::WriteAllText($invalidLaptopProbe, @"
`$ErrorActionPreference = 'Stop'
function Get-Command { return @{ Source = '$shell' } }
& '$source\setup-laptop.ps1' -Kettlebridge -Name 'invalid name' -InstallRoot '$scratch\bootstrap invalid laptop'
exit `$LASTEXITCODE
"@)
    $laptopRejectedName = $false
    try {
        Invoke-WezboxNative $windowsPowerShell @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $invalidLaptopProbe) | Out-Null
    }
    catch { $laptopRejectedName = $_.Exception.Message.Contains('Use a name starting') }
    Assert $laptopRejectedName 'Real PS5.1 handoff propagates setup failure instead of the successful version-probe exit code'
}
