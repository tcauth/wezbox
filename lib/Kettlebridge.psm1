Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/Wezbox.psm1" -DisableNameChecking
if (-not ('WezboxKettlebridge' -as [type])) { Add-Type -Path "$PSScriptRoot/KettlebridgeLocal.cs" }

function Find-WezboxKettlebridgeTools {
    # Profile identity is the target name, not the broker: a phone-selected
    # target with no local profile yet (e.g. Friday, while Jarvis already
    # exists on the same broker) must still be created. Laptop tools are
    # installation-wide, so reuse them from any existing laptop profile
    # instead of requiring a same-name legacy profile.
    param([string]$Root, [string]$ExcludeName)
    $profiles = Join-Path $Root 'profiles'
    if (-not (Test-Path -LiteralPath $profiles)) { return $null }
    foreach ($connection in @(Get-ChildItem -LiteralPath $profiles -Directory | Sort-Object Name)) {
        if ($connection.Name -ceq $ExcludeName) { continue }
        foreach ($candidate in @((Join-Path $connection.FullName 'kettlebridge/profile.json'),
                (Join-Path $connection.FullName 'profile.json'))) {
            if (-not (Test-Path -LiteralPath $candidate)) { continue }
            foreach ($path in @($connection.FullName, (Split-Path $candidate -Parent), $candidate)) {
                Assert-WezboxNotLink $path
            }
            $existing = Get-Content -LiteralPath $candidate -Raw | ConvertFrom-Json
            if ($existing.role -cne 'laptop') { continue }
            $tools = @{ directory = $existing.weztermDirectory; devtunnel = $existing.devtunnel; pwsh = $existing.pwsh }
            if (@($tools.Values | Where-Object { $_ -isnot [string] -or -not $_ }).Count) { continue }
            return $tools
        }
    }
    return $null
}

function Get-WezboxKettlebridgeProfile {
    param([string]$Root, [string]$Name, [string]$Broker, $Tools)
    Assert-WezboxName $Name
    # Never follow a profile junction into another profile/installation.
    $profiles = Join-Path $Root 'profiles'
    $connectionDirectory = Join-Path $profiles $Name
    $directory = Join-Path $connectionDirectory 'kettlebridge'
    foreach ($path in @($Root, $profiles, $connectionDirectory, $directory)) {
        Assert-WezboxNotLink $path
    }
    Protect-WezboxDirectory $directory
    $path = Join-Path $directory 'profile.json'
    Assert-WezboxNotLink $path
    if (Test-Path -LiteralPath $path) {
        $profile = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        if ($profile.schema -ne 1 -or $profile.authMode -cne 'kettlebridge' -or $profile.name -cne $Name -or $profile.target -cne $Name) {
            throw 'Unsupported Kettlebridge profile metadata.'
        }
    }
    else {
        if (-not $Tools) {
            $toolsPath = Join-Path $Root 'laptop-tools.json'
            $legacyPath = Join-Path $connectionDirectory 'profile.json'
            if (Test-Path -LiteralPath $toolsPath) {
                Assert-WezboxNotLink $toolsPath
                $installed = Get-Content -LiteralPath $toolsPath -Raw | ConvertFrom-Json
                if ($installed.schema -ne 1 -or $installed.role -cne 'laptop') { throw 'Unsupported laptop tools metadata.' }
                $Tools = @{ directory = $installed.weztermDirectory; devtunnel = $installed.devtunnel; pwsh = $installed.pwsh }
            }
            elseif (Test-Path -LiteralPath $legacyPath) {
                $legacy = Get-Content -LiteralPath $legacyPath -Raw | ConvertFrom-Json
                if ($legacy.role -ne 'laptop') { throw 'Kettlebridge client mode requires laptop tools.' }
                $Tools = @{ directory = $legacy.weztermDirectory; devtunnel = $legacy.devtunnel; pwsh = $legacy.pwsh }
            }
            else {
                # New target name on an already-installed laptop: create the
                # profile itself, reusing installation-wide tools from an
                # existing profile, and persist them for future profiles.
                $Tools = Find-WezboxKettlebridgeTools $Root $Name
                if (-not $Tools) { throw 'Install prerequisites first with setup-laptop.ps1 -Kettlebridge -Name <name>.' }
                Save-WezboxJson $toolsPath @{
                    schema = 1; role = 'laptop'; weztermDirectory = $Tools.directory
                    devtunnel = $Tools.devtunnel; pwsh = $Tools.pwsh
                }
            }
        }
        $version = (Get-Content "$Root/dependencies.json" -Raw | ConvertFrom-Json).wezterm.version
        $profile = [pscustomobject]@{
            schema = 1; role = 'laptop'; authMode = 'kettlebridge'; name = $Name; target = $Name
            broker = ''; weztermVersion = $version; weztermDirectory = $Tools.directory
            devtunnel = $Tools.devtunnel; pwsh = $Tools.pwsh
            config = [IO.Path]::GetFullPath("$directory/gui/wezterm.lua"); tunnelId = ''; port = 0
        }
    }
    $pinnedVersion = (Get-Content "$Root/dependencies.json" -Raw | ConvertFrom-Json).wezterm.version
    if ($profile.weztermVersion -cne $pinnedVersion) { throw 'Kettlebridge profile requires the pinned WezTerm version.' }
    if (-not $Broker) { $Broker = $profile.broker }
    if (-not $Broker) { $Broker = Read-Host "Trusted HTTPS Kettlebridge broker origin for $Name" }
    $profile.broker = [WezboxKettlebridge]::Origin($Broker)
    Save-WezboxJson $path $profile
    return @{ profile = $profile; path = $path; directory = $directory }
}

