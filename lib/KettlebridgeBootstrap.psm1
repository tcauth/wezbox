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
    if (-not $relay) { throw 'Configure WEZBOX_PAIRING_RELAY or pairing-relay.json once with your deployed HTTPS pairing relay. No public relay is configured by default.' }
    return [WezboxBootstrap]::Origin($relay)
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
    $id = [WezboxKettlebridge]::Encode([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
    $reader = [WezboxKettlebridge]::Encode([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
    $writer = [WezboxKettlebridge]::Encode([Security.Cryptography.RandomNumberGenerator]::GetBytes(32))
    $session = @{ relay = $relay; id = $id; reader = $reader; deadline = $null; selection = $null; page = $null
        now = { [DateTimeOffset]::UtcNow }; wait = { Start-Sleep -Seconds 1 }
        request = { param($S, $Operation, $Body) [WezboxBootstrap]::Request($S.relay, $S.id, $S.reader, $Operation, $Body) } }
    $created = $false
    try {
        $body = @{ id = $id; reader = $reader; writer = $writer } | ConvertTo-Json -Compress
        # An exact create retry uses the same identities, never a new uncertain allocation.
        try { $text = & $session.request $session 'create' $body }
        catch { $text = & $session.request $session 'create' $body }
        [WezboxKettlebridge]::Json($text) | Out-Null
        $receipt = ConvertFrom-WezboxKettlebridgeJson $text
        Assert-WezboxBootstrapFields $receipt @('version', 'id', 'expiresAt')
        $deadline = [WezboxKettlebridge]::Deadline($receipt.expiresAt)
        $now = & $session.now
        if ($receipt.version -ne 1 -or $receipt.id -cne $id -or $deadline -le $now -or $deadline -gt $now.AddSeconds(185)) { throw 'Invalid pairing receipt.' }
        $session.deadline = $deadline
        $qr = @{ version = 1; relay = $relay; id = $id; writer = $writer } | ConvertTo-Json -Compress
        $url = 'wezbox://pair#' + [WezboxKettlebridge]::Encode([Text.Encoding]::UTF8.GetBytes($qr))
        $projection = @{ target = 'Choose an instance in Teacup'; code = ''; state = 'pending'; expiresAt = $receipt.expiresAt; approvalUrl = $url }
        $session.page = [WezboxKettlebridgePage]::new("$PSScriptRoot/kettlebridge.html", "$PSScriptRoot/kettlebridge-qr-1.4.4.js",
            "$PSScriptRoot/kettlebridge-app.js", ($projection | ConvertTo-Json -Compress))
        Write-Host 'Select an instance in Teacup, choose Connect WezBox, and scan the QR. Do not share the pairing QR.'
        Write-Host $session.page.Url
        if ((Get-WezboxPlatform).isMacOS) { Invoke-WezboxNative '/usr/bin/open' @($session.page.Url) | Out-Null }
        else { Start-Process $session.page.Url | Out-Null }
        while ((& $session.now) -lt $deadline) {
            & $session.wait
            $reply = Read-WezboxBootstrapProjection $session (& $session.request $session 'poll' $null)
            if ($reply.state -ceq 'waiting') { continue }
            $session.selection = $reply.selection
            $created = $true
            return $session
        }
        throw 'Phone selection expired.'
    }
    catch { throw 'Kettlebridge bootstrap failed or expired. Check your configured relay and start a fresh QR.' }
    finally { if (-not $created -and $session.page) { $session.page.Dispose() } }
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
    Write-Host "Approve $Target in Teacup. Compare $($Receipt.code)."
}
