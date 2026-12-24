Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Bootstrap.ps1"

function Assert-WezboxName {
    param([string]$Name)
    if ($Name -cnotmatch '^[A-Za-z][A-Za-z0-9_-]{0,31}$') {
        throw 'Use a name starting with a letter, followed by up to 31 letters, digits, underscores or hyphens.'
    }
    if ($Name -match '^(list|stop|CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$') {
        throw "Reserved connection name: $Name"
    }
}

function Write-WezboxText {
    param([string]$Path, [string]$Text)
    Write-WezboxPlatformText $Path $Text
}

function Read-WezboxSharedText {
    param([string]$Path)
    $stream = [IO.FileStream]::new($Path, 'Open', 'Read', [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    $reader = [IO.StreamReader]::new($stream)
    try { return $reader.ReadToEnd() }
    finally { $reader.Dispose() }
}

function Save-WezboxJson {
    param([string]$Path, $Value)
    $temporary = "$Path.new"
    Write-WezboxText $temporary ($Value | ConvertTo-Json -Depth 10)
    for ($attempt = 0; ; $attempt++) {
        try { [IO.File]::Move($temporary, $Path, $true); break }
        catch [IO.IOException], [UnauthorizedAccessException] {
            if ($attempt -ge 9) { throw }
            Start-Sleep -Milliseconds 20
        }
    }
}

function Read-WezboxClientState {
    param([string]$Path)
    try { return Read-WezboxSharedText $Path | ConvertFrom-Json }
    catch { return $null }
}

function Protect-WezboxDirectory {
    param([string]$Path)
    Protect-WezboxPlatformDirectory $Path
}

function ConvertTo-WezboxLuaString {
    param([string]$Value)
    return "'" + $Value.Replace('\', '\\').Replace("'", "\'").Replace("`r", '\r').Replace("`n", '\n') + "'"
}

function Invoke-WezboxNative {
    param([string]$Executable, [string[]]$Arguments)
    $info = [Diagnostics.ProcessStartInfo]::new($Executable)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($info)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        $output = $stdout.GetAwaiter().GetResult()
        $errorText = $stderr.GetAwaiter().GetResult()
        if ($process.ExitCode -ne 0) {
            throw "$([IO.Path]::GetFileName($Executable)) $($Arguments -join ' ') failed (exit $($process.ExitCode)):`n$output`n$errorText"
        }
        return $output.TrimEnd()
    }
    finally { $process.Dispose() }
}

function Get-WezboxMacLaptopTools {
    param([string]$Version, [string[]]$WeztermDirectories, [string]$Devtunnel)
    if (-not $WeztermDirectories) {
        $command = Get-Command wezterm -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        $WeztermDirectories = @()
        if ($command) {
            $resolved = [IO.File]::ResolveLinkTarget($command.Source, $true)
            $executable = if ($resolved) { $resolved.FullName } else { $command.Source }
            $WeztermDirectories += Split-Path $executable -Parent
        }
        $WeztermDirectories += @('/Applications/WezTerm.app/Contents/MacOS', "$HOME/Applications/WezTerm.app/Contents/MacOS")
    }
    $directory = $null
    foreach ($candidate in $WeztermDirectories) {
        if ((Test-Path -LiteralPath (Join-Path $candidate 'wezterm') -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $candidate 'wezterm-gui') -PathType Leaf)) {
            $directory = [IO.Path]::GetFullPath($candidate)
            break
        }
    }
    if (-not $directory) {
        throw "Install the trusted macOS WezTerm $Version app first, in /Applications or ~/Applications, or expose its binaries on PATH. This preview does not download macOS dependencies."
    }
    foreach ($binary in @('wezterm', 'wezterm-gui')) {
        $actual = Invoke-WezboxNative (Join-Path $directory $binary) @('--version')
        if ($actual -cnotmatch ('\A(?:wezterm|wezterm-gui) ' + [regex]::Escape($Version) + '\z')) {
            throw "The macOS $binary must be the pinned WezTerm $Version build; found: $actual"
        }
    }
    if (-not $Devtunnel) {
        $command = Get-Command devtunnel -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) { $Devtunnel = $command.Source }
    }
    if (-not $Devtunnel -or -not (Test-Path -LiteralPath $Devtunnel -PathType Leaf)) {
        throw 'Install the trusted Microsoft Dev Tunnel CLI for macOS and expose devtunnel on PATH. No login or download was started.'
    }
    return @{
        directory = $directory; version = $Version; devtunnel = $Devtunnel
        pwsh = (Get-Process -Id $PID).Path
    }
}

