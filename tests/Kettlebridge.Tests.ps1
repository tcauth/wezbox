[CmdletBinding()]
param([switch]$OsContracts, [string]$WeztermDirectory)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
Import-Module "$source/lib/Kettlebridge.psm1" -Force -DisableNameChecking
$script:checks = 0
function Assert([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:checks++
}
function Reject([scriptblock]$Action, [string]$Message) {
    $failed = $false
    try { & $Action | Out-Null } catch { $failed = $true }
    Assert $failed $Message
}
# Logic only: fixed inputs, no network, keys, processes, ACLs or wall-clock observations.
foreach ($bytes in @([byte[]]@(0), [byte[]]@(255,254,1), [Text.Encoding]::UTF8.GetBytes('exact UTF-8 雪'))) {
    $encoded = [WezboxKettlebridge]::Encode($bytes)
    Assert ([Convert]::ToHexString([WezboxKettlebridge]::Decode($encoded)) -ceq [Convert]::ToHexString($bytes)) 'Canonical base64url roundtrip'
}
foreach ($bad in @('', 'AA=', '+/8', 'AB', 'A', "AA`n")) { Reject { [WezboxKettlebridge]::Decode($bad) } 'Reject noncanonical base64url' }
Assert ([WezboxKettlebridge]::TextHash('abc') -ceq 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad') 'SHA-256 uses exact UTF-8'
Assert ([WezboxKettlebridge]::Proof('poll','run','id','challenge','digest',$null) -ceq "KBW1`npoll`nrun`nid`nchallenge`ndigest") 'Poll proof domain and no trailing newline'
Assert ([WezboxKettlebridge]::Proof('ack','run','id','challenge','digest','cipher') -ceq "KBW1`nack`nrun`nid`nchallenge`ndigest`ncipher") 'ACK binds ciphertext hash'
Reject { [WezboxKettlebridge]::Proof('request','r','i','c','d',$null) } 'Reject unknown proof action'
Assert ([WezboxKettlebridge]::Origin('https://EXAMPLE.com:443/') -ceq 'https://example.com') 'Canonical HTTPS origin'
foreach ($bad in @('http://example.com', 'https://a.example/path','https://user@example.com','https://example.com/?q=x','https://example.com/#fragment')) {
    Reject { [WezboxKettlebridge]::Origin($bad) } 'Reject untrusted origin shape'
}
Reject { [WezboxKettlebridge]::Json('{"version":1,"version":1}') } 'Duplicate protocol fields fail closed'
Reject { [WezboxKettlebridge]::Json('{"box":{"iv":"a","iv":"b"}}') } 'Nested duplicates fail closed'
Assert ($null -eq [WezboxKettlebridge]::Diagnostic('token=do-not-log')) 'Drop arbitrary CLI credential output'
Assert ($null -eq [WezboxKettlebridge]::Diagnostic('Forwarding from 127.0.0.1:1234 to host port 9879. secret')) 'Reject credential-bearing forwarding suffix'
Assert ([WezboxKettlebridge]::Diagnostic('SSH: Forwarding from 127.0.0.1:1234 to host port 9879.') -ceq 'Forwarding from 127.0.0.1:1234 to host port 9879.') 'Preserve normalized forwarding only'
Assert ([WezboxKettlebridge]::Diagnostic('Connection to client tunnel relay lost') -ceq 'Connection to client tunnel relay lost') 'Preserve transport state only'
foreach ($code in @('http-400','http-401','http-403','http-404','http-429','http-500','http-503','tls','timeout','network','response-type','response-size','response-json')) {
    $inner=[IO.IOException]::new('dummySECRET https://dummySECRET.example/token'); $inner.Data['KettlebridgeCode']=$code
    $outer=[Exception]::new('dummySECRET remote body', $inner); $outer.Data['KettlebridgeCode']='dummySECRET'
    try { throw $outer } catch { $category=Get-WezboxKettlebridgeSafeCategory $_ }
    Assert ($category -ceq $code) 'Safe category walks inner exceptions and preserves only an allowed code'
}
foreach ($bad in @('dummySECRET','http-403 dummySECRET',"tls`ndummySECRET",'HTTP-403','http-999',@{secret='dummySECRET'},403)) {
    $errorValue=[Exception]::new('dummySECRET'); $errorValue.Data['KettlebridgeCode']=$bad
    try { throw $errorValue } catch { $category=Get-WezboxKettlebridgeSafeCategory $_ }
    Assert ($category -ceq 'unexpected' -and -not $category.Contains('dummySECRET')) 'Malicious diagnostic data never becomes a category'
}
try { [WezboxKettlebridge]::Json('{"dummySECRET":') } catch { $category=Get-WezboxKettlebridgeSafeCategory $_ }
Assert ($category -ceq 'validation') 'Wrapped JSON validation errors have a controlled fallback'
if ($WeztermDirectory -and -not $OsContracts) { throw '-WeztermDirectory requires explicit -OsContracts.' }
if (-not $OsContracts) { Write-Host "PASS: $script:checks Kettlebridge logic checks (OS contracts not requested)"; return }
$platform = Get-WezboxPlatform
if ($WeztermDirectory) {
    if (-not $platform.isWindows) { throw '-WeztermDirectory exercises pinned Windows mux binaries and is Windows-only.' }
    $WeztermDirectory=[IO.Path]::GetFullPath($WeztermDirectory).TrimEnd('\', '/')
}

# Explicit opt-in: task-owned files/keys/listeners/processes only; no GUI, owner identity, real tunnels or installed runtime.
# Run in a fresh pwsh process: a ProcessJob type loaded by another suite requires its own attached supervisor.
$scratch = Join-Path $source ('.kettlebridge-test-' + [guid]::NewGuid().ToString('N'))
function Invoke-TestLauncher([string]$Launcher, [string[]]$Arguments) {
    if (-not $platform.isWindows) { return Invoke-WezboxNative $Launcher $Arguments }
    # cmd.exe uses its own quote rules, not the CommandLineToArgvW escaping used
    # by ProcessStartInfo.ArgumentList. This fixture uses only trusted arguments.
    $info=[Diagnostics.ProcessStartInfo]::new((Join-Path $env:SystemRoot 'System32/cmd.exe'))
    $info.UseShellExecute=$false; $info.RedirectStandardOutput=$true; $info.RedirectStandardError=$true
    $quoted=@($Arguments | ForEach-Object { '"' + $_ + '"' }) -join ' '
    $info.Arguments='/d /s /c ""' + $Launcher + '" ' + $quoted + '"'
    $process=[Diagnostics.Process]::Start($info)
    try {
        $output=$process.StandardOutput.ReadToEndAsync(); $errorText=$process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit(30000)) { throw 'Platform launcher fixture timed out.' }
        if ($process.ExitCode -ne 0) { throw "Platform launcher fixture failed: $($errorText.GetAwaiter().GetResult())" }
        return $output.GetAwaiter().GetResult().TrimEnd()
    }
    finally {
        if (-not $process.HasExited) { $process.Kill($true); $null=$process.WaitForExit(10000) }
        $process.Dispose()
    }
}
$objects = @(); $client = $null; $page = $null; $echo = $null; $mux = $null; $ipcRoot = $null
$oldTarget = $env:WEZBOX_TEST_TARGET; $oldLoggedOut = $env:WEZBOX_TEST_LOGGED_OUT
try {
    Protect-WezboxDirectory $scratch
    $now = [DateTimeOffset]::FromUnixTimeSeconds([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
    $key = [Security.Cryptography.RSA]::Create(3072); $objects += $key
    $caKey = [Security.Cryptography.RSA]::Create(3072); $objects += $caKey
    $req = [Security.Cryptography.X509Certificates.CertificateRequest]::new('CN=Task-owned Kettlebridge CA',$caKey,([Security.Cryptography.HashAlgorithmName]::SHA256),([Security.Cryptography.RSASignaturePadding]::Pkcs1))
    $req.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($true,$false,0,$true))
    $req.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new('KeyCertSign,CrlSign',$true))
    $ca = $req.CreateSelfSigned($now.AddMinutes(-5),$now.AddDays(2)); $objects += $ca
    function New-Leaf($Rsa, [string]$Cn = 'host-user', [string]$Eku = '1.3.6.1.5.5.7.3.2', [bool]$IsCa = $false, [string]$Usage = 'DigitalSignature,KeyEncipherment') {
        $dn=[Security.Cryptography.X509Certificates.X500DistinguishedName]::new("CN=$Cn")
        $r = [Security.Cryptography.X509Certificates.CertificateRequest]::new($dn,$Rsa,([Security.Cryptography.HashAlgorithmName]::SHA256),([Security.Cryptography.RSASignaturePadding]::Pkcs1))
        $r.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509BasicConstraintsExtension]::new($IsCa,$false,0,$true))
        $r.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509KeyUsageExtension]::new($Usage,$true))
        $oids = [Security.Cryptography.OidCollection]::new(); $oids.Add([Security.Cryptography.Oid]::new($Eku)) | Out-Null
        $r.CertificateExtensions.Add([Security.Cryptography.X509Certificates.X509EnhancedKeyUsageExtension]::new($oids,$true))
        return $r.Create($ca,$now.AddMinutes(-1),$now.AddHours(1),[Security.Cryptography.RandomNumberGenerator]::GetBytes(16))
    }
    $leaf = New-Leaf $key; $objects += $leaf
    $grant = [ordered]@{
        version=1; requestId=[WezboxKettlebridge]::Encode([byte[]]::new(32)); runId=[guid]::NewGuid().ToString('D')
        digest=('a'*64); target='Work'; username='host-user'; tunnelId='test.usw2'; port=9879
        weztermVersion='20240203-110809-5046fc22'; caPem=$ca.ExportCertificatePem(); clientPem=$leaf.ExportCertificatePem()
        clientKeyFingerprint=[WezboxKettlebridge]::Fingerprint($key); token='test-only-opaque'; expiresAt=$now.AddHours(1).ToString('o')
    }
    function Validate($G = $grant) {
        [WezboxKettlebridge]::ValidateGrant($key,($G | ConvertTo-Json -Compress),$grant.runId,$grant.requestId,$grant.digest,'Work',$grant.weztermVersion,$now)
    }
    Validate; $script:checks++
    $csr = [Security.Cryptography.X509Certificates.CertificateRequest]::LoadSigningRequestPem([WezboxKettlebridge]::Csr($key),([Security.Cryptography.HashAlgorithmName]::SHA256),'Default',([Security.Cryptography.RSASignaturePadding]::Pkcs1))
    Assert ([Convert]::ToHexString($csr.PublicKey.ExportSubjectPublicKeyInfo()) -ceq [Convert]::ToHexString($key.ExportSubjectPublicKeyInfo())) 'Locally generated CSR has valid signature and same SPKI'
    $payload = [WezboxKettlebridge]::Encode([Text.Encoding]::UTF8.GetBytes('{"version":1,"clientName":"雪"}'))
    $signature = [WezboxKettlebridge]::Decode([WezboxKettlebridge]::Sign($key,"KBW1`nrequest`n$payload"))
    Assert ($key.VerifyData([Text.Encoding]::UTF8.GetBytes("KBW1`nrequest`n$payload"),$signature,([Security.Cryptography.HashAlgorithmName]::SHA256),([Security.Cryptography.RSASignaturePadding]::Pkcs1))) 'Create proof signs encoded payload, not decoded JSON'
    Assert (-not $key.VerifyData([Text.Encoding]::UTF8.GetBytes("KBW1`nrequest`n$payload`n"),$signature,([Security.Cryptography.HashAlgorithmName]::SHA256),([Security.Cryptography.RSASignaturePadding]::Pkcs1))) 'Create proof rejects trailing newline'
    $receipt = @{requestId=$grant.requestId;runId=$grant.runId;challenge=[WezboxKettlebridge]::Encode([byte[]]::new(32));digest=[WezboxKettlebridge]::TextHash($payload);fingerprint=$grant.clientKeyFingerprint;expiresAt=$now.AddSeconds(180).ToString('o');approvalUrl="https://broker.example/wezbox/approve#$($grant.requestId)"}
    $code = [WezboxKettlebridge]::TextHash("$($receipt.requestId)`n$($receipt.digest)").Substring(0,8).ToUpperInvariant(); $receipt.code=$code.Substring(0,4)+'-'+$code.Substring(4)
    [WezboxKettlebridge]::ValidateReceipt(($receipt | ConvertTo-Json -Compress),'https://broker.example',$payload,$grant.clientKeyFingerprint,$now); $script:checks++
    foreach ($field in @('requestId','runId','digest','fingerprint','code','approvalUrl','expiresAt')) {
        $changed = $receipt.Clone(); $changed[$field] = 'substituted'
        Reject { [WezboxKettlebridge]::ValidateReceipt(($changed | ConvertTo-Json -Compress),'https://broker.example',$payload,$grant.clientKeyFingerprint,$now) } "Reject receipt substitution: $field"
    }
    foreach ($field in @('version','requestId','runId','digest','target','username','tunnelId','port','weztermVersion','clientKeyFingerprint','expiresAt')) {
        $changed = [ordered]@{}; foreach ($f in $grant.Keys) { $changed[$f]=$grant[$f] }
        $changed[$field] = switch ($field) { 'version' {2} 'port' {65536} 'tunnelId' {'--option'} 'expiresAt' {$now.AddSeconds(-1).ToString('o')} default {'substituted'} }
        Reject { Validate $changed } "Reject grant substitution: $field"
    }
    foreach ($variant in @(@{Cn='wrong-user'},@{Eku='1.3.6.1.5.5.7.3.1'},@{IsCa=$true},@{Usage='DigitalSignature'})) {
        $badLeaf = New-Leaf $key @variant
        try { $old=$grant.clientPem; $grant.clientPem=$badLeaf.ExportCertificatePem(); Reject { Validate } 'Reject wrong CN/EKU/CA/key-usage certificate' }
        finally { $grant.clientPem=$old; $badLeaf.Dispose() }
    }
    $otherKey = [Security.Cryptography.RSA]::Create(3072); $objects += $otherKey
    $badLeaf = New-Leaf $otherKey; $objects += $badLeaf
    $old=$grant.clientPem; $grant.clientPem=$badLeaf.ExportCertificatePem(); Reject { Validate } 'Reject different recipient key'; $grant.clientPem=$old
    $old=$grant.token; $grant.token='e30.'+[WezboxKettlebridge]::Encode([Text.Encoding]::UTF8.GetBytes('{"exp":1}'))+'.test'; Reject { Validate } 'JWT lifetime caps encrypted grant'; $grant.token=$old
    $aesKey = [Security.Cryptography.RandomNumberGenerator]::GetBytes(32); $iv=[Security.Cryptography.RandomNumberGenerator]::GetBytes(12)
    $plain = [Text.Encoding]::UTF8.GetBytes(($grant | ConvertTo-Json -Compress)); $cipher=[byte[]]::new($plain.Length); $tag=[byte[]]::new(16)
    $aes=[Security.Cryptography.AesGcm]::new($aesKey,16); $objects += $aes
    $aes.Encrypt($iv,$plain,$cipher,$tag,[Text.Encoding]::UTF8.GetBytes("KBW1`ngrant`n$($grant.runId)`n$($grant.requestId)`n$($grant.digest)"))
    $box = @{version=1;requestId=$grant.requestId;runId=$grant.runId;digest=$grant.digest;key=[WezboxKettlebridge]::Encode($key.Encrypt($aesKey,[Security.Cryptography.RSAEncryptionPadding]::OaepSHA256));iv=[WezboxKettlebridge]::Encode($iv);tag=[WezboxKettlebridge]::Encode($tag);ciphertext=[WezboxKettlebridge]::Encode($cipher)}
    $decrypted=[WezboxKettlebridge]::Decrypt($key,($box | ConvertTo-Json -Compress),$grant.runId,$grant.requestId,$grant.digest)
    Assert ($decrypted -ceq [Text.Encoding]::UTF8.GetString($plain)) 'RSA-OAEP256/AES256-GCM decrypts exact UTF-8 grant'
    Assert ([WezboxKettlebridge]::Hash($cipher) -ceq [WezboxKettlebridge]::Hash([WezboxKettlebridge]::Decode($box.ciphertext))) 'ACK hashes decoded ciphertext bytes'
    Reject { [WezboxKettlebridge]::Decrypt($otherKey,($box | ConvertTo-Json -Compress),$grant.runId,$grant.requestId,$grant.digest) } 'Wrong key cannot decrypt delivery'
    foreach ($field in @('runId','requestId','digest','key','iv','tag','ciphertext')) {
        $changed=$box.Clone(); if ($field -in @('runId','requestId','digest')) { $changed[$field]='substituted' } else { $b=[WezboxKettlebridge]::Decode($changed[$field]); $b[0]=$b[0] -bxor 1; $changed[$field]=[WezboxKettlebridge]::Encode($b) }
        Reject { [WezboxKettlebridge]::Decrypt($key,($changed | ConvertTo-Json -Compress),$grant.runId,$grant.requestId,$grant.digest) } "Reject box tampering: $field"
    }

    $root="$scratch/fresh"; Protect-WezboxDirectory $root
    Copy-Item "$source/dependencies.json" $root
    $shell=(Get-Process -Id $PID).Path
    $tools=@{directory='test-only-tools';devtunnel='test-only.exe';pwsh=$shell}
    Protect-WezboxDirectory "$root/profiles/Work/certs"
    Write-WezboxText "$root/profiles/Work/profile.json" '{"legacy":"untouched"}'
    Write-WezboxText "$root/profiles/Work/certs/client-key.pem" 'legacy-key-untouched'
    $legacyHash=(Get-FileHash "$root/profiles/Work/profile.json").Hash
    $mode=Get-WezboxKettlebridgeProfile $root Work https://broker.example $tools
    $session=New-WezboxKettlebridgeSession $mode.profile $mode.directory $mode.path; $objects += $session.key
    Assert ($mode.directory -eq (Join-Path $root 'profiles/Work/kettlebridge')) 'Mode-specific profile subtree'
    Assert ((Get-FileHash "$root/profiles/Work/profile.json").Hash -eq $legacyHash) 'Opt-in leaves legacy profile bit-identical'
    Assert ([IO.File]::ReadAllText("$root/profiles/Work/certs/client-key.pem") -ceq 'legacy-key-untouched') 'Opt-in leaves legacy key bit-identical'
    $again=New-WezboxKettlebridgeSession $mode.profile $mode.directory $mode.path; $objects += $again.key
    Assert ([WezboxKettlebridge]::Fingerprint($again.key) -ceq [WezboxKettlebridge]::Fingerprint($session.key)) 'Native RSA key survives reconnect'
    if ($platform.isWindows) {
        $acl=Get-Acl $mode.directory
        Assert ($acl.AreAccessRulesProtected -and $acl.Access.Count -eq 3) 'Mode directory restricted to current user/SYSTEM/Admins'
    }
    else {
        $privateDirectory=[IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute
        $privateFile=[IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite
        foreach ($directory in @($mode.directory, (Join-Path $mode.directory 'certs'))) {
            Assert ([IO.File]::GetUnixFileMode($directory) -eq $privateDirectory) 'Mode and key directories are exactly 0700'
        }
        foreach ($file in @($mode.path, (Join-Path $mode.directory 'certs/client-key.pem'))) {
            Assert ([IO.File]::GetUnixFileMode($file) -eq $privateFile) 'Profile and private key files are exactly 0600'
        }
    }
    Protect-WezboxDirectory "$root/lib"
    Copy-Item "$source/lib/*" "$root/lib"
    # Exercise the shipped platform launcher forwarding without connecting or acquiring credentials.
    $launcher=Join-Path $root $(if ($platform.isWindows) {'test.cmd'} else {'test'})
    $forwarding=Join-Path $root 'forwarding.ps1'
    Write-WezboxText $forwarding 'ConvertTo-Json -InputObject @($args) -Compress'
    Write-WezboxText $launcher (Get-WezboxLauncherText $shell $forwarding $platform)
    $forwardedArguments=@('stop','Work','--kettlebridge','--broker','https://broker.example','space and 雪')
    if ($platform.isMacOS) { [IO.File]::SetUnixFileMode($launcher, $privateDirectory) }
    $forwarded=Invoke-TestLauncher $launcher $forwardedArguments
    Assert ($forwarded -ceq (ConvertTo-Json -InputObject $forwardedArguments -Compress)) 'Platform launcher preserves exact flags, argument boundaries and UTF-8'
    Write-WezboxText $launcher (Get-WezboxLauncherText $shell (Join-Path $root 'lib/Invoke-Wezbox.ps1') $platform)
    if ($platform.isMacOS) { [IO.File]::SetUnixFileMode($launcher, $privateDirectory) }
    Invoke-TestLauncher $launcher @('stop','Work','--kettlebridge','--broker','https://broker.example') | Out-Null
    Assert ((Get-Content $mode.path -Raw | ConvertFrom-Json).broker -ceq 'https://broker.example') 'Exact double-hyphen flags survive platform launcher forwarding'
    Protect-WezboxDirectory "$root/profiles/Legacy"
    Save-WezboxJson "$root/profiles/Legacy/profile.json" @{name='Legacy';role='laptop';tunnelId='legacy-only'}
    $legacyList=Invoke-WezboxNative $shell @('-NoProfile','-File',"$root/lib/Invoke-Wezbox.ps1",'list')
    $modeList=Invoke-WezboxNative $shell @('-NoProfile','-File',"$root/lib/Invoke-Wezbox.ps1",'list','--kettlebridge')
    Assert ($legacyList.Contains('Legacy') -and -not $legacyList.Contains('Work')) 'Default listing does not implicitly include optional-mode profiles'
    Assert ($modeList.Contains('Work') -and -not $modeList.Contains('Legacy')) 'Optional listing is explicitly mode-specific'
    $projection='{"target":"Work","code":"ABCD-EF01","approvalUrl":"https://broker.example/wezbox/approve#locator","state":"pending","expiresAt":"2030-01-01T00:00:00Z"}'
    $page=[WezboxKettlebridgePage]::new("$source/lib/kettlebridge.html","$source/lib/kettlebridge-qr-1.4.4.js","$source/lib/kettlebridge-app.js",$projection)
    $http=[Net.Http.HttpClient]::new(); $objects += $http
    $response=$http.GetAsync($page.Url+'status').GetAwaiter().GetResult()
    Assert ($response.IsSuccessStatusCode -and $response.Content.ReadAsStringAsync().Result -ceq $projection) 'Loopback GET returns only projected status'
    Assert ($response.Headers.CacheControl.NoStore -and -not $response.Headers.Contains('Access-Control-Allow-Origin')) 'Status is no-store with no CORS'
    Assert ([bool]($response.Headers.GetValues('Content-Security-Policy') -match "frame-ancestors 'none'")) 'Local page enforces restrictive CSP'
    foreach ($case in @('host','origin','post','query')) {
        $request=[Net.Http.HttpRequestMessage]::new('GET',$page.Url+$(if ($case -eq 'query') {'status?token=x'} else {'status'}))
        if ($case -eq 'host') { $request.Headers.Host='localhost' }
        if ($case -eq 'origin') { $request.Headers.Add('Origin','https://evil.example') }
        if ($case -eq 'post') { $request.Method=[Net.Http.HttpMethod]::Post }
        $r=$http.Send($request); Assert (-not $r.IsSuccessStatusCode) "Local page rejects $case"; $r.Dispose(); $request.Dispose()
    }
    $page.Dispose(); $page=$null
    Assert ((Get-FileHash "$source/lib/kettlebridge-qr-1.4.4.js").Hash.ToLowerInvariant() -ceq '18ae399f81182bc9de916e9c77b195df20cc58d6f2d55a62b085a299f1bf1780') 'Vendored QR source hash is pinned'
    # Acquisition observations are injected; no browser/network/sleep in these state-machine contracts.
    $makeBox = {
        param($G)
        $p=[Text.Encoding]::UTF8.GetBytes(($G | ConvertTo-Json -Compress)); $c=[byte[]]::new($p.Length); $t=[byte[]]::new(16)
        $v=[Security.Cryptography.RandomNumberGenerator]::GetBytes(12)
        $aes.Encrypt($v,$p,$c,$t,[Text.Encoding]::UTF8.GetBytes("KBW1`ngrant`n$($G.runId)`n$($G.requestId)`n$($G.digest)"))
        return @{version=1;requestId=$G.requestId;runId=$G.runId;digest=$G.digest;key=[WezboxKettlebridge]::Encode($key.Encrypt($aesKey,[Security.Cryptography.RSAEncryptionPadding]::OaepSHA256));iv=[WezboxKettlebridge]::Encode($v);tag=[WezboxKettlebridge]::Encode($t);ciphertext=[WezboxKettlebridge]::Encode($c)}
    }.GetNewClosure()
    foreach ($outcome in @('approved','denied','failed','expired','consumed','timeout','late-approved',
        'pending-extension','issuing-overrun','issuing-extension','issuing-window-overrun','delivery-overrun','delivery-window-overrun','skew-approved',
        'create-failed','create-unclassified','receipt-failed','page-failed',
        'pending-inflight','issuing-inflight','pending-boundary-stale','issuing-boundary-stale','pending-latency-overrun')) {
        $state=@{now=$(if ($outcome -eq 'skew-approved') {$now.AddSeconds(-2)} else {$now});creates=0;polls=0;acks=0;cancels=0;outcome=$outcome;page=$null;bodies=@{}}
        $s=@{key=$key;profile=$mode.profile;directory=$mode.directory;profilePath=$mode.path;grant=$null}
        $s.now={ $state.now }.GetNewClosure()
        $s.wait={
            $seconds=switch ($state.outcome) {
                'timeout' {181}
                'late-approved' {if ($state.polls -eq 0) {179} elseif ($state.polls -eq 1) {6} else {1}}
                'pending-inflight' {if ($state.polls -eq 0) {179} else {1}}
                'pending-boundary-stale' {if ($state.polls -eq 0) {179} else {1}}
                'pending-latency-overrun' {179}
                'issuing-inflight' {if ($state.polls -eq 0) {179} elseif ($state.polls -eq 1) {30.4} else {1}}
                'issuing-boundary-stale' {if ($state.polls -eq 0) {179} elseif ($state.polls -eq 1) {30.4} else {1}}
                'issuing-overrun' {179}
                'issuing-extension' {if ($state.polls -eq 0) {179} else {1}}
                'delivery-overrun' {241}
                default {1}
            }
            $state.now=$state.now.AddSeconds($seconds)
        }.GetNewClosure()
        $s.showPage={ param($projection)
            if ($state.outcome -eq 'page-failed') {
                $failure=[IO.IOException]::new('dummySECRET http://127.0.0.1/private'); $failure.Data['KettlebridgeCode']='tls dummySECRET'; throw $failure
            }
            if ($projection.ContainsKey('token') -or $projection.ContainsKey('grant')) { throw 'Browser secret' }
            $state.page=[pscustomobject]@{closed=$false;status=$null;history=@()}
            $state.page | Add-Member ScriptMethod SetStatus { param($json) $this.status=$json; $this.history += $json }
            $state.page | Add-Member ScriptMethod Dispose { $this.closed=$true }
            return $state.page
        }.GetNewClosure()
        $s.request={ param($origin,$route,$body)
            $b=ConvertFrom-Json -InputObject $body
            if ($state.bodies.ContainsKey($route) -and $route -ne 'poll' -and $state.bodies[$route] -cne $body) { throw 'Nonidentical retry' }
            $state.bodies[$route]=$body
            if ($route -eq 'requests') {
                $state.creates++
                if ($state.outcome -eq 'create-failed') {
                    $failure=[IO.IOException]::new('dummySECRET broker URL/body/token/certificate'); $failure.Data['KettlebridgeCode']='http-403'; throw $failure
                }
                if ($state.outcome -eq 'create-unclassified') { throw 'Custom transport prefix dummySECRET https://dummySECRET.example' }
                if (-not $key.VerifyData([Text.Encoding]::UTF8.GetBytes("KBW1`nrequest`n$($b.payload)"),[WezboxKettlebridge]::Decode($b.signature),[Security.Cryptography.HashAlgorithmName]::SHA256,[Security.Cryptography.RSASignaturePadding]::Pkcs1)) { throw 'Wrong request proof' }
                $grant.digest=[WezboxKettlebridge]::TextHash($b.payload); $receipt.digest=$grant.digest
                $receipt.fingerprint=[WezboxKettlebridge]::Fingerprint($key); $receipt.expiresAt=$now.AddSeconds(180).ToString('o')
                $code=[WezboxKettlebridge]::TextHash("$($receipt.requestId)`n$($receipt.digest)").Substring(0,8).ToUpperInvariant(); $receipt.code=$code.Substring(0,4)+'-'+$code.Substring(4)
                if ($state.creates -eq 1 -and $state.outcome -eq 'approved') { throw 'Uncertain create response' }
                if ($state.outcome -eq 'receipt-failed') {
                    $badReceipt=$receipt.Clone(); $badReceipt.expiresAt='dummySECRET'; return ($badReceipt | ConvertTo-Json -Compress)
                }
                return ($receipt | ConvertTo-Json -Compress)
            }
            $h=if ($route -eq 'ack') {$b.cipherHash} else {$null}
            $proof=[WezboxKettlebridge]::Proof($route,$receipt.runId,$receipt.requestId,$receipt.challenge,$receipt.digest,$h)
            if (-not $key.VerifyData([Text.Encoding]::UTF8.GetBytes($proof),[WezboxKettlebridge]::Decode($b.signature),[Security.Cryptography.HashAlgorithmName]::SHA256,[Security.Cryptography.RSASignaturePadding]::Pkcs1)) { throw 'Wrong poll/ack/cancel proof' }
            if ($route -eq 'cancel') { $state.cancels++; return '{}' }
            if ($route -eq 'ack') { $state.acks++; if ($state.acks -eq 1) { throw 'Uncertain ACK response' }; return '{}' }
            $state.polls++
            switch ($state.outcome) {
                { $_ -in @('pending-inflight','pending-boundary-stale','pending-latency-overrun') } {
                    if ($state.polls -eq 1) {
                        $state.now=$now.AddSeconds($(if ($state.outcome -eq 'pending-latency-overrun') {186} else {180.1}))
                        return (@{state='pending';expiresAt=$now.AddSeconds(180).ToString('o')} | ConvertTo-Json -Compress)
                    }
                    if ($state.outcome -eq 'pending-boundary-stale') {
                        return (@{state='pending';expiresAt=$now.AddSeconds(180).ToString('o')} | ConvertTo-Json -Compress)
                    }
                    if ($state.polls -eq 2) { return (@{state='issuing';expiresAt=$now.AddSeconds(209.5).ToString('o')} | ConvertTo-Json -Compress) }
                }
                { $_ -in @('issuing-inflight','issuing-boundary-stale') } {
                    if ($state.polls -eq 1) { return (@{state='issuing';expiresAt=$now.AddSeconds(209.5).ToString('o')} | ConvertTo-Json -Compress) }
                    if ($state.polls -eq 2 -or $state.outcome -eq 'issuing-boundary-stale') {
                        $state.now=$now.AddSeconds(209.6)
                        return (@{state='issuing';expiresAt=$now.AddSeconds(209.5).ToString('o')} | ConvertTo-Json -Compress)
                    }
                }
                'pending-extension' { return (@{state='pending';expiresAt=$now.AddSeconds(181).ToString('o')} | ConvertTo-Json -Compress) }
                'issuing-overrun' { return (@{state='issuing';expiresAt=$now.AddSeconds(211).ToString('o')} | ConvertTo-Json -Compress) }
                'issuing-extension' { return (@{state='issuing';expiresAt=$now.AddSeconds(208+$state.polls).ToString('o')} | ConvertTo-Json -Compress) }
                'delivery-overrun' { return (@{state='approved';expiresAt=$now.AddSeconds(271).ToString('o')} | ConvertTo-Json -Compress) }
                'issuing-window-overrun' { return (@{state='issuing';expiresAt=$state.now.AddSeconds(36).ToString('o')} | ConvertTo-Json -Compress) }
                'delivery-window-overrun' { return (@{state='approved';expiresAt=$state.now.AddSeconds(66).ToString('o')} | ConvertTo-Json -Compress) }
                'skew-approved' {
                    if ($state.polls -eq 1) { return (@{state='issuing';expiresAt=$now.AddSeconds(31).ToString('o')} | ConvertTo-Json -Compress) }
                }
                'late-approved' {
                    if ($state.polls -eq 1) { return (@{state='issuing';expiresAt=$now.AddSeconds(209).ToString('o')} | ConvertTo-Json -Compress) }
                }
            }
            if ($state.outcome -in @('approved','late-approved','skew-approved','pending-inflight','issuing-inflight')) {
                if ($state.outcome -eq 'approved' -and $state.polls -eq 1) { throw 'Transient poll failure' }
                $box=& $makeBox $grant
                $deliveryDeadline=if ($state.outcome -eq 'issuing-inflight') {$now.AddSeconds(269.4)} elseif ($state.outcome -in @('late-approved','pending-inflight')) {$state.now.AddSeconds(60)} elseif ($state.outcome -eq 'skew-approved') {$now.AddSeconds(62)} else {$now.AddSeconds(60)}
                return (@{state='approved';expiresAt=$deliveryDeadline.ToString('o');grant=$box;cipherHash=[WezboxKettlebridge]::Hash([WezboxKettlebridge]::Decode($box.ciphertext))} | ConvertTo-Json -Depth 5 -Compress)
            }
            return (@{state=$(if ($state.outcome -eq 'timeout') {'pending'} else {$state.outcome});expiresAt=$receipt.expiresAt} | ConvertTo-Json -Compress)
        }.GetNewClosure()
        if ($outcome -in @('create-failed','create-unclassified','receipt-failed','page-failed')) {
            $failureText=$null
            try { Get-WezboxKettlebridgeCredential $s | Out-Null } catch { $failureText=$_.ToString() }
            $expectedStage=switch ($outcome) { 'receipt-failed' {'receipt-validation'} 'page-failed' {'local-page'} default {'request-create'} }
            $expectedCode=switch ($outcome) { 'create-failed' {'http-403'} 'receipt-failed' {'validation'} default {'unexpected'} }
            Assert ($failureText -ceq "Kettlebridge approval failed or expired (stage=$expectedStage; code=$expectedCode). No owner login or account switch was attempted.") 'Acquisition emits only controlled stage/category and preserves no-owner-fallback wording'
            Assert (-not $failureText.Contains('dummySECRET') -and -not $failureText.Contains('http://') -and -not $failureText.Contains('https://')) 'Acquisition never renders remote content, raw exception or malicious error data'
            Assert ($null -eq $s.grant -and $null -eq $state.page -and $state.polls -eq 0 -and $state.acks -eq 0) 'Early diagnostic failure returns no credentials and never opens a QR page or polls'
            Assert ($state.creates -eq $(if ($outcome -like 'create-*') {2} else {1}) -and $state.cancels -eq $(if ($outcome -eq 'page-failed') {1} else {0})) 'Diagnostic failures preserve exact retry/cancel boundaries'
            continue
        }
        if ($outcome -eq 'approved') {
            $acquired=Get-WezboxKettlebridgeCredential $s
            Assert ($acquired.token -ceq $grant.token -and $state.creates -eq 2 -and $state.polls -eq 2 -and $state.acks -eq 2) 'Uncertain create/poll/ACK retries keep exact request and one issuance'
            $cached=Get-WezboxKettlebridgeCredential $s
            Assert ($cached.token -ceq $grant.token -and $state.creates -eq 2) 'Still-valid credentials are reused in memory'
            $s.grant.expiresAt=$now.AddSeconds(-1).ToString('o'); $state.creates=0; $state.polls=0; $state.acks=0; $state.bodies=@{}
            $renewed=Get-WezboxKettlebridgeCredential $s
            Assert ($renewed.token -ceq $grant.token -and $state.creates -eq 2) 'Expiry reacquires phone approval through the same provider without changing local key'
            $saved=[IO.File]::ReadAllText($mode.path)
            Assert (-not $saved.Contains($grant.token) -and -not $saved.Contains('PRIVATE KEY')) 'Profile contains only nonsecret mapping/tool metadata'
        }
        elseif ($outcome -eq 'late-approved') {
            $acquired=Get-WezboxKettlebridgeCredential $s
            Assert ($acquired.token -ceq $grant.token -and $state.creates -eq 1 -and $state.polls -eq 2 -and $state.cancels -eq 0) 'Approval at179s, issuance deadline209s and result185s succeeds after original180s deadline'
            Assert ($receipt.expiresAt -ceq $now.AddSeconds(180).ToString('o') -and $state.acks -eq 2) 'Late delivery retains immutable receipt/proof bindings through ACK retry'
            $updates=@($state.page.history | ForEach-Object { ConvertFrom-WezboxKettlebridgeJson $_ })
            Assert ($updates.Count -eq 2 -and [WezboxKettlebridge]::Deadline($updates[0].expiresAt) -eq $now.AddSeconds(209) -and
                [WezboxKettlebridge]::Deadline($updates[1].expiresAt) -eq $now.AddSeconds(245)) 'Local page displays bounded issuance/delivery deadlines instead of immutable180s receipt deadline'
        }
        elseif ($outcome -in @('pending-inflight','issuing-inflight')) {
            $acquired=Get-WezboxKettlebridgeCredential $s
            Assert ($acquired.token -ceq $grant.token -and $state.creates -eq 1 -and $state.polls -eq 3 -and $state.cancels -eq 0) 'One same-proof confirmation observes an in-flight phase transition without reminting'
            Assert ($receipt.expiresAt -ceq $now.AddSeconds(180).ToString('o') -and $state.acks -eq 2) 'Latency confirmation never changes receipt or absolute ceilings'
        }
        elseif ($outcome -eq 'skew-approved') {
            $acquired=Get-WezboxKettlebridgeCredential $s
            Assert ($acquired.token -ceq $grant.token -and $state.creates -eq 1 -and $state.polls -eq 2 -and $state.cancels -eq 0) 'Client two seconds behind host accepts legitimate thirty-second issuance and sixty-second delivery windows'
            $updates=@($state.page.history | ForEach-Object { ConvertFrom-WezboxKettlebridgeJson $_ })
            Assert ($receipt.expiresAt -ceq $now.AddSeconds(180).ToString('o') -and $updates.Count -eq 2 -and
                [WezboxKettlebridge]::Deadline($updates[0].expiresAt) -eq $now.AddSeconds(31) -and
                [WezboxKettlebridge]::Deadline($updates[1].expiresAt) -eq $now.AddSeconds(62)) 'Bounded clock skew does not move immutable receipt or absolute phase deadlines'
        }
        else { Reject { Get-WezboxKettlebridgeCredential $s } "Fail closed for $outcome without owner fallback"; Assert ($null -eq $s.grant -and $state.cancels -eq 1) 'Failure cancels with key proof and returns no credential' }
        if ($outcome -in @('pending-boundary-stale','issuing-boundary-stale','pending-latency-overrun')) {
            $maximumPolls=if ($outcome -eq 'issuing-boundary-stale') {3} elseif ($outcome -eq 'pending-boundary-stale') {2} else {1}
            Assert ($state.polls -eq $maximumPolls) 'Unchanged or excessively delayed phase gets no further confirmation loop'
        }
        Assert $state.page.closed 'Approval page listener is always disposed'
    }
    Add-Type -Path "$PSScriptRoot/ConnectionFixture.cs"
    $echo=[WezboxTestEcho]::new(); $env:WEZBOX_TEST_TARGET=[string]$echo.Port; $env:WEZBOX_TEST_LOGGED_OUT='1'
    if ($platform.isWindows) {
        $exe=Join-Path $scratch 'fake-tunnel.exe'
        Invoke-WezboxNative (Join-Path $env:SystemRoot 'Microsoft.NET/Framework64/v4.0.30319/csc.exe') @('/nologo','/target:exe',"/out:$exe",(Join-Path $PSScriptRoot 'ConnectionFixture.cs')) | Out-Null
    }
    else {
        $exe=Join-Path $scratch 'fake-tunnel'
        Write-WezboxText $exe (Get-WezboxLauncherText $shell (Join-Path $PSScriptRoot 'FakeTunnel.ps1') $platform)
        [IO.File]::SetUnixFileMode($exe, $privateDirectory)
        Assert ([IO.File]::GetUnixFileMode($exe) -eq $privateDirectory) 'Fake CLI wrapper is owner-executable only (0700)'
    }
    Reject { Assert-WezboxTunnelLogin $exe } 'Fake CLI is explicitly logged out'
    $p=[pscustomobject]@{devtunnel=$exe;tunnelId='test.usw2';port=9879}
    $nativeSession=@{calls=0;credentialProvider={param($s) $s.calls++; return @{token='test-only-credential-☃'}}}
    foreach ($attempt in 1..2) {
        $tunnel=Start-WezboxClientTunnel $p $scratch -Session $nativeSession; $client=$tunnel.process
        Assert (-not $client.HasExited -and $tunnel.port -gt 0) 'Initial/reconnect share credential-aware seam without owner login'
        $tcp=[Net.Sockets.TcpClient]::new('127.0.0.1',$tunnel.port)
        try { $tcp.ReceiveTimeout=3000; $tcp.GetStream().WriteByte(42); Assert ($tcp.GetStream().ReadByte() -eq 42) 'Fake CLI accepts four arguments and UTF8/no-BOM stdin until EOF' }
        finally { $tcp.Dispose() }
        $client.Kill(); $client.WaitForExit(); $client.Dispose(); $client=$null
        $logs=[IO.File]::ReadAllText("$scratch/connect.stdout.log")+[IO.File]::ReadAllText("$scratch/connect.stderr.log")
        Assert (-not $logs.Contains('test-only-credential') -and -not $logs.Contains('access-token')) 'Hostile stdout/stderr are sanitized before disk'
    }
    Assert ($nativeSession.calls -eq 2) 'Same credential-provider seam called for connect and reconnect'
    # Reach initial acquisition while owner preflight would fail; do not launch a GUI.
    # Only the copied provider is replaced. Keep Invoke-Wezbox, the Mac OS/identity
    # guards, real AttachMac, guardian handshake and outer worker supervision intact.
    $providerFixture=@'

function Get-WezboxKettlebridgeCredential {
    param($Session)
    $observation=@{reached=$true}
    if ([Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::OSX)) {
        $worker=[Diagnostics.Process]::GetCurrentProcess()
        $guardian=[WezboxProcessJob]::MacGuardian
        try {
            $observation.worker=@{pid=$worker.Id;started=$worker.StartTime.ToUniversalTime().Ticks;path=$worker.MainModule.FileName}
            $observation.guardian=@{pid=$guardian.Id;started=$guardian.StartTime.ToUniversalTime().Ticks;path=$guardian.MainModule.FileName}
            $observation.endpointRoot=[WezboxProcessJob]::MacEndpointRoot
        }
        finally { $worker.Dispose() }
    }
    Save-WezboxJson (Join-Path $Session.directory 'dispatch-fixture.json') $observation
    throw 'Fixture acquisition reached while logged out'
}
'@
    [IO.File]::AppendAllText((Join-Path $root 'lib/Kettlebridge.psm1'), $providerFixture)
    $mode.profile.devtunnel=$exe; Save-WezboxJson $mode.path $mode.profile
    $dispatchInfo=[Diagnostics.ProcessStartInfo]::new($shell)
    $dispatchInfo.UseShellExecute=$false; $dispatchInfo.RedirectStandardOutput=$true; $dispatchInfo.RedirectStandardError=$true
    foreach ($argument in @('-NoLogo','-NoProfile','-File',(Join-Path $root 'lib/Invoke-Wezbox.ps1'),'Work','--kettlebridge')) {
        $dispatchInfo.ArgumentList.Add($argument)
    }
    $dispatch=[Diagnostics.Process]::Start($dispatchInfo)
    try {
        # The Mac worker inherits stderr from its outer launcher. Drain it instead
        # of assuming the outer launcher's generic nonzero exception has the marker.
        $dispatchOutput=$dispatch.StandardOutput.ReadToEndAsync()
        $dispatchError=$dispatch.StandardError.ReadToEndAsync()
        Assert ($dispatch.WaitForExit(60000)) 'Initial dispatch terminates within its bounded fixture deadline'
        Assert ($dispatch.ExitCode -ne 0) 'Initial credential-provider failure propagates a nonzero launcher exit'
        Assert ($dispatchOutput.Wait(10000) -and $dispatchError.Wait(10000)) 'All initial dispatch diagnostic handles close after worker failure'
        Assert ($dispatchError.GetAwaiter().GetResult().Contains('Fixture acquisition reached while logged out')) 'Initial Invoke dispatch reaches credential provider before any owner login or legacy profile read'
        $observation=Get-Content (Join-Path $mode.directory 'dispatch-fixture.json') -Raw | ConvertFrom-Json
        Assert $observation.reached 'Copied provider records initial acquisition without a broker, phone or owner login'
        if ($platform.isMacOS) {
            Assert ($observation.endpointRoot -cmatch '^/tmp/wezbox-[0-9a-f]{32}$') 'Initial dispatch retains real AttachMac and the production short endpoint root'
            foreach ($identity in @($observation.worker,$observation.guardian)) {
                Assert ($identity.pid -gt 1 -and $identity.started -gt 0 -and $identity.path -ceq $shell) 'Initial dispatch records task-owned worker/guardian identity and executable'
                $clock=[Diagnostics.Stopwatch]::StartNew()
                do {
                    $owned=Get-Process -Id $identity.pid -ErrorAction SilentlyContinue
                    try { $stillAlive=$owned -and $owned.StartTime.ToUniversalTime().Ticks -eq $identity.started }
                    finally { if ($owned) { $owned.Dispose() } }
                    if ($stillAlive) { Start-Sleep -Milliseconds 50 }
                } while ($stillAlive -and $clock.ElapsedMilliseconds -lt 10000)
                Assert (-not $stillAlive) 'Initial acquisition failure cleans up its real Mac worker and guardian'
            }
            Assert (-not (Test-Path -LiteralPath $observation.endpointRoot)) 'Initial acquisition failure leaves no Mac endpoint root or IPC sockets'
            Assert (-not (Test-Path (Join-Path $mode.directory 'connector.json'))) 'Initial acquisition failure removes its connector identity record'
        }
    }
    finally {
        if (-not $dispatch.HasExited) { $dispatch.Kill($true); $null=$dispatch.WaitForExit(10000) }
        $dispatch.Dispose()
    }
    if ($WeztermDirectory) {
        $dep=Get-Content "$source/dependencies.json" -Raw | ConvertFrom-Json
        foreach ($binary in @('wezterm.exe','wezterm-mux-server.exe')) {
            Assert ((Get-FileHash "$WeztermDirectory/$binary").Hash -eq $dep.wezterm.files.$binary) 'Opt-in headless binaries match pinned hashes'
        }
        $serverKey=[Security.Cryptography.RSA]::Create(3072); $objects += $serverKey
        $serverCert=New-Leaf $serverKey 'localhost' '1.3.6.1.5.5.7.3.1'; $objects += $serverCert
        $csrLeaf=New-Leaf $csr.PublicKey; $objects += $csrLeaf
        Protect-WezboxDirectory "$scratch/mux-certs"
        Write-WezboxText "$scratch/mux-certs/ca.pem" $ca.ExportCertificatePem()
        Write-WezboxText "$scratch/mux-certs/server.pem" $serverCert.ExportCertificatePem()
        Write-WezboxText "$scratch/mux-certs/server-key.pem" $serverKey.ExportPkcs8PrivateKeyPem()
        $socket=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0); $socket.Start(); $muxPort=$socket.LocalEndpoint.Port; $socket.Stop()
        Write-WezboxServerConfig "$scratch/mux.lua" "$scratch/mux-certs" $muxPort $shell
        $info=[Diagnostics.ProcessStartInfo]::new("$WeztermDirectory/wezterm-mux-server.exe")
        $info.UseShellExecute=$false; $info.CreateNoWindow=$true; $info.Environment['USER']='host-user'
        $info.ArgumentList.Add('--config-file'); $info.ArgumentList.Add("$scratch/mux.lua")
        $mux=[Diagnostics.Process]::Start($info); $muxStarted=$mux.StartTime.ToUniversalTime().Ticks
        for ($i=0; $i -lt 50 -and -not (Test-WezboxPort $muxPort); $i++) { Start-Sleep -Milliseconds 100 }
        Assert (Test-WezboxPort $muxPort) 'Task-owned pinned headless mux starts without a GUI or shells'
        $env:WEZBOX_TEST_TARGET=[string]$muxPort
        $tunnel=Start-WezboxClientTunnel $p $scratch -Session $nativeSession; $client=$tunnel.process
        function Test-MuxTls($Certificate,[string]$Hostname='localhost',[switch]$ObserveRejection) {
            $private=[Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem($Certificate.ExportCertificatePem(),$key.ExportPkcs8PrivateKeyPem())
            $pfx=[Security.Cryptography.X509Certificates.X509Certificate2]::new($private.Export('Pfx'))
            $tcp=[Net.Sockets.TcpClient]::new('127.0.0.1',$tunnel.port); $tcp.ReceiveTimeout=5000; $tcp.SendTimeout=5000
            $callback=[Net.Security.RemoteCertificateValidationCallback]{param($sender,$cert,$chain,$errors)
                if ($errors -band ([Net.Security.SslPolicyErrors]::RemoteCertificateNameMismatch -bor [Net.Security.SslPolicyErrors]::RemoteCertificateNotAvailable)) { return $false }
                $chain.ChainPolicy.TrustMode='CustomRootTrust'; $chain.ChainPolicy.CustomTrustStore.Add($ca)
                $chain.ChainPolicy.RevocationMode='NoCheck'; $chain.ChainPolicy.DisableCertificateDownloads=$true
                return $chain.Build($cert)
            }
            $tls=[Net.Security.SslStream]::new($tcp.GetStream(),$false,$callback)
            try {
                $collection=[Security.Cryptography.X509Certificates.X509CertificateCollection]::new(); $collection.Add($pfx) | Out-Null
                $tls.AuthenticateAsClient($Hostname,$collection,'Tls12',$false)
                if (-not $tls.IsMutuallyAuthenticated) { throw 'Mutual TLS required' }
                if ($ObserveRejection) {
                    try { if ($tls.ReadByte() -eq -1) { throw 'Mux rejected username after TLS handshake' } }
                    catch [IO.IOException] {
                        $cause=$_.Exception.GetBaseException()
                        if ($cause -is [Net.Sockets.SocketException] -and $cause.SocketErrorCode -eq 'TimedOut') { return }
                        throw
                    }
                }
            }
            finally { $tls.Dispose(); $tcp.Dispose(); $pfx.Dispose(); $private.Dispose() }
        }
        Test-MuxTls $csrLeaf -ObserveRejection; $script:checks++
        Reject { [Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem($csrLeaf.ExportCertificatePem(),$otherKey.ExportPkcs8PrivateKeyPem()) } 'Approved CSR certificate cannot load with a different local private key'
        Reject { Test-MuxTls $csrLeaf 'wrong.example' } 'Pinned mux server hostname remains verified as localhost'
        $wrongCn=New-Leaf $key 'wrong-user'; $objects += $wrongCn
        Reject { Test-MuxTls $wrongCn -ObserveRejection } 'Pinned WezTerm rejects CSR key certificate whose CN is not host USER'
        $client.Kill(); $client.WaitForExit(); $client.Dispose(); $client=$null
        $owned=Get-Process -Id $mux.Id
        Assert ($owned.StartTime.ToUniversalTime().Ticks -eq $muxStarted -and $owned.Path -ieq (Join-Path $WeztermDirectory 'wezterm-mux-server.exe')) 'Mux teardown verifies PID creation time and executable ownership'
        $mux.Kill(); $mux.WaitForExit(); $mux.Dispose(); $mux=$null
        Assert (-not (Test-WezboxPort $muxPort)) 'Task-owned mux leaves no listener'
    }
    Write-Host 'Kettlebridge OS checkpoint: bounded approval IPC'
    Add-Type -Path "$source/lib/ClientEvents.cs"
    $ipcEndpoint = 'wezbox-' + [guid]::NewGuid().ToString('N')
    if ($platform.isMacOS) {
        # .NET expands bare pipe names beneath TMPDIR/CoreFxPipe_. The sibling
        # notification endpoint can exceed Darwin's 104-byte path bound there.
        $ipcRoot = '/tmp/wkb-' + [guid]::NewGuid().ToString('N')
        Protect-WezboxDirectory $ipcRoot
        $ipcEndpoint = Join-Path $ipcRoot 'bridge'
    }
    $events=[WezboxClientEvents]::new($ipcEndpoint,330)
    try { Assert ($null -ne $events) 'Kettlebridge IPC waits for bounded phone approval without changing frame schema' } finally { $events.Dispose() }
    Reject { [WezboxClientEvents]::new('unused',331) } 'IPC approval timeout is bounded'
    Reject { [WezboxPipeBridge]::Run('unused','unused',341) } 'Bridge approval timeout is bounded'
    Write-Host 'Kettlebridge OS checkpoint: fresh optional setup'
    $setup = & (Get-Module Kettlebridge) {
        param($Scratch,$Source,$Tools)
        $script:testTools=$Tools; $script:toolCalls=0
        function script:Get-WezboxTools { $script:toolCalls++; return $script:testTools }
        function script:Assert-WezboxTunnelLogin { throw 'Owner login forbidden in optional installer' }
        function script:Install-WezboxRuntime { param($InstallRoot,$SourceRoot) Copy-Item "$SourceRoot/dependencies.json" $InstallRoot }
        Install-WezboxKettlebridgeLaptop -Name Fresh -Broker https://broker.example -InstallRoot "$Scratch/setup" -SourceRoot $Source -NoConnect
        return @{calls=$script:toolCalls;profile=(Get-Content "$Scratch/setup/profiles/Fresh/kettlebridge/profile.json" -Raw | ConvertFrom-Json)}
    } $scratch $source $tools
    Assert ($setup.calls -eq 1 -and $setup.profile.authMode -ceq 'kettlebridge') 'Fresh optional setup uses existing laptop tool installer without pairing archive or owner account'
    Assert (-not (Test-Path "$scratch/setup/profiles/Fresh/profile.json")) 'Fresh setup does not create or overwrite a legacy profile'
    $toolMapping=Get-Content "$scratch/setup/laptop-tools.json" -Raw | ConvertFrom-Json
    Assert ($toolMapping.schema -eq 1 -and $toolMapping.role -ceq 'laptop' -and $toolMapping.weztermDirectory -ceq $tools.directory) 'Fresh setup records nonsecret reusable laptop tool metadata'
    $additional=Get-WezboxKettlebridgeProfile "$scratch/setup" Second https://broker.example
    Assert ($additional.profile.authMode -ceq 'kettlebridge' -and $additional.profile.weztermDirectory -ceq $tools.directory) 'A second target needs no same-name legacy profile or repeated setup'
    Assert (-not (Test-Path "$scratch/setup/profiles/Second/profile.json")) 'New target creation does not fabricate a legacy profile'
    Write-Host "PASS: $script:checks Kettlebridge checks (including opt-in OS contracts)"
}
catch {
    # GitHub's script wrapper otherwise hides the failing source line behind
    # its invocation. Preserve exact fixture context before finally teardown.
    Write-Host "Kettlebridge OS failure: $($_.Exception.Message)"
    Write-Host $_.ScriptStackTrace
    Write-Host $_.InvocationInfo.PositionMessage
    throw
}
finally {
    if ($client) { if (-not $client.HasExited) { $client.Kill() }; $client.Dispose() }
    if ($mux) {
        $owned=Get-Process -Id $mux.Id -ErrorAction SilentlyContinue
        if ($owned -and $owned.StartTime.ToUniversalTime().Ticks -eq $muxStarted -and $owned.Path -ieq (Join-Path $WeztermDirectory 'wezterm-mux-server.exe')) { $mux.Kill(); $mux.WaitForExit() }
        $mux.Dispose()
    }
    if ($page) { $page.Dispose() }; if ($echo) { $echo.Dispose() }
    foreach ($o in $objects) { $o.Dispose() }
    $env:WEZBOX_TEST_TARGET=$oldTarget; $env:WEZBOX_TEST_LOGGED_OUT=$oldLoggedOut
    if ($ipcRoot -and (Test-Path -LiteralPath $ipcRoot)) { Remove-Item -LiteralPath $ipcRoot -Recurse -Force }
    if (Test-Path $scratch) { Remove-Item $scratch -Recurse -Force }
}
