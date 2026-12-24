[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
Import-Module "$source/lib/KettlebridgeBootstrap.psm1" -Force -DisableNameChecking
$script:checks = 0
function Assert([bool]$Value, [string]$Message) { if (-not $Value) { throw "FAIL: $Message" }; $script:checks++ }
function Reject([scriptblock]$Action, [string]$Message) { $failed = $false; try { & $Action | Out-Null } catch { $failed = $true }; Assert $failed $Message }

# Address policy: private IPv4 only (RFC 1918, CGNAT/Tailscale), canonical text.
foreach ($good in @('10.1.2.3', '172.16.0.1', '172.31.255.254', '192.168.86.197', '100.64.0.1', '100.127.255.1')) {
    Assert ([WezboxLanRelay]::Address($good).ToString() -ceq $good) "Private address $good accepted"
}
foreach ($bad in @('127.0.0.1', '8.8.8.8', '172.32.0.1', '100.128.0.1', '169.254.1.1', '0.0.0.0', '::1', 'fd00::1', '192.168.001.1', 'host.local', '')) {
    Reject { [WezboxLanRelay]::Address($bad) } "Non-private or noncanonical address '$bad' rejected"
}

# Without a relay setting, bootstrap selects local pairing instead of failing.
$savedRelay = $env:WEZBOX_PAIRING_RELAY; $env:WEZBOX_PAIRING_RELAY = $null
$root = Join-Path ([IO.Path]::GetTempPath()) ('wezbox-lan-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory $root | Out-Null
try { Assert ($null -eq (Get-WezboxPairingRelay $root)) 'Unconfigured relay selects local pairing' }
finally { Remove-Item -LiteralPath $root -Recurse -Force; $env:WEZBOX_PAIRING_RELAY = $savedRelay }

$address = try { [WezboxLanRelay]::PickAddress() } catch { $null }
if (-not $address) {
    Write-Host "PASS: $script:checks local pairing checks (no private network address; network contracts skipped)"
    return
}
Add-Type -TypeDefinition @'
using System; using System.Net.Http; using System.Security.Cryptography; using System.Text;
public static class LanPhone {
    // The phone side: TLS accepted only for the exact certificate SHA-256 pinned by the QR.
    public static string[] Send(string relay, string pin, string method, string path, string auth, string json, string extraHeader) {
        var handler = new HttpClientHandler { UseCookies = false, AllowAutoRedirect = false };
        handler.ServerCertificateCustomValidationCallback = (m, c, ch, e) =>
            Convert.ToBase64String(SHA256.HashData(c.RawData)).TrimEnd('=').Replace('+', '-').Replace('/', '_') == pin;
        using (var client = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(10) })
        using (var request = new HttpRequestMessage(new HttpMethod(method), relay + path)) {
            if (auth != null) request.Headers.TryAddWithoutValidation("Authorization", auth);
            if (extraHeader != null) request.Headers.TryAddWithoutValidation(extraHeader, "https://evil.example");
            if (json != null) request.Content = new StringContent(json, Encoding.UTF8, "application/json");
            using (var response = client.Send(request))
                return new[] { ((int)response.StatusCode).ToString(), response.Content.ReadAsStringAsync().GetAwaiter().GetResult() };
        }
    }
}
'@
$random = { [WezboxKettlebridge]::Encode([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)) }
$id = & $random; $writer = & $random
$lan = [WezboxLanRelay]::new($address, $id, $writer, [DateTimeOffset]::UtcNow.AddSeconds(180))
try {
    Assert ($lan.Relay -cmatch ('\Ahttps://' + [regex]::Escape($address) + ':\d+\z')) 'Relay is the private address with an ephemeral port'
    Assert ($lan.Pin -cmatch '\A[A-Za-z0-9_-]{43}\z') 'Pin is a base64url SHA-256'
    $path = "/v1/wezbox/pairings/$id"; $bearer = "Bearer $writer"
    $send = { param($Method, $Path, $Auth, $Json, $Extra) [LanPhone]::Send($lan.Relay, $lan.Pin, $Method, $Path, $Auth, $Json, $Extra) }
    Reject { [LanPhone]::Send($lan.Relay, ('A' * 43), 'GET', $path, $bearer, $null, $null) } 'Phone refuses a certificate that does not match the QR pin'
    Assert ((& $send 'GET' $path $null $null $null)[0] -ceq '401') 'Missing capability rejected'
    Assert ((& $send 'GET' $path "Bearer $(& $random)" $null $null)[0] -ceq '401') 'Wrong capability rejected'
    Assert ((& $send 'GET' $path $bearer $null 'Origin')[0] -ceq '403') 'Browser Origin rejected'
    Assert ((& $send 'GET' "/v1/wezbox/pairings/$(& $random)" $bearer $null $null)[0] -ceq '404') 'Other pairing IDs unknown'
    Assert ((& $send 'GET' '/v1/wezbox/pairings' $bearer $null $null)[0] -ceq '404') 'No listing route'
    $session = @{ id = $id; deadline = [WezboxKettlebridge]::Deadline($lan.ExpiresAt); selection = $null; now = { [DateTimeOffset]::UtcNow } }
    $reply = & $send 'GET' $path $bearer $null $null
    Assert ($reply[0] -ceq '200' -and (Read-WezboxBootstrapProjection $session $reply[1]).state -ceq 'waiting') 'Phone reads the relay-shaped waiting projection'
    Assert ((Read-WezboxBootstrapProjection $session $lan.Projection()).state -ceq 'waiting') 'Desktop reads the same projection in process'
    Reject { $lan.Publish((@{ origin = 'https://lab.use.devtunnels.ms'; target = 'Lab'; requestId = (& $random); code = '1234-ABCD'; expiresAt = [DateTimeOffset]::UtcNow.AddSeconds(120).ToString('o') } | ConvertTo-Json -Compress)) } 'No request before a selection'
    Assert ((& $send 'POST' "$path/selection" $bearer '{"origin":"https://evil.example","target":"Lab"}' $null)[0] -ceq '400') 'Selection must be a Dev Tunnel broker'
    Assert ((& $send 'POST' "$path/selection" $bearer '{"origin":"https://lab.use.devtunnels.ms","target":"list"}' $null)[0] -ceq '400') 'Reserved target rejected'
    Assert ((& $send 'POST' "$path/selection" $bearer '{"origin":"https://lab.use.devtunnels.ms","target":"Lab","token":"x"}' $null)[0] -ceq '400') 'Closed selection schema'
    Assert ((& $send 'POST' "$path/selection" "Bearer $(& $random)" '{"origin":"https://lab.use.devtunnels.ms","target":"Lab"}' $null)[0] -ceq '401') 'Selection requires the QR capability'
    $selection = '{"origin":"https://lab.use.devtunnels.ms","target":"Lab"}'
    $reply = & $send 'POST' "$path/selection" $bearer $selection $null
    $value = Read-WezboxBootstrapProjection $session $reply[1]
    Assert ($reply[0] -ceq '200' -and $value.state -ceq 'selected' -and $value.selection.target -ceq 'Lab') 'Phone selection stored'
    Assert ((& $send 'POST' "$path/selection" $bearer $selection $null)[0] -ceq '200') 'Exact selection retry is idempotent'
    Assert ((& $send 'POST' "$path/selection" $bearer '{"origin":"https://other.use.devtunnels.ms","target":"Lab"}' $null)[0] -ceq '409') 'Selection is write-once'
    $session.selection = $value.selection
    $request = @{ origin = 'https://lab.use.devtunnels.ms'; target = 'Lab'; requestId = (& $random); code = '1234-ABCD'; expiresAt = [DateTimeOffset]::UtcNow.AddSeconds(120).ToString('o') }
    $other = $request.Clone(); $other.target = 'Other'
    Reject { $lan.Publish(($other | ConvertTo-Json -Compress)) } 'Published request must match the selection'
    $body = $request | ConvertTo-Json -Compress
    $value = Read-WezboxBootstrapProjection $session ($lan.Publish($body))
    Assert ($value.state -ceq 'request' -and $value.request.code -ceq '1234-ABCD') 'Desktop publishes the broker request reference'
    Assert ((Read-WezboxBootstrapProjection $session ($lan.Publish($body))).state -ceq 'request') 'Exact publication retry is idempotent'
    $other = $request.Clone(); $other.code = 'FFFF-0000'
    Reject { $lan.Publish(($other | ConvertTo-Json -Compress)) } 'Publication is write-once'
    $reply = & $send 'GET' $path $bearer $null $null
    $value = Read-WezboxBootstrapProjection $session $reply[1]
    Assert ($value.request.requestId -ceq $request.requestId) 'Phone sees the published request over pinned TLS'
    Assert ($reply[1] -notmatch 'writer|reader|signature|publicKey|cookie') 'Projection carries no capabilities or credentials'
}
finally { $lan.Dispose() }
Reject { [LanPhone]::Send($lan.Relay, $lan.Pin, 'GET', "/v1/wezbox/pairings/$id", "Bearer $writer", $null, $null) } 'Disposed pairing stops listening'
$expired = [WezboxLanRelay]::new($address, $id, $writer, [DateTimeOffset]::UtcNow.AddMilliseconds(300))
try {
    Start-Sleep -Milliseconds 500
    Assert ([LanPhone]::Send($expired.Relay, $expired.Pin, 'GET', "/v1/wezbox/pairings/$id", "Bearer $writer", $null, $null)[0] -ceq '410') 'Expired pairing returns 410'
}
finally { $expired.Dispose() }
$module = Get-Content "$source/lib/KettlebridgeBootstrap.psm1" -Raw
Assert ($module.Contains('version = 2; relay = $session.lan.Relay; pin = $session.lan.Pin; id = $id; writer = $writer')) 'Local QR is version 2 with the certificate pin and no reader'
Write-Host "PASS: $script:checks local pairing checks"