function Get-WezboxTools {
    param([string]$InstallRoot, [string]$SourceRoot, [switch]$Laptop)
    $platform = Get-WezboxPlatform
    if (-not $Laptop) { Assert-WezboxPlatformCapability Host $platform }
    $dependency = (Get-Content "$SourceRoot/dependencies.json" -Raw | ConvertFrom-Json).wezterm
    if ($platform.isMacOS) { return Get-WezboxMacLaptopTools $dependency.version }
    $directory = Join-Path $InstallRoot "tools\wezterm-$($dependency.version)"
    $required = @('wezterm.exe', 'wezterm-mux-server.exe', 'OpenConsole.exe', 'conpty.dll')
    if ($Laptop) { $required += 'wezterm-gui.exe' }
    $missing = @($required | Where-Object { -not (Test-Path (Join-Path $directory $_)) })
    if ($missing.Count) {
        $temporary = Join-Path $InstallRoot ("download-" + [guid]::NewGuid())
        [IO.Directory]::CreateDirectory($temporary) | Out-Null
        try {
            $archive = Join-Path $temporary 'wezterm.zip'
            $url = "https://github.com/wezterm/wezterm/releases/download/$($dependency.version)/WezTerm-windows-$($dependency.version).zip"
            Invoke-WebRequest $url -OutFile $archive
            if ((Get-FileHash $archive -Algorithm SHA256).Hash -ne $dependency.sha256) {
                throw 'WezTerm download checksum mismatch.'
            }
            Expand-Archive $archive -DestinationPath "$temporary\expanded"
            $binary = @(Get-ChildItem "$temporary\expanded" -Filter wezterm.exe -Recurse)
            if ($binary.Count -ne 1) { throw 'Unexpected WezTerm archive structure.' }
            [IO.Directory]::CreateDirectory($directory) | Out-Null
            if ($Laptop) {
                Copy-Item "$($binary[0].DirectoryName)\*" $directory -Recurse -Force
            }
            else {
                foreach ($file in $required) {
                    Copy-Item (Join-Path $binary[0].DirectoryName $file) $directory -Force
                }
            }
        }
        finally { if (Test-Path $temporary) { Remove-Item -LiteralPath $temporary -Recurse -Force } }
    }
    foreach ($file in $required) {
        $expected = $dependency.files.PSObject.Properties[$file].Value
        if ((Get-FileHash (Join-Path $directory $file) -Algorithm SHA256).Hash -ne $expected) {
            throw "Unexpected WezTerm binary checksum: $file"
        }
    }
    $tunnel = Get-Command devtunnel.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $tunnelPath = if ($tunnel) { $tunnel.Source } else { Join-Path $InstallRoot 'tools\devtunnel.exe' }
    if (-not (Test-Path $tunnelPath)) {
        $download = "$tunnelPath.download.exe"
        try {
            Invoke-WebRequest 'https://aka.ms/TunnelsCliDownload/win-x64' -OutFile $download
            $signature = Get-AuthenticodeSignature $download
            if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation[, ]') {
                throw 'The Dev Tunnel download is not validly signed by Microsoft.'
            }
            Move-Item $download $tunnelPath
        }
        finally { if (Test-Path $download) { Remove-Item $download } }
    }
    return @{
        directory = $directory
        version = $dependency.version
        devtunnel = $tunnelPath
        pwsh = (Get-Process -Id $PID).Path
    }
}

