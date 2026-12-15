[CmdletBinding()]
param([string]$WeztermDirectory)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
Import-Module "$source\lib\Wezbox.psm1" -Force -DisableNameChecking
$scratch = Join-Path ([IO.Path]::GetTempPath()) ("wezbox-tests-" + [guid]::NewGuid())
$script:checks = 0
$process = $null

function Assert {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:checks++
}

function Assert-Throws {
    param([scriptblock]$Action, [string]$Message)
    $threw = $false
    try { & $Action | Out-Null } catch { $threw = $true }
    Assert $threw $Message
}

function Start-TestProcess {
    param([string]$Executable, [string[]]$Arguments)
    $info = [Diagnostics.ProcessStartInfo]::new($Executable)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    return [Diagnostics.Process]::Start($info)
}

try {
    Protect-WezboxDirectory $scratch
    foreach ($file in Get-ChildItem $source -Recurse -Include *.ps1, *.psm1) {
        $errors = $null
        [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$errors) | Out-Null
        Assert ($errors.Count -eq 0) "PowerShell parses: $($file.Name): $errors"
    }
    foreach ($name in @('Work', 'Box-2', 'my_box')) { Assert-WezboxName $name; $script:checks++ }
    foreach ($name in @('', '..', '../escape', '..\escape', 'a b', 'list;exit', ('a' * 33), 'list', 'STOP', 'NUL', 'COM1')) {
        Assert-Throws { Assert-WezboxName $name } "Reject unsafe name: $name"
    }
    $lua = ConvertTo-WezboxLuaString "C:\Users\O'Brien`n"
    Assert ($lua -eq "'C:\\Users\\O\'Brien\n'") 'Lua strings escape paths, quotes and newlines'
    Assert ((Get-WezboxForwardedPort 'SSH: Forwarding from 127.0.0.1:9881 to host port 9879.' 9879) -eq 9881) 'Detect dynamically assigned local port'
    Assert ((Get-WezboxForwardedPort 'SSH: Forwarding from [::1]:9879 to host port 9879.' 9879) -eq 0) 'Ignore IPv6 forwarding records'
    Assert ((Get-WezboxForwardedPort 'Forwarding from 127.0.0.1:9879 to host port 98790.' 9879) -eq 0) 'Reject forwarding for a different host port'

    $acl = Get-Acl $scratch
    Assert $acl.AreAccessRulesProtected 'Private directory disables inherited ACLs'
    Assert ($acl.Access.Count -eq 3) 'Only user, SYSTEM and Administrators have private-directory access'
    Assert-Throws { Initialize-WezboxRoot $HOME } 'Refuse home directory installation'
    Write-WezboxText "$scratch\unrelated.txt" 'not an installation'
    Assert-Throws { Initialize-WezboxRoot $scratch } 'Refuse unrelated nonempty installation directory'
    Initialize-WezboxRoot "$scratch\managed"
    Initialize-WezboxRoot "$scratch\managed"
    Assert (Test-Path "$scratch\managed\wezbox-install.json") 'Installation root initialization is repeatable'
    $windowsPowerShell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $bootstrapRejectedName = $false
    $expectedBootstrapError = if ([Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() -eq 'X64') {
        'Use a name starting'
    } else { 'Windows x64 only' }
    try {
        Invoke-WezboxNative $windowsPowerShell @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
            "$source\setup-devbox.ps1", '-Name', 'invalid name', '-InstallRoot', "$scratch\bootstrap install") | Out-Null
    }
    catch { $bootstrapRejectedName = $_.Exception.Message.Contains($expectedBootstrapError) }
    Assert $bootstrapRejectedName 'Windows PowerShell bootstrap respects architecture and name validation'
    $username = [Security.Principal.WindowsIdentity]::GetCurrent().Name.Split('\')[-1]
    $certs = "$scratch\certs"
    New-WezboxCertificates $certs $username
    $hash = (Get-FileHash "$certs\client-key.pem").Hash
    New-WezboxCertificates $certs $username
    Assert ((Get-FileHash "$certs\client-key.pem").Hash -eq $hash) 'Rerunning certificate setup preserves client key'
    Protect-WezboxDirectory "$scratch\incomplete"
    Write-WezboxText "$scratch\incomplete\ca.pem" 'incomplete'
    Assert-Throws { New-WezboxCertificates "$scratch\incomplete" $username } 'Refuse partial certificate replacement'

    $version = (Get-Content "$source\dependencies.json" -Raw | ConvertFrom-Json).wezterm.version
    $payload = @{
        schema = 1; name = 'Work'; tunnelId = 'wezbox-work-01234567.usw2'; port = 9879
        username = $username; weztermVersion = $version
        caPem = [IO.File]::ReadAllText("$certs\ca.pem")
        clientPem = [IO.File]::ReadAllText("$certs\client.pem")
        clientKeyPem = [IO.File]::ReadAllText("$certs\client-key.pem")
    }
    $password = ConvertTo-SecureString 'test-only-long-passphrase' -AsPlainText -Force
    $envelope = Protect-WezboxPairing $payload $password
    Assert (($envelope | ConvertTo-Json) -notmatch 'PRIVATE KEY|CERTIFICATE|wezbox-work') 'Encrypted envelope exposes no credentials or metadata'
    $second = Protect-WezboxPairing $payload $password
    Assert ($envelope.ciphertext -ne $second.ciphertext) 'Pairing encryption uses fresh randomness'
    $decoded = Unprotect-WezboxPairing ($envelope | ConvertTo-Json | ConvertFrom-Json) $password
    Assert ($decoded.clientKeyPem -ceq $payload.clientKeyPem) 'Pairing decryption preserves client key'
    Assert-WezboxPairing $decoded $version
    $script:checks++
    Assert-Throws { Unprotect-WezboxPairing $envelope (ConvertTo-SecureString 'wrong-but-long-password' -AsPlainText -Force) } 'Reject wrong pairing password'
    Assert-Throws { Protect-WezboxPairing $payload (ConvertTo-SecureString 'short' -AsPlainText -Force) } 'Reject weak pairing password'
    $changed = $envelope.Clone()
    $bytes = [Convert]::FromBase64String($changed.ciphertext)
    $bytes[0] = $bytes[0] -bxor 1
    $changed.ciphertext = [Convert]::ToBase64String($bytes)
    Assert-Throws { Unprotect-WezboxPairing $changed $password } 'Reject tampered pairing ciphertext'
    $decoded.tunnelId = '-option'
    Assert-Throws { Assert-WezboxPairing $decoded $version } 'Reject tunnel ID option injection'
    $decoded.tunnelId = $payload.tunnelId
    $decoded.port = 65536
    Assert-Throws { Assert-WezboxPairing $decoded $version } 'Reject invalid remote port'
    $decoded.port = 9879
    $decoded.clientKeyPem = [IO.File]::ReadAllText("$certs\server-key.pem")
    Assert-Throws { Assert-WezboxPairing $decoded $version } 'Reject mismatched certificate/key'
    Save-WezboxJson "$scratch\pairing.wezbox" $envelope
    Assert ((Get-Content "$scratch\pairing.wezbox" -Raw | ConvertFrom-Json).schema -eq 1) 'Pairing file persists as JSON'
    Assert (-not (Test-Path "$scratch\pairing.wezbox.new")) 'Atomic JSON writer leaves no temporary file'
    $shell = (Get-Process -Id $PID).Path
    Write-WezboxServerConfig "$scratch\server.lua" $certs 19879 $shell
    Write-WezboxClientConfig "$scratch\client.lua" $certs 'Work' 19880
    Assert ([IO.File]::ReadAllText("$scratch\server.lua").Contains("bind_address = '127.0.0.1:19879'")) 'Server binds loopback only'
    Assert ([IO.File]::ReadAllText("$scratch\client.lua").Contains("expected_cn = 'localhost'")) 'Client keeps hostname verification'
    Assert (-not [IO.File]::ReadAllText("$scratch\client.lua").Contains('accept_invalid_hostnames')) 'Client never disables hostname verification'
    Assert ((Get-WezboxTaskPrefix $scratch Work) -ne (Get-WezboxTaskPrefix "$scratch\other" Work)) 'Task names isolate installation roots'

    $childScript = "$scratch\job-test.ps1"
    $childPid = "$scratch\child.pid"
    Write-WezboxText $childScript @"
Add-Type -Path '$source\lib\ProcessJob.cs'
[WezboxProcessJob]::Attach()
`$child = Start-Process '$shell' -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep 90') -PassThru -WindowStyle Hidden
[IO.File]::WriteAllText('$childPid', [string]`$child.Id)
Start-Sleep 90
"@
    $process = Start-TestProcess $shell @('-NoProfile', '-File', $childScript)
    for ($i = 0; $i -lt 40 -and -not (Test-Path $childPid); $i++) { Start-Sleep -Milliseconds 250 }
    Assert (Test-Path $childPid) 'Job wrapper starts child process'
    $childId = [int][IO.File]::ReadAllText($childPid)
    $childProcess = Get-Process -Id $childId -ErrorAction Stop
    Stop-Process -Id $process.Id
    $process.WaitForExit()
    Assert ($childProcess.WaitForExit(10000)) 'Stopping wrapper kills inherited child job'
    $childProcess.Dispose()
    $process.Dispose()
    $process = $null
    . "$PSScriptRoot\Provisioning.Tests.ps1"
    . "$PSScriptRoot\Connection.Tests.ps1"
    . "$PSScriptRoot\ClipboardImage.Tests.ps1"

    if ($WeztermDirectory) {
        $keys = Invoke-WezboxNative "$WeztermDirectory\wezterm.exe" @('--config-file', "$scratch\client.lua", 'show-keys')
        Assert (-not [string]::IsNullOrWhiteSpace($keys)) 'Actual WezTerm loads generated client configuration'
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        $port = $listener.LocalEndpoint.Port
        $listener.Stop()
        Write-WezboxServerConfig "$scratch\server.lua" $certs $port $shell
        $profilePath = "$scratch\profile.json"
        Save-WezboxJson $profilePath @{
            role = 'host'; username = $username; weztermDirectory = $WeztermDirectory; config = "$scratch\server.lua"
        }
        $process = Start-TestProcess $shell @('-NoProfile', '-File', "$source\lib\Invoke-Wezbox.ps1", '-Mode', 'Mux', '-ProfilePath', $profilePath)
        for ($i = 0; $i -lt 60 -and -not (Test-WezboxPort $port); $i++) { Start-Sleep -Milliseconds 250 }
        Assert (Test-WezboxPort $port) "Real headless mux starts: $(Read-WezboxSharedText "$scratch\mux.log")"
        $tcp = [Net.Sockets.TcpClient]::new('127.0.0.1', $port)
        $validation = [Net.Security.RemoteCertificateValidationCallback]{ param($sender, $cert, $chain, $errors) return $true }
        $tls = [Net.Security.SslStream]::new($tcp.GetStream(), $false, $validation)
        $clientCertificate = [Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPemFile("$certs\client.pem", "$certs\client-key.pem")
        $clientPfx = [Security.Cryptography.X509Certificates.X509Certificate2]::new($clientCertificate.Export('Pfx'))
        $collection = [Security.Cryptography.X509Certificates.X509CertificateCollection]::new()
        $collection.Add($clientPfx) | Out-Null
        try {
            $tls.AuthenticateAsClient('localhost', $collection, 'Tls12', $false)
            Assert ($tls.IsMutuallyAuthenticated) 'Real WezTerm mux accepts generated mutual TLS client certificate'
            Assert ($tls.RemoteCertificate.Subject -eq 'CN=localhost') 'Real mux presents expected server identity'
        }
        finally { $tls.Dispose(); $tcp.Dispose(); $clientPfx.Dispose(); $clientCertificate.Dispose() }
        Stop-Process -Id $process.Id
        $process.WaitForExit()
        for ($i = 0; $i -lt 20 -and (Test-WezboxPort $port); $i++) { Start-Sleep -Milliseconds 100 }
        Assert (-not (Test-WezboxPort $port)) 'Stopping mux wrapper leaves no orphaned listener'
        $process.Dispose()
        $process = $null
    }
    Write-Host "PASS: $script:checks checks"
}
finally {
    if ($process) {
        if (-not $process.HasExited) { Stop-Process -Id $process.Id -ErrorAction SilentlyContinue }
        $process.Dispose()
    }
    for ($attempt = 0; (Test-Path $scratch); $attempt++) {
        try { Remove-Item -LiteralPath $scratch -Recurse -Force; break }
        catch {
            if ($attempt -ge 99) { throw }
            Start-Sleep -Milliseconds 100
        }
    }
}
