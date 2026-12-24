[CmdletBinding()]
param()
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
Import-Module "$source/lib/KettlebridgeBootstrap.psm1" -Force -DisableNameChecking
$script:checks = 0
function Assert([bool]$Value, [string]$Message) { if (-not $Value) { throw "FAIL: $Message" }; $script:checks++ }
function Reject([scriptblock]$Action, [string]$Message) { $failed = $false; try { & $Action | Out-Null } catch { $failed = $true }; Assert $failed $Message }
Assert ([WezboxBootstrap]::Origin('https://relay.example') -ceq 'https://relay.example') 'Canonical relay origin'
foreach ($bad in @('http://relay.example', 'https://127.0.0.1', 'https://relay.example/', 'https://user@relay.example', 'https://relay.example:443', 'https://relay.example/path', 'https://relay.example?x=y', 'https://relay.example#secret')) {
    Reject { [WezboxBootstrap]::Origin($bad) } 'Relay origin is exact HTTPS DNS root'
}
Reject { [WezboxBootstrap]::Broker('https://relay.example') } 'Broker selection remains Dev Tunnel only'
Assert ([WezboxBootstrap]::Broker('https://lab.use.devtunnels.ms') -ceq 'https://lab.use.devtunnels.ms') 'Broker selection canonical'
foreach ($bad in @('list', 'STOP', 'NUL', '../escape', 'a b', ('x' * 33))) { Reject { [WezboxBootstrap]::Name($bad) } 'Safe target names only' }
$now = [DateTimeOffset]::Parse('2026-12-24T00:00:00Z')
# Legacy callers need not add an optional bootstrap member, even under StrictMode.
$cached = [pscustomobject]@{ expiresAt = $now.AddHours(1).ToString('o'); marker = 'legacy-grant' }
foreach ($legacy in @(
    @{ profile = @{}; grant = $cached; now = { $now }.GetNewClosure() },
    [pscustomobject]@{ profile = @{}; grant = $cached; now = { $now }.GetNewClosure() }
)) {
    $result = Get-WezboxKettlebridgeCredential $legacy
    Assert ([object]::ReferenceEquals($result, $cached)) 'Legacy session without bootstrap preserves cached grant'
    $hasBootstrap = if ($legacy -is [Collections.IDictionary]) { $legacy.Contains('bootstrap') }
        else { $null -ne $legacy.PSObject.Properties['bootstrap'] }
    Assert (-not $hasBootstrap) 'Legacy session shape is not mutated'
}
$session = @{ id = ('a' * 43); deadline = $now.AddSeconds(180); selection = $null; now = { $now }.GetNewClosure() }
$waiting = @{ version = 1; id = $session.id; state = 'waiting'; expiresAt = $session.deadline.ToString('o') }
$value = Read-WezboxBootstrapProjection $session ($waiting | ConvertTo-Json -Compress)
Assert ($value.state -ceq 'waiting') 'Waiting projection accepted'
$selection = @{ origin = 'https://lab.use.devtunnels.ms'; target = 'Lab' }
$selected = $waiting.Clone(); $selected.state = 'selected'; $selected.selection = $selection
$value = Read-WezboxBootstrapProjection $session ($selected | ConvertTo-Json -Compress)
Assert ($value.selection.target -ceq 'Lab') 'Phone selection validated'
$session.selection = $value.selection
$changed = $selected.Clone(); $changed.selection = @{ origin = 'https://other.use.devtunnels.ms'; target = 'Lab' }
Reject { Read-WezboxBootstrapProjection $session ($changed | ConvertTo-Json -Compress) } 'Selected broker cannot change'
$changed = $waiting.Clone(); $changed.expiresAt = $session.deadline.AddSeconds(1).ToString('o')
Reject { Read-WezboxBootstrapProjection $session ($changed | ConvertTo-Json -Compress) } 'Relay deadline cannot extend'
$changed = $waiting.Clone(); $changed.secret = 'unexpected'
Reject { Read-WezboxBootstrapProjection $session ($changed | ConvertTo-Json -Compress) } 'Closed projection excludes credentials and arbitrary fields'
$changed = $waiting.Clone(); $changed.id = 'b' * 43
Reject { Read-WezboxBootstrapProjection $session ($changed | ConvertTo-Json -Compress) } 'Pairing correlation exact'
$req = @{ origin = $selection.origin; target = 'Lab'; requestId = ('c' * 43); code = '1234-ABCD'; expiresAt = $now.AddSeconds(120).ToString('o') }
$published = $selected.Clone(); $published.state = 'request'; $published.request = $req
Assert ((Read-WezboxBootstrapProjection $session ($published | ConvertTo-Json -Depth 5 -Compress)).request.code -ceq '1234-ABCD') 'Published request metadata accepted'
$published.request = $req.Clone(); $published.request.target = 'Other'
Reject { Read-WezboxBootstrapProjection $session ($published | ConvertTo-Json -Depth 5 -Compress) } 'Published target exact'
$published.request = $req
# Exercise publication with an injected relay: no real network, owner login, processes, keys or active profiles.
$script:bodies = @()
$page = [pscustomobject]@{ disposed = $false; json = '' }
$page | Add-Member ScriptMethod SetStatus { param($Json) $this.json = $Json }
$page | Add-Member ScriptMethod Dispose { $this.disposed = $true }
$session.page = $page
$session.request = { param($S, $Operation, $Body) $script:bodies += $Body; if ($script:bodies.Count -eq 1) { throw 'lost receipt' }; return ($published | ConvertTo-Json -Depth 5 -Compress) }
$receipt = [pscustomobject]@{ requestId = $req.requestId; code = $req.code; expiresAt = $req.expiresAt }
Publish-WezboxKettlebridgeBootstrapRequest $session $receipt $selection.origin 'Lab'
Assert ($script:bodies.Count -eq 2 -and $script:bodies[0] -ceq $script:bodies[1]) 'Uncertain metadata write retries exact same body'
Assert ($script:bodies[0] -notmatch 'signature|publicKey|token|reader|writer') 'Relay publication contains no broker credentials or proof'
Assert (($page.json | ConvertFrom-Json).approvalUrl -ceq '') 'Single scan: desktop removes QR after handoff'
$launcher = Get-Content "$source/lib/Invoke-Wezbox.ps1" -Raw
Assert ($launcher.Contains("if (`$Name -like '--*')") -and $launcher.Contains('Start-WezboxKettlebridgeBootstrap $root')) 'Bare GNU switch starts unnamed bootstrap'
Assert ($launcher.Contains('$session.bootstrap = $bootstrap') -and $launcher.Contains('$bootstrap.page.Dispose()')) 'Bootstrap joins existing credential flow and cleans up'
Assert ($launcher.Contains('no profile was overwritten')) 'Same-name different-instance profile is preserved'
$module = Get-Content "$source/lib/Kettlebridge.psm1" -Raw
Assert ($module.Contains('Publish-WezboxKettlebridgeBootstrapRequest') -and $module.Contains('else { $page = & $Session.showPage $projection }')) 'Legacy known-broker approval remains intact'
Assert ($module.Contains("if (-not `$Name -and -not `$PhoneSelect) { `$Name = Read-Host 'Local Kettlebridge target name' }")) 'Existing setup retains target-name prompt'
$setup = Get-Content "$source/setup-laptop.ps1" -Raw
Assert ($setup.Contains('[switch]$PhoneSelect') -and $setup.Contains('-PhoneSelect:$PhoneSelect')) 'Unnamed setup is an explicit new opt-in'
Assert ($setup.IndexOf('[string]$Broker') -lt $setup.IndexOf('[switch]$PhoneSelect')) 'New setup switch preserves existing positional parameter order'
foreach ($file in Get-ChildItem $source -Recurse -Include *.ps1,*.psm1) {
    $errors = $null
    [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$errors) | Out-Null
    Assert ($errors.Count -eq 0) "PowerShell parses $($file.Name)"
}
Write-Host "PASS: $script:checks bootstrap checks"