function Assert-WezboxTunnelLogin {
    param([string]$Executable)
    try { Invoke-WezboxNative $Executable @('user', 'show', '--json') | Out-Null }
    catch {
        throw "Dev Tunnel authentication is unavailable. No login was started. Run `"$Executable`" user login explicitly on this machine, then rerun setup. Original error: $($_.Exception.Message)"
    }
}

function New-WezboxCertificates {
    param([string]$Directory, [string]$Username)
    Protect-WezboxDirectory $Directory
    $files = @('ca.pem', 'ca-key.pem', 'server.pem', 'server-key.pem', 'client.pem', 'client-key.pem')
    $existing = @($files | Where-Object { Test-Path (Join-Path $Directory $_) })
    if ($existing.Count -eq $files.Count) { return }
    if ($existing.Count) { throw "Incomplete certificate material in $Directory; refusing to replace it." }
    $start = [DateTimeOffset]::UtcNow.AddMinutes(-5)
    $keys = @()
    $certificates = @()
    try {
        $caKey = [Security.Cryptography.RSA]::Create(3072)
        $keys += $caKey
        $caRequest = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
            'CN=Wezbox Private CA', $caKey, [Security.Cryptography.HashAlgorithmName]::SHA256,
            [Security.Cryptography.RSASignaturePadding]::Pkcs1)
        $caRequest.CertificateExtensions.Add(
            [Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true, $false, 0, $true))
        $caRequest.CertificateExtensions.Add(
            [Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new('KeyCertSign,CrlSign', $true))
        $ca = $caRequest.CreateSelfSigned($start, $start.AddYears(5))
        $certificates += $ca
        Write-WezboxText "$Directory\ca.pem" $ca.ExportCertificatePem()
        Write-WezboxText "$Directory\ca-key.pem" $caKey.ExportPkcs8PrivateKeyPem()
        foreach ($role in @('server', 'client')) {
            $key = [Security.Cryptography.RSA]::Create(3072)
            $keys += $key
            $cn = if ($role -eq 'server') { 'localhost' } else { $Username }
            $dn = [Security.Cryptography.X509Certificates.X500DistinguishedName]::new('CN="' + $cn.Replace('"', '""') + '"')
            $request = [Security.Cryptography.X509Certificates.CertificateRequest]::new(
                $dn, $key, [Security.Cryptography.HashAlgorithmName]::SHA256,
                [Security.Cryptography.RSASignaturePadding]::Pkcs1)
            $request.CertificateExtensions.Add(
                [Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($false, $false, 0, $true))
            $request.CertificateExtensions.Add(
                [Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new('DigitalSignature,KeyEncipherment', $true))
            $eku = [Security.Cryptography.OidCollection]::new()
            $oid = if ($role -eq 'server') { '1.3.6.1.5.5.7.3.1' } else { '1.3.6.1.5.5.7.3.2' }
            $eku.Add([Security.Cryptography.Oid]::new($oid)) | Out-Null
            $request.CertificateExtensions.Add(
                [Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($eku, $true))
            if ($role -eq 'server') {
                $san = [Security.Cryptography.X509Certificates.SubjectAlternativeNameBuilder]::new()
                $san.AddDnsName('localhost')
                $san.AddIpAddress([Net.IPAddress]::Loopback)
                $request.CertificateExtensions.Add($san.Build())
            }
            $serial = [Security.Cryptography.RandomNumberGenerator]::GetBytes(16)
            $serial[0] = ($serial[0] -band 0x7f) -bor 1
            $certificate = $request.Create($ca, $start, $start.AddYears(2), $serial)
            $certificates += $certificate
            Write-WezboxText "$Directory\$role.pem" $certificate.ExportCertificatePem()
            Write-WezboxText "$Directory\$role-key.pem" $key.ExportPkcs8PrivateKeyPem()
        }
    }
    finally {
        foreach ($object in $certificates + $keys) { $object.Dispose() }
    }
}

function Get-WezboxPasswordBytes {
    param([Security.SecureString]$Password)
    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Password)
    try {
        $text = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        if ($text.Length -lt 12) { throw 'Use a pairing password of at least 12 characters.' }
        return ,([Text.Encoding]::UTF8.GetBytes($text))
    }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
}

function Protect-WezboxPairing {
    param($Payload, [Security.SecureString]$Password)
    $passwordBytes = Get-WezboxPasswordBytes $Password
    $salt = [Security.Cryptography.RandomNumberGenerator]::GetBytes(32)
    $nonce = [Security.Cryptography.RandomNumberGenerator]::GetBytes(12)
    $key = [Security.Cryptography.Rfc2898DeriveBytes]::Pbkdf2(
        $passwordBytes, $salt, 210000, [Security.Cryptography.HashAlgorithmName]::SHA256, 32)
    $plaintext = [Text.Encoding]::UTF8.GetBytes(($Payload | ConvertTo-Json -Depth 5 -Compress))
    $ciphertext = [byte[]]::new($plaintext.Length)
    $tag = [byte[]]::new(16)
    $cipher = [Security.Cryptography.AesGcm]::new($key, 16)
    try {
        $cipher.Encrypt($nonce, $plaintext, $ciphertext, $tag)
        return @{
            schema = 1
            salt = [Convert]::ToBase64String($salt)
            nonce = [Convert]::ToBase64String($nonce)
            tag = [Convert]::ToBase64String($tag)
            ciphertext = [Convert]::ToBase64String($ciphertext)
        }
    }
    finally {
        $cipher.Dispose()
        [Array]::Clear($passwordBytes)
        [Array]::Clear($key)
        [Array]::Clear($plaintext)
    }
}

function Unprotect-WezboxPairing {
    param($Envelope, [Security.SecureString]$Password)
    if ($Envelope.schema -ne 1) { throw 'Unsupported pairing file format.' }
    $passwordBytes = Get-WezboxPasswordBytes $Password
    $salt = [Convert]::FromBase64String($Envelope.salt)
    $nonce = [Convert]::FromBase64String($Envelope.nonce)
    $tag = [Convert]::FromBase64String($Envelope.tag)
    $ciphertext = [Convert]::FromBase64String($Envelope.ciphertext)
    if ($salt.Length -ne 32 -or $nonce.Length -ne 12 -or $tag.Length -ne 16 -or $ciphertext.Length -gt 65536) {
        throw 'Invalid pairing file.'
    }
    $key = [Security.Cryptography.Rfc2898DeriveBytes]::Pbkdf2(
        $passwordBytes, $salt, 210000, [Security.Cryptography.HashAlgorithmName]::SHA256, 32)
    $plaintext = [byte[]]::new($ciphertext.Length)
    $cipher = [Security.Cryptography.AesGcm]::new($key, 16)
    try {
        $cipher.Decrypt($nonce, $ciphertext, $tag, $plaintext)
        return ([Text.Encoding]::UTF8.GetString($plaintext) | ConvertFrom-Json)
    }
    finally {
        $cipher.Dispose()
        [Array]::Clear($passwordBytes)
        [Array]::Clear($key)
        [Array]::Clear($plaintext)
    }
}

function Assert-WezboxPairing {
    param($Payload, [string]$Version)
    Assert-WezboxName $Payload.name
    $hasOwnership = if ($Payload -is [Collections.IDictionary]) { $Payload.Contains('singleInteractiveClient') }
        else { $null -ne $Payload.PSObject.Properties['singleInteractiveClient'] }
    if ($hasOwnership -and $Payload.singleInteractiveClient -isnot [bool]) {
        throw 'Invalid pairing singleInteractiveClient metadata; expected a boolean.'
    }
    if ($Payload.schema -ne 1 -or $Payload.weztermVersion -ne $Version -or
        $Payload.tunnelId -cnotmatch '^[a-zA-Z0-9][a-zA-Z0-9.-]{2,150}$' -or
        ($Payload.port -isnot [long] -and $Payload.port -isnot [int]) -or
        $Payload.port -lt 1 -or $Payload.port -gt 65535) {
        throw 'Unsupported or invalid pairing data.'
    }
    $ca = [Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem($Payload.caPem)
    $client = [Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem($Payload.clientPem, $Payload.clientKeyPem)
    $chain = [Security.Cryptography.X509Certificates.X509Chain]::new()
    try {
        $chain.ChainPolicy.TrustMode = 'CustomRootTrust'
        $chain.ChainPolicy.CustomTrustStore.Add($ca) | Out-Null
        $chain.ChainPolicy.RevocationMode = 'NoCheck'
        $chain.ChainPolicy.ApplicationPolicy.Add([Security.Cryptography.Oid]::new('1.3.6.1.5.5.7.3.2')) | Out-Null
        if (-not $chain.Build($client) -or $client.GetNameInfo('SimpleName', $false) -cne $Payload.username) {
            throw 'Pairing certificate is expired, untrusted, or has an unexpected identity.'
        }
    }
    finally { $chain.Dispose(); $client.Dispose(); $ca.Dispose() }
}

function Write-WezboxServerConfig {
    param([string]$Path, [string]$Certificates, [int]$Port, [string]$PowerShell)
    $cert = ConvertTo-WezboxLuaString $Certificates
    $shell = ConvertTo-WezboxLuaString $PowerShell
    Write-WezboxText $Path @"
local cert = $cert
return {
  default_prog = { $shell, '-NoLogo' },
  tls_servers = {{
    bind_address = '127.0.0.1:$Port',
    pem_private_key = cert .. '\\server-key.pem',
    pem_cert = cert .. '\\server.pem',
    pem_root_certs = { cert .. '\\ca.pem' },
  }},
}
"@
}

function Write-WezboxClientConfig {
    param([string]$Path, [string]$Certificates, [string]$Name, [int]$Port,
        [string]$PowerShell, [string]$ProfilePath, [string]$PipeName,
        [int]$OwnerPid, [long]$OwnerStarted)
    Assert-WezboxName $Name
    $platform = Get-WezboxPlatform
    if ($ProfilePath) {
        if (-not $PowerShell) { throw 'Persistent client requires a PowerShell executable.' }
        if (-not $PipeName -and $platform.isWindows) { $PipeName = 'wezbox-' + [guid]::NewGuid().ToString('N') }
        Assert-WezboxPipeEndpoint $PipeName $platform
        if ($platform.isMacOS -and ($OwnerPid -le 0 -or $OwnerStarted -le 0)) { throw 'The Mac status helper requires its connector identity.' }
    }
    $clientKey = ConvertTo-WezboxLuaString (Join-Path $Certificates 'client-key.pem')
    $clientCert = ConvertTo-WezboxLuaString (Join-Path $Certificates 'client.pem')
    $rootCert = ConvertTo-WezboxLuaString (Join-Path $Certificates 'ca.pem')
    Write-WezboxText $Path @"
local config = {
  tls_clients = {{
    name = '$Name',
    remote_address = '127.0.0.1:$Port',
    expected_cn = 'localhost',
    pem_private_key = $clientKey,
    pem_cert = $clientCert,
    pem_root_certs = { $rootCert },
  }},
}
"@
    if ($ProfilePath) {
        $responseTimeout = 90
        if (Test-Path -LiteralPath $ProfilePath) {
            $savedProfile = Read-WezboxClientState $ProfilePath
            if ($savedProfile -and $savedProfile.PSObject.Properties['authMode'] -and $savedProfile.authMode -ceq 'kettlebridge') {
                $responseTimeout = 350
            }
        }
        $sessionId = if ($platform.isMacOS) { [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($PipeName)) } else { $PipeName }
        $ownerArguments = if ($platform.isMacOS) { "'-OwnerPid', '$OwnerPid', '-OwnerStarted', '$OwnerStarted'," } else { '' }
        $options = @"
local wezterm = require 'wezterm'
local appearance = wezterm.home_dir .. '/.config/wezterm/appearance.lua'
wezterm.add_to_config_reload_watch_list(appearance)
local appearance_file = io.open(appearance, 'rb')
if appearance_file then
  appearance_file:close()
  dofile(appearance)(config, wezterm)
end
config.enable_tab_bar = true
config.tab_bar_at_bottom = false
config.hide_tab_bar_if_only_one_tab = false
dofile($(ConvertTo-WezboxLuaString "$PSScriptRoot/RetainedClient.lua"))(config, wezterm, {
  name = '$Name',
  pipe = '$sessionId',
  response_timeout = $responseTimeout,
  status_command = {
    $(ConvertTo-WezboxLuaString $PowerShell), '-NoLogo', '-NoProfile', '-File',
    $(ConvertTo-WezboxLuaString "$PSScriptRoot/Invoke-Wezbox.ps1"),
    '-Mode', 'ConnectionStatus', '-ProfilePath', $(ConvertTo-WezboxLuaString $ProfilePath),
    '-PipeName', $(ConvertTo-WezboxLuaString $PipeName),
    $ownerArguments
  },
})
"@
        [IO.File]::AppendAllText($Path, "`n$options`n", [Text.UTF8Encoding]::new($false))
    }
    [IO.File]::AppendAllText($Path, "`nreturn config`n", [Text.UTF8Encoding]::new($false))
}

function Test-WezboxPort {
    param([int]$Port)
    $socket = [Net.Sockets.TcpClient]::new()
    try {
        $task = $socket.ConnectAsync('127.0.0.1', $Port)
        return ($task.Wait(500) -and $socket.Connected)
    }
    catch { return $false }
    finally { $socket.Dispose() }
}

function Get-WezboxForwardedPort {
    param([string]$Text, [int]$HostPort)
    if ($Text.LastIndexOf('Connection to client tunnel relay lost') -gt
        $Text.LastIndexOf('Connection to client tunnel relay restored')) { return 0 }
    $matches = [regex]::Matches($Text, "Forwarding from 127\.0\.0\.1:(\d+) to host port $HostPort(?:\.|\s|$)")
    if ($matches.Count) {
        $port = [int]$matches[$matches.Count - 1].Groups[1].Value
        if ($port -ge 1 -and $port -le 65535) { return $port }
    }
    return 0
}

function Start-WezboxClientTunnel {
    param($Profile, [string]$Directory, $Session)
    $stdout = Join-Path $Directory 'connect.stdout.log'
    $stderr = Join-Path $Directory 'connect.stderr.log'
    if ($Session) {
        $credential = & $Session.credentialProvider $Session
        $client = [WezboxKettlebridge]::Connect($Profile.devtunnel, $Profile.tunnelId, $credential.token, $stdout, $stderr)
        $credential = $null
    }
    else {
        Assert-WezboxTunnelLogin $Profile.devtunnel
        $client = Start-Process $Profile.devtunnel -ArgumentList @('connect', $Profile.tunnelId) `
            -NoNewWindow -PassThru -RedirectStandardOutput $stdout -RedirectStandardError $stderr
    }
    try {
        if ('WezboxProcessJob' -as [type]) { [WezboxProcessJob]::Include($client) }
        for ($attempt = 0; $attempt -lt 120; $attempt++) {
            if ($client.HasExited) {
                throw "Dev Tunnel exited ($($client.ExitCode)): $(Read-WezboxSharedText $stderr)"
            }
            $port = Get-WezboxForwardedPort (Read-WezboxSharedText $stdout) $Profile.port
            if ($port -and (Test-WezboxPort $port)) { return @{ process = $client; port = $port } }
            Start-Sleep -Milliseconds 500
        }
        throw "Tunnel was not ready after 60 seconds. See $stdout and $stderr"
    }
    catch {
        if (-not $client.HasExited) { Stop-Process -Id $client.Id -ErrorAction SilentlyContinue }
        $client.Dispose()
        throw
    }
}