function New-WezboxKettlebridgeSession {
    param($Profile, [string]$Directory, [string]$ProfilePath)
    $certificates = Join-Path $Directory 'certs'
    Protect-WezboxDirectory $certificates
    $keyPath = Join-Path $certificates 'client-key.pem'
    $key = [Security.Cryptography.RSA]::Create(3072)
    try {
        if (Test-Path $keyPath) {
            if ((Get-Item $keyPath -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Invalid key path.' }
            $key.ImportFromPem([IO.File]::ReadAllText($keyPath))
        }
        else { Write-WezboxText $keyPath $key.ExportPkcs8PrivateKeyPem() }
        if ($key.KeySize -ne 3072) { throw 'Kettlebridge requires an RSA-3072 key.' }
        return @{ key = $key; profile = $Profile; directory = $Directory; profilePath = $ProfilePath; grant = $null; bootstrap = $null
            credentialProvider = { param($Current) Get-WezboxKettlebridgeCredential $Current }
            request = { param($Origin, $Route, $Body) [WezboxKettlebridge]::Post($Origin, $Route, $Body) }
            now = { [DateTimeOffset]::UtcNow }; wait = { Start-Sleep -Seconds 1 }
            showPage = { param($Projection)
                $page = [WezboxKettlebridgePage]::new("$PSScriptRoot/kettlebridge.html", "$PSScriptRoot/kettlebridge-qr-1.4.4.js",
                    "$PSScriptRoot/kettlebridge-app.js", ($Projection | ConvertTo-Json -Compress))
                Write-Host "Approve $($Projection.target) using your already trusted phone. Compare $($Projection.code)."
                Write-Host $page.Url
                try {
                    if ((Get-WezboxPlatform).isMacOS) { Invoke-WezboxNative '/usr/bin/open' @($page.Url) | Out-Null }
                    else { Start-Process $page.Url | Out-Null }
                    return $page
                }
                catch { $page.Dispose(); throw }
            } }
    }
    catch { $key.Dispose(); throw }
}

function Get-WezboxKettlebridgeProof {
    param($Session, $Receipt, [string]$Action, [string]$CipherHash)
    $body = @{
        requestId = $Receipt.requestId
        signature = [WezboxKettlebridge]::Sign($Session.key, [WezboxKettlebridge]::Proof(
            $Action, $Receipt.runId, $Receipt.requestId, $Receipt.challenge, $Receipt.digest, $CipherHash))
    }
    if ($Action -eq 'ack') { $body.cipherHash = $CipherHash }
    return ($body | ConvertTo-Json -Compress)
}

function ConvertFrom-WezboxKettlebridgeJson {
    param([string]$Text)
    # DateKind was introduced in 7.5. Keep wire timestamps as ISO strings on both runtimes.
    if ($PSVersionTable.PSVersion -ge [version]'7.5') { return ConvertFrom-Json -InputObject $Text -DateKind String }
    return ConvertFrom-Json -InputObject $Text
}

function Invoke-WezboxKettlebridgeRequest {
    param($Session, [string]$Route, [string]$Body)
    for ($attempt = 0; ; $attempt++) {
        try { return & $Session.request $Session.profile.broker $Route $Body }
        catch { if ($attempt -ge 1) { throw }; & $Session.wait }
    }
}

function Get-WezboxKettlebridgeSafeCategory {
    param([Management.Automation.ErrorRecord]$ErrorRecord)
    $fallback = 'unexpected'
    for ($cause = $ErrorRecord.Exception; $null -ne $cause; $cause = $cause.InnerException) {
        $code = $cause.Data['KettlebridgeCode']
        if ($code -is [string] -and $code -cmatch '\A(?:http-[1-5][0-9]{2}|tls|timeout|network|response-type|response-size|response-json)\z') { return $code }
        if ($cause -is [IO.InvalidDataException] -or $cause -is [FormatException] -or
            $cause -is [Text.Json.JsonException] -or $cause -is [Security.Cryptography.CryptographicException]) { $fallback = 'validation' }
    }
    return $fallback
}

function Get-WezboxKettlebridgeCredential {
    param($Session)
    $profile = $Session.profile
    # The optional bootstrap extension must not change legacy session shapes.
    $bootstrap = $null
    if ($Session -is [Collections.IDictionary]) { $bootstrap = $Session['bootstrap'] }
    elseif ($Session.PSObject.Properties['bootstrap']) { $bootstrap = $Session.bootstrap }
    $receipt = $null
    $page = $null
    $acknowledged = $false
    $failure = $null
    $stage = 'grant-validation'
    try {
        if ($Session.grant -and [WezboxKettlebridge]::Deadline($Session.grant.expiresAt) -gt (& $Session.now).AddSeconds(5)) {
            return $Session.grant
        }
        $Session.grant = $null
        $stage = 'request-build'
        $label = [Environment]::MachineName
        if ($label.Length -gt 64 -or $label -cnotmatch '^[\x20-\x7e]+$') { $label = 'Wezbox client' }
        $payloadJson = [ordered]@{
            version = 1; origin = $profile.broker; target = $profile.target; clientName = $label
            publicKey = $Session.key.ExportSubjectPublicKeyInfoPem(); csr = [WezboxKettlebridge]::Csr($Session.key)
            nonce = [WezboxKettlebridge]::Encode([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
        } | ConvertTo-Json -Compress
        $encoded = [WezboxKettlebridge]::Encode([Text.Encoding]::UTF8.GetBytes($payloadJson))
        $body = @{ payload = $encoded; signature = [WezboxKettlebridge]::Sign($Session.key, "KBW1`nrequest`n$encoded") } | ConvertTo-Json -Compress
        $stage = 'request-create'
        $text = Invoke-WezboxKettlebridgeRequest $Session 'requests' $body
        $stage = 'receipt-validation'
        [WezboxKettlebridge]::ValidateReceipt($text, $profile.broker, $encoded,
            [WezboxKettlebridge]::Fingerprint($Session.key), (& $Session.now))
        $receipt = ConvertFrom-WezboxKettlebridgeJson $text
        $projection = @{ target = $profile.target; code = $receipt.code; approvalUrl = $receipt.approvalUrl; state = 'pending'; expiresAt = $receipt.expiresAt }
        $stage = 'local-page'
        if ($bootstrap) {
            Import-Module "$PSScriptRoot/KettlebridgeBootstrap.psm1" -DisableNameChecking
            Publish-WezboxKettlebridgeBootstrapRequest $bootstrap $receipt $profile.broker $profile.target
            $page = $bootstrap.page
        }
        else { $page = & $Session.showPage $projection }
        $stage = 'poll'
        $pendingDeadline = [WezboxKettlebridge]::Deadline($receipt.expiresAt)
        $activeDeadline = $pendingDeadline
        $phase = 'pending'
        $boundaryRetried = $false
        while ((& $Session.now) -lt $activeDeadline.AddSeconds(5) -and
            (& $Session.now) -lt $pendingDeadline.AddSeconds(90)) {
            # A response can describe the old phase while approval/issuance advances
            # in flight. Allow one fresh poll within five seconds of that phase's
            # deadline, never a new request or an extension of a server deadline.
            if ((& $Session.now) -lt $activeDeadline) { & $Session.wait }
            $pollStarted = & $Session.now
            if ($pollStarted -ge $activeDeadline.AddSeconds(5) -or
                $pollStarted -ge $pendingDeadline.AddSeconds(90)) { break }
            if ($pollStarted -ge $activeDeadline) {
                if ($boundaryRetried -or $phase -cnotin @('pending', 'issuing')) { break }
                $boundaryRetried = $true
            }
            $replyText = Invoke-WezboxKettlebridgeRequest $Session 'poll' (Get-WezboxKettlebridgeProof $Session $receipt 'poll')
            $reply = ConvertFrom-WezboxKettlebridgeJson $replyText
            $fields = @($reply.PSObject.Properties.Name)
            if (@($fields | Where-Object { $_ -cnotin @('state', 'expiresAt', 'grant', 'cipherHash') }).Count -or
                'state' -cnotin $fields -or 'expiresAt' -cnotin $fields -or
                $reply.state -cnotin @('pending', 'issuing', 'approved', 'denied', 'expired', 'failed', 'consumed')) {
                throw 'Invalid Kettlebridge polling response.'
            }
            $deadline = [WezboxKettlebridge]::Deadline($reply.expiresAt)
            $now = & $Session.now
            if ($reply.state -in @('denied', 'expired', 'failed', 'consumed')) { throw 'Phone approval ended without usable credentials.' }
            switch ($reply.state) {
                'pending' {
                    if ($phase -cne 'pending' -or $deadline -ne $pendingDeadline) { throw 'Pending deadline changed.' }
                }
                'issuing' {
                    # Match ValidateReceipt's bounded five-second clock skew; absolute ceilings never move.
                    if ($deadline -gt $pendingDeadline.AddSeconds(30) -or $deadline -gt $now.AddSeconds(35) -or
                        ($phase -ceq 'issuing' -and $deadline -ne $activeDeadline)) { throw 'Invalid issuance deadline.' }
                }
                'approved' {
                    if ($deadline -gt $pendingDeadline.AddSeconds(90) -or $deadline -gt $now.AddSeconds(65)) {
                        throw 'Invalid encrypted delivery deadline.'
                    }
                }
            }
            if ($deadline -le $now) {
                if (-not $boundaryRetried -and $reply.state -ceq $phase -and
                    $phase -cin @('pending', 'issuing') -and $deadline -eq $activeDeadline -and
                    $now -lt $activeDeadline.AddSeconds(5) -and $now -lt $pendingDeadline.AddSeconds(90)) { continue }
                throw 'Approval phase expired.'
            }
            # Phase deadlines may advance; receipt proof bindings never change.
            if ($reply.state -cne $phase) { $boundaryRetried = $false }
            $phase = $reply.state
            $activeDeadline = $deadline
            if ($bootstrap) { $projection.approvalUrl = '' }
            $projection.state = $reply.state
            $projection.expiresAt = $activeDeadline.ToString('o')
            $stage = 'local-page'
            $page.SetStatus(($projection | ConvertTo-Json -Compress))
            $stage = 'poll'
            if ($reply.state -ne 'approved') { continue }
            $stage = 'grant-decrypt'
            $box = $reply.grant | ConvertTo-Json -Depth 5 -Compress
            $plain = [WezboxKettlebridge]::Decrypt($Session.key, $box, $receipt.runId, $receipt.requestId, $receipt.digest)
            $stage = 'grant-validation'
            [WezboxKettlebridge]::ValidateGrant($Session.key, $plain, $receipt.runId, $receipt.requestId,
                $receipt.digest, $profile.target, $profile.weztermVersion, (& $Session.now))
            $grant = ConvertFrom-WezboxKettlebridgeJson $plain
            $plain = $null
            $cipherHash = [WezboxKettlebridge]::Hash([WezboxKettlebridge]::Decode($reply.grant.ciphertext))
            if ($reply.PSObject.Properties['cipherHash'] -and $reply.cipherHash -cne $cipherHash) { throw 'Encrypted receipt hash mismatch.' }
            # Persist only the public certificates and local private key required by WezTerm.
            $stage = 'certificate-write'
            Write-WezboxText (Join-Path $Session.directory 'certs/ca.pem') $grant.caPem
            Write-WezboxText (Join-Path $Session.directory 'certs/client.pem') $grant.clientPem
            $profile.tunnelId = $grant.tunnelId; $profile.port = $grant.port
            Save-WezboxJson $Session.profilePath $profile
            $stage = 'ack'
            $ackBody = Get-WezboxKettlebridgeProof $Session $receipt 'ack' $cipherHash
            # A matching ACK is idempotent. Retry only the exact same body, never remint after uncertain delivery.
            Invoke-WezboxKettlebridgeRequest $Session 'ack' $ackBody | Out-Null
            $acknowledged = $true
            $Session.grant = $grant
            return $grant
        }
        throw 'Phone approval phase expired.'
    }
    catch {
        # Never render an exception that could contain decrypted grant material.
        $failure = "Kettlebridge approval failed or expired (stage=$stage; code=$(Get-WezboxKettlebridgeSafeCategory $_)). No owner login or account switch was attempted."
        throw $failure
    }
    finally {
        if ($page) { $page.Dispose() }
        if ($bootstrap) {
            Import-Module "$PSScriptRoot/KettlebridgeBootstrap.psm1" -DisableNameChecking
            if ($failure) { Close-WezboxKettlebridgeBootstrap $bootstrap (Get-WezboxPairingFailureCode $failure) $failure }
            else {
                Write-WezboxPairingLog $bootstrap 'approved'
                Close-WezboxKettlebridgeBootstrap $bootstrap
            }
            $Session.bootstrap = $null
        }
        if ($receipt -and -not $acknowledged) {
            try { Invoke-WezboxKettlebridgeRequest $Session 'cancel' (Get-WezboxKettlebridgeProof $Session $receipt 'cancel') | Out-Null } catch { }
        }
    }
}

function Install-WezboxKettlebridgeLaptop {
    param([string]$Name, [string]$Broker, [string]$InstallRoot, [string]$SourceRoot, [switch]$NoConnect, [switch]$PhoneSelect)
    Assert-WezboxLaptopSetup -Kettlebridge -NoConnect:$NoConnect
    if ($PhoneSelect -and ($Name -or $Broker)) { throw '-PhoneSelect cannot be combined with a target or broker override.' }
    if (-not $Name -and -not $PhoneSelect) { $Name = Read-Host 'Local Kettlebridge target name' }
    if (-not $PhoneSelect) { Assert-WezboxName $Name }
    if ($Broker -and -not $Name) { throw 'A broker override requires an explicit target name.' }
    Initialize-WezboxRoot $InstallRoot
    Protect-WezboxDirectory $InstallRoot
    $tools = Get-WezboxTools $InstallRoot $SourceRoot -Laptop
    Install-WezboxRuntime $InstallRoot $SourceRoot $tools.pwsh
    Save-WezboxJson (Join-Path $InstallRoot 'laptop-tools.json') @{
        schema = 1; role = 'laptop'; weztermDirectory = $tools.directory
        devtunnel = $tools.devtunnel; pwsh = $tools.pwsh
    }
    if ($Name) { Get-WezboxKettlebridgeProfile $InstallRoot $Name $Broker $tools | Out-Null }
    Write-Host "Installed optional mode. Connect with: wezbox $Name --kettlebridge"
    if ((Get-WezboxPlatform).isMacOS) { Write-Host 'Experimental macOS client: real GUI/phone acceptance must be verified on your Mac.' }
    if (-not $NoConnect) {
        $arguments = @('-NoProfile', '-File', "$InstallRoot/lib/Invoke-Wezbox.ps1", '-Kettlebridge')
        if ($Name) { $arguments += @('-Name', $Name) }
        & $tools.pwsh @arguments
    }
}
