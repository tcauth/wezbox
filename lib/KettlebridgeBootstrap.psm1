Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/Wezbox.psm1" -DisableNameChecking
Import-Module "$PSScriptRoot/Kettlebridge.psm1" -DisableNameChecking
if (-not ('WezboxBootstrap' -as [type])) { Add-Type -Path "$PSScriptRoot/KettlebridgeBootstrap.cs" }

function Assert-WezboxBootstrapFields($Value, [string[]]$Fields) {
    if (-not $Value -or @($Value.PSObject.Properties.Name).Count -ne $Fields.Count -or
        @($Value.PSObject.Properties.Name | Where-Object { $_ -cnotin $Fields }).Count) {
        throw 'Invalid pairing relay schema.'
    }
}
function Get-WezboxPairingRelay([string]$Root) {
    $relay = $env:WEZBOX_PAIRING_RELAY
    if (-not $relay) {
        $file = Join-Path $Root 'pairing-relay.json'
        Assert-WezboxNotLink $file
        if (Test-Path -LiteralPath $file) {
            $settings = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json
            Assert-WezboxBootstrapFields $settings @('version', 'origin')
            if ($settings.version -ne 1) { throw 'Unsupported pairing relay configuration.' }
            $relay = $settings.origin
        }
    }
    # No relay configured: pair over the local network instead (see Start-WezboxKettlebridgeBootstrap).
    if (-not $relay) { return $null }
    return [WezboxBootstrap]::Origin($relay)
}
# Local pairing diagnostics: logs/pairing.log under the installation, rotated at 1 MiB.
# Entries carry public metadata only (addresses, broker origin, target, comparison code, states).
function Initialize-WezboxPairingLog([string]$Root) {
    try {
        $directory = Join-Path $Root 'logs'
        Assert-WezboxNotLink $directory
        Protect-WezboxDirectory $directory
        $path = Join-Path $directory 'pairing.log'
        Assert-WezboxNotLink $path
        if ((Test-Path -LiteralPath $path) -and (Get-Item -LiteralPath $path).Length -gt 1MB) {
            Move-Item -LiteralPath $path -Destination "$path.1" -Force
        }
        return $path
    }
    catch { return $null }
}
function Write-WezboxPairingLog($Bootstrap, [string]$Message) {
    $path = if ($Bootstrap -is [Collections.IDictionary]) { $Bootstrap['log'] }
        elseif ($Bootstrap -and $Bootstrap.PSObject.Properties['log']) { $Bootstrap.log }
    if ($path) { [WezboxPairingLog]::Append($path, "laptop $Message") }
}
# The fixed reason vocabulary the phone understands; never exception text.
function Get-WezboxPairingFailureCode([string]$Message) {
    if ($Message -clike '*saved target has this name on another broker*') { return 'target-conflict' }
    if ($Message -clike '*Install prerequisites first*') { return 'setup-required' }
    if ($Message -clike '*is already running*') { return 'already-connected' }
    if ($Message -cmatch 'stage=(?:request-build|request-create|receipt-validation); code=(?:network|tls|timeout)\)') { return 'broker-unreachable' }
    if ($Message -cmatch 'stage=(?:request-build|request-create|receipt-validation);') { return 'broker-refused' }
    return 'laptop-error'
}
# Ends a bootstrap. On failure before the phone has the broker request, the local listener tells
# the phone why (bounded wait for its next poll) before it closes. Idempotent.
function Close-WezboxKettlebridgeBootstrap {
    param($Bootstrap, [string]$Failure, [string]$Detail, [int]$WaitMilliseconds = 10000)
    if (-not $Bootstrap) { return }
    try {
        if ($Failure) {
            Write-WezboxPairingLog $Bootstrap "failed reason=$Failure detail=$Detail"
            if ($Bootstrap.lan -and -not $Bootstrap.lan.Published -and $Bootstrap.lan.Fail($Failure)) {
                Write-Host 'Telling the phone why pairing failed...'
                # Short waits keep Ctrl+C responsive.
                $seen = $false
                for ($waited = 0; -not $seen -and $waited -lt $WaitMilliseconds; $waited += 250) { $seen = $Bootstrap.lan.WaitFailureSeen(250) }
                Write-WezboxPairingLog $Bootstrap "failure-delivered=$($seen.ToString().ToLowerInvariant())"
            }
        }
    }
    finally {
        if ($Bootstrap.page) { $Bootstrap.page.Dispose() }
        if ($Bootstrap.lan) { $Bootstrap.lan.Dispose() }
    }
}
function Read-WezboxBootstrapProjection($Session, [string]$Text) {
    [WezboxKettlebridge]::Json($Text) | Out-Null
    $value = ConvertFrom-WezboxKettlebridgeJson $Text
    $fields = @('version', 'id', 'state', 'expiresAt')
    if ($value.state -cin @('selected', 'request')) { $fields += 'selection' }
    if ($value.state -ceq 'request') { $fields += 'request' }
    Assert-WezboxBootstrapFields $value $fields
    if ($value.version -ne 1 -or $value.id -cne $Session.id -or $value.state -cnotin @('waiting', 'selected', 'request') -or
        [WezboxKettlebridge]::Deadline($value.expiresAt) -ne $Session.deadline -or (& $Session.now) -ge $Session.deadline) {
        throw 'Pairing expired or changed.'
    }
    if ($value.state -cne 'waiting') {
        Assert-WezboxBootstrapFields $value.selection @('origin', 'target')
        [WezboxBootstrap]::Broker($value.selection.origin) | Out-Null
        [WezboxBootstrap]::Name($value.selection.target) | Out-Null
        if ($Session.selection -and ($value.selection.origin -cne $Session.selection.origin -or $value.selection.target -cne $Session.selection.target)) {
            throw 'Phone selection changed.'
        }
    }
    if ($value.state -ceq 'request') {
        Assert-WezboxBootstrapFields $value.request @('origin', 'target', 'requestId', 'code', 'expiresAt')
        [WezboxBootstrap]::Id($value.request.requestId) | Out-Null
        if ($value.request.origin -cne $value.selection.origin -or $value.request.target -cne $value.selection.target -or
            $value.request.code -cnotmatch '^[0-9A-F]{4}-[0-9A-F]{4}$') { throw 'Pairing request binding changed.' }
        [WezboxKettlebridge]::Deadline($value.request.expiresAt) | Out-Null
    }
    return $value
}
function Start-WezboxKettlebridgeBootstrap {
    param([string]$Root)
    $relay = Get-WezboxPairingRelay $Root
    # Without a relay the desktop answers the phone itself on its private network address.
    # Resolve that address first so its prerequisite message is shown as-is.
    $address = if ($relay) { $null } elseif ($env:WEZBOX_LAN_ADDRESS) { [string][WezboxLanRelay]::Address($env:WEZBOX_LAN_ADDRESS) } else { [WezboxLanRelay]::PickAddress() }
    $id = [WezboxKettlebridge]::Encode([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
    $reader = [WezboxKettlebridge]::Encode([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
    $writer = [WezboxKettlebridge]::Encode([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
    $session = @{ relay = $relay; id = $id; reader = $reader; deadline = $null; selection = $null; page = $null; lan = $null
        log = (Initialize-WezboxPairingLog $Root)
        now = { [DateTimeOffset]::UtcNow }; wait = { Start-Sleep -Seconds 1 }
        request = { param($S, $Operation, $Body) [WezboxBootstrap]::Request($S.relay, $S.id, $S.reader, $Operation, $Body) } }
    $created = $false
    try {
        if ($relay) {
            $body = @{ id = $id; reader = $reader; writer = $writer } | ConvertTo-Json -Compress
            # An exact create retry uses the same identities, never a new uncertain allocation.
            try { $text = & $session.request $session 'create' $body }
            catch { $text = & $session.request $session 'create' $body }
            [WezboxKettlebridge]::Json($text) | Out-Null
            $receipt = ConvertFrom-WezboxKettlebridgeJson $text
            Write-WezboxPairingLog $session "bootstrap mode=relay relay=$relay"
            Assert-WezboxBootstrapFields $receipt @('version', 'id', 'expiresAt')
            $deadline = [WezboxKettlebridge]::Deadline($receipt.expiresAt)
            $now = & $session.now
            if ($receipt.version -ne 1 -or $receipt.id -cne $id -or $deadline -le $now -or $deadline -gt $now.AddSeconds(185)) { throw 'Invalid pairing receipt.' }
            $expiresAt = $receipt.expiresAt
            $qr = @{ version = 1; relay = $relay; id = $id; writer = $writer } | ConvertTo-Json -Compress
        }
        else {
            # Same projection contract as a relay, served in process; the QR pins its TLS certificate.
            Write-WezboxPairingLog $session "bootstrap mode=lan address=$address"
            $session.lan = [WezboxLanRelay]::new($address, $id, $writer, (& $session.now).AddSeconds(180), $session.log)
            $session.relay = $session.lan.Relay
            $session.request = { param($S, $Operation, $Body)
                if ($Operation -ceq 'poll') { return $S.lan.Projection() }
                if ($Operation -ceq 'request') { return $S.lan.Publish($Body) }
                throw 'Invalid pairing operation.' }
            $expiresAt = $session.lan.ExpiresAt
            $deadline = [WezboxKettlebridge]::Deadline($expiresAt)
            $qr = @{ version = 2; relay = $session.lan.Relay; pin = $session.lan.Pin; id = $id; writer = $writer } | ConvertTo-Json -Compress
        }
        $session.deadline = $deadline
        $url = 'wezbox://pair#' + [WezboxKettlebridge]::Encode([Text.Encoding]::UTF8.GetBytes($qr))
        $projection = @{ target = 'Choose an instance in Teacup'; code = ''; state = 'pending'; expiresAt = $expiresAt; approvalUrl = $url }
        $session.page = [WezboxKettlebridgePage]::new("$PSScriptRoot/kettlebridge.html", "$PSScriptRoot/kettlebridge-qr-1.4.4.js",
            "$PSScriptRoot/kettlebridge-app.js", ($projection | ConvertTo-Json -Compress))
        Write-Host 'Select an instance in Teacup, choose Connect WezBox, and scan the QR. Do not share the pairing QR.'
        if ($session.lan) { Write-Host "Local pairing at $address. Keep your phone on the same network." }
        Write-Host $session.page.Url
        if ((Get-WezboxPlatform).isMacOS) { Invoke-WezboxNative '/usr/bin/open' @($session.page.Url) | Out-Null }
        else { Start-Process $session.page.Url | Out-Null }
        while ((& $session.now) -lt $deadline) {
            & $session.wait
            $reply = Read-WezboxBootstrapProjection $session (& $session.request $session 'poll' $null)
            if ($reply.state -ceq 'waiting') { continue }
            $session.selection = $reply.selection
            Write-WezboxPairingLog $session "selection origin=$($reply.selection.origin) target=$($reply.selection.target)"
            $created = $true
            return $session
        }
        throw 'Phone selection expired.'
    }
    catch {
        Write-WezboxPairingLog $session "bootstrap-ended error=$($_.Exception.GetType().Name) message=$($_.Exception.Message)"
        $hint = if ($relay) { 'Check your configured relay' } else { 'Check that your phone is on the same network' }
        throw "Kettlebridge bootstrap failed or expired. $hint and start a fresh QR."
    }
    finally {
        if (-not $created) {
            if ($session.page) { $session.page.Dispose() }
            if ($session.lan) { $session.lan.Dispose() }
        }
    }
}
function Publish-WezboxKettlebridgeBootstrapRequest {
    param($Bootstrap, $Receipt, [string]$Origin, [string]$Target)
    if ($Origin -cne $Bootstrap.selection.origin -or $Target -cne $Bootstrap.selection.target) { throw 'Pairing target mismatch.' }
    $body = @{ origin = $Origin; target = $Target; requestId = $Receipt.requestId; code = $Receipt.code; expiresAt = $Receipt.expiresAt } | ConvertTo-Json -Compress
    # Repeating this exact metadata publication is idempotent and contains no credentials.
    try { $text = & $Bootstrap.request $Bootstrap 'request' $body }
    catch { $text = & $Bootstrap.request $Bootstrap 'request' $body }
    $value = Read-WezboxBootstrapProjection $Bootstrap $text
    if ($value.state -cne 'request' -or $value.request.requestId -cne $Receipt.requestId -or $value.request.code -cne $Receipt.code -or
        $value.request.expiresAt -cne $Receipt.expiresAt) { throw 'Pairing publication changed.' }
    $Bootstrap.page.SetStatus((@{ target = $Target; code = $Receipt.code; state = 'pending'; expiresAt = $Receipt.expiresAt;
        approvalUrl = '' } | ConvertTo-Json -Compress))
    Write-WezboxPairingLog $Bootstrap "request-published target=$Target code=$($Receipt.code)"
    Write-Host "Approve $Target in Teacup. Compare $($Receipt.code)."
}