function Install-WezboxRuntime {
    param([string]$InstallRoot, [string]$SourceRoot, [string]$PowerShell)
    $platform = Get-WezboxPlatform
    $comparison = if ($platform.isWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    foreach ($directory in @('lib', 'bin', 'profiles', 'exports', 'skills', 'docs')) {
        Protect-WezboxDirectory (Join-Path $InstallRoot $directory)
    }
    foreach ($file in @('Wezbox.psm1', 'Bootstrap.ps1', 'Platform.ps1', 'Invoke-Wezbox.ps1', 'ProcessJob.cs', 'MacWatchdog.ps1',
            'Connection.cs', 'ClientEvents.cs', 'Ownership.cs', 'RetainedClient.lua', 'Kettlebridge.psm1', 'KettlebridgeLocal.cs',
            'WezboxCommand.ps1', 'Exec.ps1', 'Exec.psm1', 'ExecRunner.ps1', 'ExecTransport.cs',
            'kettlebridge.html', 'kettlebridge-app.js', 'kettlebridge-qr-1.4.4.js', 'kettlebridge-qr.LICENSE')) {
        $from = [IO.Path]::GetFullPath("$SourceRoot/lib/$file")
        $to = [IO.Path]::GetFullPath("$InstallRoot/lib/$file")
        Assert-WezboxNotLink $to
        if (-not [string]::Equals($from, $to, $comparison)) { Copy-Item -LiteralPath $from -Destination $to -Force }
    }
    $skillDirectory = Join-Path $InstallRoot 'skills/wezbox-exec'
    Protect-WezboxDirectory $skillDirectory
    $skillSource = [IO.Path]::GetFullPath("$SourceRoot/skills/wezbox-exec/SKILL.md")
    $skillTarget = [IO.Path]::GetFullPath((Join-Path $skillDirectory 'SKILL.md'))
    Assert-WezboxNotLink $skillTarget
    if (-not [string]::Equals($skillSource, $skillTarget, $comparison)) {
        Copy-Item -LiteralPath $skillSource -Destination $skillTarget -Force
    }
    $docsDirectory = Join-Path $InstallRoot 'docs'
    Protect-WezboxDirectory $docsDirectory
    $docsSource = [IO.Path]::GetFullPath("$SourceRoot/docs/headless-exec.md")
    $docsTarget = [IO.Path]::GetFullPath((Join-Path $docsDirectory 'headless-exec.md'))
    Assert-WezboxNotLink $docsTarget
    if (-not [string]::Equals($docsSource, $docsTarget, $comparison)) {
        Copy-Item -LiteralPath $docsSource -Destination $docsTarget -Force
    }
    $manifest = "$InstallRoot/dependencies.json"
    Assert-WezboxNotLink $manifest
    if (-not [string]::Equals([IO.Path]::GetFullPath("$SourceRoot/dependencies.json"), [IO.Path]::GetFullPath($manifest), $comparison)) {
        Copy-Item -LiteralPath "$SourceRoot/dependencies.json" -Destination $manifest -Force
    }
    $bin = Join-Path $InstallRoot 'bin'
    $launcher = Join-Path $bin $(if ($platform.isWindows) { 'wezbox.cmd' } else { 'wezbox' })
    $runtime = [IO.Path]::GetFullPath("$InstallRoot/lib/WezboxCommand.ps1")
    Write-WezboxText $launcher (Get-WezboxLauncherText $PowerShell $runtime $platform)
    if ($platform.isMacOS) {
        [IO.File]::SetUnixFileMode($launcher, ([IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute))
        Write-Host ('For new terminals, add to your shell configuration: export PATH=' + (ConvertTo-WezboxShellString $bin) + ':"$PATH"')
    }
    else {
        $userPath = [string][Environment]::GetEnvironmentVariable('Path', 'User')
        if ($bin -notin @($userPath -split ';')) {
            [Environment]::SetEnvironmentVariable('Path', ($userPath.TrimEnd(';') + ';' + $bin).TrimStart(';'), 'User')
        }
    }
    $separator = [IO.Path]::PathSeparator
    if ($bin -notin @($env:PATH -split [regex]::Escape([string]$separator))) { $env:PATH = "$bin$separator$env:PATH" }
}

function Get-WezboxTaskPrefix {
    param([string]$InstallRoot, [string]$Name)
    $identity = if ((Get-WezboxPlatform).isWindows) { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
        else { [Environment]::UserName + '|' + $HOME }
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("$identity|$InstallRoot")))
    return "Wezbox-$($hash.Substring(0, 10))-$Name"
}

function Assert-WezboxPrivateTunnel {
    param([string]$Executable, [string]$Id, [int]$Port, [switch]$AllowMissingPort)
    $tunnel = (Invoke-WezboxNative $Executable @('show', $Id, '--json') | ConvertFrom-Json).tunnel
    if (@($tunnel.accessControl).Count) { throw 'Tunnel has explicit access grants. Refusing to broaden or change existing access.' }
    $ports = @($tunnel.ports | Where-Object { $null -ne $_ })
    if ($ports.Count -eq 0 -and $AllowMissingPort) { return }
    if ($ports.Count -ne 1 -or $ports[0].portNumber -ne $Port) { throw 'Tunnel must expose exactly the configured mux port.' }
    $access = (Invoke-WezboxNative $Executable @('access', 'list', $Id, '--port-number', "$Port", '--json') | ConvertFrom-Json).accessControlEntries
    if (@($access).Count) { throw 'Tunnel port has explicit access grants; owner-only access is required.' }
}

function Register-WezboxTasks {
    param($Profile, [string]$ProfilePath, [string]$InstallRoot)
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal -UserId $identity -LogonType Interactive -RunLevel Limited
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $identity
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit ([timespan]::Zero) -MultipleInstances IgnoreNew -RestartCount 3 `
        -RestartInterval (New-TimeSpan -Minutes 1) -StartWhenAvailable
    $runtime = "$InstallRoot\lib\Invoke-Wezbox.ps1"
    $actions = @{
        Mux = New-ScheduledTaskAction -Execute $Profile.pwsh -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$runtime`" -Mode Mux -ProfilePath `"$ProfilePath`""
        Tunnel = New-ScheduledTaskAction -Execute $Profile.devtunnel -Argument "host $($Profile.tunnelId)"
        Health = New-ScheduledTaskAction -Execute $Profile.pwsh -Argument "-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$runtime`" -Mode Health -ProfilePath `"$ProfilePath`""
    }
    foreach ($role in @('Mux', 'Tunnel', 'Health')) {
        $taskName = "$($Profile.taskPrefix)-$role"
        $existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
        $description = "Wezbox managed profile: $ProfilePath"
        if ($existing -and $existing.Description -cne $description) { throw "Refusing to replace unmanaged task $taskName" }
        if ($existing -and $existing.State -eq 'Running') { continue }
        $triggers = @($trigger)
        if ($role -eq 'Health') {
            $triggers += New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes 2)
        }
        $taskSettings = if ($role -eq 'Health') {
            New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                -ExecutionTimeLimit (New-TimeSpan -Minutes 2) -MultipleInstances IgnoreNew -StartWhenAvailable
        }
        else { $settings }
        Register-ScheduledTask -TaskName $taskName -Action $actions[$role] -Trigger $triggers `
            -Principal $principal -Settings $taskSettings -Description $description -Force | Out-Null
    }
}

function Get-WezboxUnusedPort {
    param([int[]]$Excluded)
    for ($attempt = 0; $attempt -lt 100; $attempt++) {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        try {
            $listener.Start()
            $port = $listener.LocalEndpoint.Port
            if ($port -notin $Excluded) { return $port }
        }
        finally { $listener.Stop() }
    }
    throw 'Could not allocate a free private mux port.'
}

function Assert-WezboxHostTakeoverAvailable {
    param([string]$Name, [string]$InstallRoot, [switch]$SingleInteractiveClient)
    if (-not $SingleInteractiveClient) { return }
    Assert-WezboxName $Name
    $profilePath = Join-Path ([IO.Path]::GetFullPath($InstallRoot)) "profiles\$Name\profile.json"
    if (-not (Test-Path -LiteralPath $profilePath)) { return }
    $profile = Get-Content -LiteralPath $profilePath -Raw | ConvertFrom-Json
    if ($profile.PSObject.Properties['singleInteractiveClient'] -and $profile.singleInteractiveClient -eq $true) { return }
    # This preflight also runs before the PowerShell bootstrap can install tools.
    # Never move a live mux listener or restart the task: its shells must survive.
    $task = Get-ScheduledTask -TaskName "$($profile.taskPrefix)-Mux" -ErrorAction SilentlyContinue
    if ((Test-WezboxPort $profile.port) -or
        ($task -and $task.State -eq 'Running' -and $task.Description -ceq "Wezbox managed profile: $profilePath")) {
        throw 'Cannot enable -SingleInteractiveClient while the existing mux listener or managed Mux task is running. No host files were changed. Arrange a maintenance window and stop it yourself only after preserving your shells, then rerun setup.'
    }
}

function Install-WezboxHost {
    param([string]$Name, [int]$Port, [string]$InstallRoot, [string]$SourceRoot, [Security.SecureString]$PairingPassword,
        [switch]$SingleInteractiveClient)
    Assert-WezboxPlatformCapability Host
    if (-not $Name) { $Name = Read-Host 'Name for this DevBox (for example, Work)' }
    Assert-WezboxName $Name
    $InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
    $directory = Join-Path $InstallRoot "profiles\$Name"
    $profilePath = Join-Path $directory 'profile.json'
    $config = Join-Path $directory 'wezterm.lua'
    $profile = $null
    if (Test-Path -LiteralPath $profilePath) {
        $profile = Get-Content -LiteralPath $profilePath -Raw | ConvertFrom-Json
        if ($profile.role -ne 'host' -or ($Port -ne 0 -and $Port -ne $profile.port)) {
            throw 'Existing profile has a different role or port; choose another name.'
        }
    }
    Assert-WezboxHostTakeoverAvailable -Name $Name -InstallRoot $InstallRoot -SingleInteractiveClient:$SingleInteractiveClient
    Initialize-WezboxRoot $InstallRoot
    Protect-WezboxDirectory $InstallRoot
    $tools = Get-WezboxTools $InstallRoot $SourceRoot
    Assert-WezboxTunnelLogin $tools.devtunnel
    Install-WezboxRuntime $InstallRoot $SourceRoot $tools.pwsh
    Protect-WezboxDirectory $directory
    if (-not $profile) {
        if ($Port -eq 0) {
            $reserved = @(Get-ChildItem "$InstallRoot\profiles" -Filter profile.json -Recurse | ForEach-Object {
                $saved = Get-Content $_.FullName -Raw | ConvertFrom-Json
                $saved.port
                if ($saved.PSObject.Properties['muxPort']) { $saved.muxPort }
            })
            $Port = 9879
            while ($Port -lt 65535 -and ($Port -in $reserved -or (Test-WezboxPort $Port))) { $Port++ }
        }
        if (Test-WezboxPort $Port) { throw "Port $Port is already occupied." }
        $profile = [pscustomobject]@{
            schema = 1; role = 'host'; name = $Name; port = $Port
            username = [Security.Principal.WindowsIdentity]::GetCurrent().Name.Split('\')[-1]
            tunnelId = "wezbox-$($Name.ToLowerInvariant())-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
            tunnelCreated = $false; weztermVersion = $tools.version
            devtunnel = $tools.devtunnel; pwsh = $tools.pwsh
            weztermDirectory = $tools.directory; config = $config
            taskPrefix = Get-WezboxTaskPrefix $InstallRoot $Name
        }
        Save-WezboxJson $profilePath $profile
    }
    # Absence means legacy/off. An existing opt-in survives every rerun, including
    # an explicitly false switch; setup does not silently downgrade an enabled host.
    $ownershipEnabled = $profile.PSObject.Properties['singleInteractiveClient'] -and $profile.singleInteractiveClient -eq $true
    if ($SingleInteractiveClient -and -not $ownershipEnabled) {
        $reserved = @($profile.port) + @(Get-ChildItem "$InstallRoot\profiles" -Filter profile.json -Recurse | ForEach-Object {
            $saved = Get-Content $_.FullName -Raw | ConvertFrom-Json
            $saved.port
            if ($saved.PSObject.Properties['muxPort']) { $saved.muxPort }
        })
        $profile | Add-Member -NotePropertyName muxPort -NotePropertyValue (Get-WezboxUnusedPort -Excluded $reserved) -Force
        $profile | Add-Member -NotePropertyName singleInteractiveClient -NotePropertyValue $true -Force
        Save-WezboxJson $profilePath $profile
        $ownershipEnabled = $true
    }
    $muxPort = $profile.port
    if ($ownershipEnabled) {
        if (-not $profile.PSObject.Properties['muxPort'] -or
            $profile.muxPort -lt 1 -or $profile.muxPort -gt 65535 -or $profile.muxPort -eq $profile.port) {
            throw 'Enabled host profile requires a separate valid muxPort; refusing to replace its persisted configuration.'
        }
        $muxPort = $profile.muxPort
        Write-Warning 'Single interactive client is enabled. Every connecting client needs the current Wezbox runtime; direct legacy mux clients are rejected.'
    }
    New-WezboxCertificates "$directory\certs" $profile.username
    Write-WezboxServerConfig $config "$directory\certs" $muxPort $profile.pwsh
    if (-not $profile.tunnelCreated) {
        $created = Invoke-WezboxNative $profile.devtunnel @('create', $profile.tunnelId, '--expiration', '30d', '--json') | ConvertFrom-Json
        $profile.tunnelId = $created.tunnel.tunnelId
        $profile.tunnelCreated = $true
        Save-WezboxJson $profilePath $profile
    }
    Assert-WezboxPrivateTunnel $profile.devtunnel $profile.tunnelId $profile.port -AllowMissingPort
    $tunnel = (Invoke-WezboxNative $profile.devtunnel @('show', $profile.tunnelId, '--json') | ConvertFrom-Json).tunnel
    if (@($tunnel.ports | Where-Object { $null -ne $_ }).Count -eq 0) {
        Invoke-WezboxNative $profile.devtunnel @('port', 'create', $profile.tunnelId, '-p', "$($profile.port)", '--protocol', 'auto', '--json') | Out-Null
    }
    Assert-WezboxPrivateTunnel $profile.devtunnel $profile.tunnelId $profile.port
    Register-WezboxTasks $profile $profilePath $InstallRoot
    foreach ($role in @('Mux', 'Tunnel')) {
        if ((Get-ScheduledTask -TaskName "$($profile.taskPrefix)-$role").State -ne 'Running') {
            Start-ScheduledTask -TaskName "$($profile.taskPrefix)-$role"
        }
    }
    $ready = $false
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        $tunnel = (Invoke-WezboxNative $profile.devtunnel @('show', $profile.tunnelId, '--json') | ConvertFrom-Json).tunnel
        if ((Test-WezboxPort $profile.port) -and $tunnel.hostConnections -gt 0) { $ready = $true; break }
        Start-Sleep -Seconds 2
    }
    if (-not $ready) { throw "Host is not ready. Inspect $directory\mux.log and scheduled task results; credentials were preserved." }
    if (-not $PairingPassword) { $PairingPassword = Read-Host 'Create a pairing password (at least 12 characters)' -AsSecureString }
    $payload = @{
        schema = 1; name = $Name; tunnelId = $profile.tunnelId; port = $profile.port
        username = $profile.username; weztermVersion = $profile.weztermVersion
        caPem = [IO.File]::ReadAllText("$directory\certs\ca.pem")
        clientPem = [IO.File]::ReadAllText("$directory\certs\client.pem")
        clientKeyPem = [IO.File]::ReadAllText("$directory\certs\client-key.pem")
    }
    if ($profile.PSObject.Properties['singleInteractiveClient']) {
        $payload.singleInteractiveClient = [bool]$profile.singleInteractiveClient
    }
    $pairing = Join-Path $InstallRoot "exports\$Name.wezbox"
    Save-WezboxJson $pairing (Protect-WezboxPairing $payload $PairingPassword)
    Write-Host "DevBox '$Name' is ready. Securely transfer this encrypted file to your laptop:"
    Write-Host $pairing
    Write-Host 'Run setup-laptop.ps1 there and enter the same pairing password. No CA/server private key is exported.'
}

function Install-WezboxLaptop {
    param([string]$PairingFile, [string]$Name, [string]$InstallRoot, [string]$SourceRoot,
        [Security.SecureString]$PairingPassword, [switch]$NoConnect)
    Assert-WezboxLaptopSetup -NoConnect:$NoConnect
    if (-not $PairingFile) { $PairingFile = (Read-Host 'Path to the encrypted .wezbox pairing file').Trim('"') }
    if ((Get-Item -LiteralPath $PairingFile).Length -gt 131072) { throw 'Pairing file is too large.' }
    if (-not $PairingPassword) { $PairingPassword = Read-Host 'Pairing password' -AsSecureString }
    $payload = Unprotect-WezboxPairing (Get-Content -LiteralPath $PairingFile -Raw | ConvertFrom-Json) $PairingPassword
    $version = (Get-Content "$SourceRoot\dependencies.json" -Raw | ConvertFrom-Json).wezterm.version
    Assert-WezboxPairing $payload $version
    if (-not $Name) {
        $Name = Read-Host "Local connection name [$($payload.name)]"
        if (-not $Name) { $Name = $payload.name }
    }
    Assert-WezboxName $Name
    $InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
    Initialize-WezboxRoot $InstallRoot
    Protect-WezboxDirectory $InstallRoot
    $directory = Join-Path $InstallRoot "profiles\$Name"
    Protect-WezboxDirectory $directory
    $profilePath = Join-Path $directory 'profile.json'
    if (Test-Path $profilePath) {
        $existing = Get-Content $profilePath -Raw | ConvertFrom-Json
        if ($existing.role -ne 'laptop' -or $existing.tunnelId -cne $payload.tunnelId -or
            [IO.File]::ReadAllText("$directory\certs\client.pem") -cne $payload.clientPem) {
            throw 'Name already belongs to a different connection; choose another name.'
        }
    }
    $tools = Get-WezboxTools $InstallRoot $SourceRoot -Laptop
    Assert-WezboxTunnelLogin $tools.devtunnel
    Install-WezboxRuntime $InstallRoot $SourceRoot $tools.pwsh
    Protect-WezboxDirectory "$directory\certs"
    foreach ($entry in @{ 'ca.pem' = $payload.caPem; 'client.pem' = $payload.clientPem; 'client-key.pem' = $payload.clientKeyPem }.GetEnumerator()) {
        Write-WezboxText "$directory\certs\$($entry.Key)" $entry.Value
    }
    $profile = @{
        schema = 1; role = 'laptop'; name = $Name; port = $payload.port
        tunnelId = $payload.tunnelId; devtunnel = $tools.devtunnel; pwsh = $tools.pwsh
        weztermDirectory = $tools.directory; config = "$directory\wezterm.lua"
    }
    $hasOwnership = if ($payload -is [Collections.IDictionary]) { $payload.Contains('singleInteractiveClient') }
        else { $null -ne $payload.PSObject.Properties['singleInteractiveClient'] }
    if ($hasOwnership) { $profile.singleInteractiveClient = $payload.singleInteractiveClient }
    Save-WezboxJson $profilePath $profile
    Write-Host "Installed. In a new terminal: wezbox $Name"
    Write-Host 'Your existing WezTerm installation and configuration were not modified.'
    if (-not $NoConnect) { & $tools.pwsh -NoProfile -File "$InstallRoot\lib\Invoke-Wezbox.ps1" $Name }
}
