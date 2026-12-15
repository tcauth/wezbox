[CmdletBinding()]
param([Parameter(Mandatory)][string]$WeztermDirectory)

# Opt-in desktop smoke test: uses only a new GUI, a loopback TLS mux, and PNG
# bytes generated in memory. It never reads or changes the Windows clipboard.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
Import-Module "$source\lib\Wezbox.psm1" -Force -DisableNameChecking
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('wezbox-image-integration-' + [guid]::NewGuid().ToString('N'))
$wezterm = Join-Path $WeztermDirectory 'wezterm.exe'
$powershell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$config = "$scratch\client.lua"
$server = $null
$gui = $null
$outputPaths = [Collections.Generic.List[string]]::new()
$originalSocket = $env:WEZTERM_UNIX_SOCKET
$originalUser = $env:USER
$script:checks = 0

function Assert {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:checks++
}

function Wait-Condition {
    param([scriptblock]$Condition, [int]$Seconds = 30, [string]$Description = 'Test condition')
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($Seconds)
    do {
        try {
            $value = & $Condition
            if ($value) { return $value }
        } catch { }
        Start-Sleep -Milliseconds 100
    } while ([DateTimeOffset]::UtcNow -lt $deadline)
    throw "$Description did not become true after $Seconds seconds."
}

function Start-IsolatedProcess {
    param([string]$Executable, [string[]]$Arguments)
    $info = [Diagnostics.ProcessStartInfo]::new($Executable)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
    return [Diagnostics.Process]::Start($info)
}

function Invoke-TestCli {
    param([string[]]$Arguments)
    Invoke-WezboxNative $wezterm (@('--config-file', $config, 'cli', '--no-auto-start') + $Arguments)
}

function Get-Panes {
    return @(Invoke-TestCli @('list', '--format', 'json') | ConvertFrom-Json)
}

function Get-PaneText {
    param([int]$PaneId)
    return Invoke-TestCli @('get-text', '--pane-id', "$PaneId", '--start-line', '-10000')
}

function New-NoisyPng {
    param([int]$Size)
    Add-Type -AssemblyName System.Drawing
    $bitmap = [Drawing.Bitmap]::new($Size, $Size, [Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $stream = [IO.MemoryStream]::new()
    $data = $null
    try {
        $data = $bitmap.LockBits([Drawing.Rectangle]::new(0, 0, $Size, $Size),
            [Drawing.Imaging.ImageLockMode]::WriteOnly, [Drawing.Imaging.PixelFormat]::Format24bppRgb)
        $pixels = [byte[]]::new([Math]::Abs($data.Stride) * $Size)
        [Security.Cryptography.RandomNumberGenerator]::Fill($pixels)
        [Runtime.InteropServices.Marshal]::Copy($pixels, 0, $data.Scan0, $pixels.Length)
        $bitmap.UnlockBits($data)
        $data = $null
        $bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
        return ,$stream.ToArray()
    }
    finally {
        if ($data) { $bitmap.UnlockBits($data) }
        $bitmap.Dispose()
        $stream.Dispose()
    }
}

function Assert-PrivateAcl {
    param([string]$Path, [switch]$Directory)
    $acl = Get-Acl -LiteralPath $Path
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $allowed = @($sid, 'S-1-5-18', 'S-1-5-32-544')
    Assert ($acl.Owner -eq [Security.Principal.WindowsIdentity]::GetCurrent().Name) 'Upload is owned by the current account'
    if ($Directory) { Assert $acl.AreAccessRulesProtected 'Upload directory disables inherited access rules' }
    $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    Assert ($rules.Count -gt 0) 'Upload has access rules'
    foreach ($rule in $rules) {
        Assert ($rule.AccessControlType -eq 'Allow' -and $rule.IdentityReference.Value -in $allowed) `
            'Upload grants access only to its owner, SYSTEM, or Administrators'
    }
    Assert (@($rules | Where-Object { $_.IdentityReference.Value -eq $sid -and
        ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::FullControl) -eq
            [Security.AccessControl.FileSystemRights]::FullControl }).Count -gt 0) 'Upload owner retains full control'
}

try {
    $dependencies = Get-Content "$source\dependencies.json" -Raw | ConvertFrom-Json
    foreach ($name in @('wezterm.exe', 'wezterm-gui.exe', 'wezterm-mux-server.exe', 'OpenConsole.exe', 'conpty.dll')) {
        $path = Join-Path $WeztermDirectory $name
        Assert (Test-Path -LiteralPath $path) "Full pinned runtime contains $name"
        Assert ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -eq
            $dependencies.wezterm.files.PSObject.Properties[$name].Value) "Pinned runtime checksum matches $name"
    }
    Protect-WezboxDirectory $scratch
    $username = [Security.Principal.WindowsIdentity]::GetCurrent().Name.Split('\')[-1]
    New-WezboxCertificates "$scratch\certs" $username
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $serverPort = $listener.LocalEndpoint.Port
    $listener.Stop()
    $promptCount = "$scratch\original-prompt-count.txt"
    $ready = 'WEZBOX_IMAGE_ORIGINAL_' + [guid]::NewGuid().ToString('N')
    Write-WezboxText "$scratch\original.ps1" @"
`$global:WezboxImagePromptCount = 0
function global:prompt {
    `$global:WezboxImagePromptCount++
    [IO.File]::WriteAllText('$($promptCount.Replace("'", "''"))', [string]`$global:WezboxImagePromptCount)
    'IMAGE_INPUT> '
}
[Console]::WriteLine('$ready')
"@
    # No user shell profiles, tunnel process, scheduled task, or installed profile.
    Write-WezboxText "$scratch\server.lua" @"
local cert = $(ConvertTo-WezboxLuaString "$scratch\certs")
return {
  initial_cols = 40,
  initial_rows = 20,
  default_prog = {
    $(ConvertTo-WezboxLuaString $powershell), '-NoLogo', '-NoProfile', '-NoExit',
    '-File', $(ConvertTo-WezboxLuaString "$scratch\original.ps1"),
  },
  tls_servers = {{
    bind_address = '127.0.0.1:$serverPort',
    pem_private_key = cert .. '\\server-key.pem',
    pem_cert = cert .. '\\server.pem',
    pem_root_certs = { cert .. '\\ca.pem' },
  }},
}
"@
    $env:USER = $username
    # Do not let an inherited GUI socket select a real user's running mux.
    $env:WEZTERM_UNIX_SOCKET = $null
    $server = Start-IsolatedProcess "$WeztermDirectory\wezterm-mux-server.exe" @('--config-file', "$scratch\server.lua")
    Wait-Condition { Test-WezboxPort $serverPort } -Description 'Private TLS mux listener' | Out-Null
    Write-WezboxText $config @"
local wezterm = require 'wezterm'
local cert = $(ConvertTo-WezboxLuaString "$scratch\certs")
return {
  default_domain = 'Work',
  initial_cols = 40,
  initial_rows = 20,
  front_end = 'WebGpu',
  scrollback_lines = 10000,
  check_for_updates = false,
  automatically_reload_config = false,
  exit_behavior = 'Close',
  tls_clients = {{
    name = 'Work',
    remote_address = '127.0.0.1:$serverPort',
    expected_cn = 'localhost',
    pem_private_key = cert .. '\\client-key.pem',
    pem_cert = cert .. '\\client.pem',
    pem_root_certs = { cert .. '\\ca.pem' },
  }},
}
"@
    $gui = Start-IsolatedProcess "$WeztermDirectory\wezterm-gui.exe" @(
        '--config-file', $config, 'start', '--always-new-process', '--domain', 'Work', '--attach')
    # This pinned runtime's socket identity is its GUI PID. Only address our PID.
    $socketDirectory = Join-Path ([Environment]::GetFolderPath('UserProfile')) '.local\share\wezterm'
    $env:WEZTERM_UNIX_SOCKET = Join-Path $socketDirectory "gui-sock-$($gui.Id)"
    $panes = @(Wait-Condition {
        $gui.Refresh()
        if ($gui.HasExited) { throw "Isolated GUI exited with code $($gui.ExitCode)." }
        $rows = @(Get-Panes)
        if ($rows.Count -eq 1 -and (Get-PaneText $rows[0].pane_id).Contains('IMAGE_INPUT>') -and
                (Test-Path -LiteralPath $promptCount)) { return $rows }
    } -Description 'Single isolated TLS fixture shell')
    $original = $panes[0]
    $originalId = [int]$original.pane_id
    Wait-Condition { (Get-PaneText $originalId).Contains('IMAGE_INPUT>') -and (Test-Path $promptCount) } `
        -Description 'Original no-profile shell prompt' | Out-Null
    $gui.Refresh()
    Assert ($gui.MainWindowHandle -ne [IntPtr]::Zero) 'Real isolated GUI has a native window'
    Assert ((Get-PaneText $originalId) -replace '\s', '').Contains($ready) 'Original pane is the fixture shell in the TLS mux'
    # This runtime restores the attached server's 80-column geometry even with
    # initial_cols=40. DONE plus the long fixture path spans several real rows.
    Assert ($original.size.cols -le 80) 'TLS panes stay narrow to exercise wrapped protocol acknowledgments'

    # The only fixture substitution redirects receiver storage; its wire protocol,
    # Windows PowerShell process, and every WezTerm CLI operation remain real.
    Protect-WezboxDirectory "$scratch\runtime"
    Protect-WezboxDirectory "$scratch\remote-localappdata"
    Copy-Item "$source\lib\ClipboardImage.psm1" "$scratch\runtime\ClipboardImage.psm1"
    $receiverSource = [IO.File]::ReadAllText("$source\lib\Receive-ClipboardImage.ps1")
    $storageExpression = "[Environment]::GetFolderPath('LocalApplicationData')"
    Assert ($receiverSource.Contains($storageExpression)) 'Fixture can isolate the remote upload storage'
    $storageLiteral = "'" + "$scratch\remote-localappdata".Replace("'", "''") + "'"
    Write-WezboxText "$scratch\runtime\Receive-ClipboardImage.ps1" ($receiverSource.Replace($storageExpression, $storageLiteral))
    $imageModule = Import-Module "$scratch\runtime\ClipboardImage.psm1" -Force -PassThru -DisableNameChecking
    # Observe the real receiver immediately before its real kill-pane. This is
    # not a mocked transport: retain and call the original CLI implementation.
    & $imageModule {
        $script:ImageTestRealCli = ${function:Invoke-WezboxImageCli}
        $script:ImageTestReceiverPanes = [Collections.Generic.List[int]]::new()
        $script:ImageTestReceiverText = [Collections.Generic.List[string]]::new()
        $script:ImageTestSentTargets = [Collections.Generic.List[int]]::new()
        function script:Invoke-WezboxImageCli {
            [CmdletBinding()]
            param([string]$Wezterm, [string]$Config, [string[]]$Arguments,
                [AllowEmptyString()][string]$InputText, [int]$TimeoutMilliseconds = 10000)
            if ($Arguments[0] -eq 'send-text') {
                $index = [Array]::IndexOf($Arguments, '--pane-id')
                $script:ImageTestSentTargets.Add([int]$Arguments[$index + 1])
            }
            if ($Arguments[0] -eq 'kill-pane') {
                $index = [Array]::IndexOf($Arguments, '--pane-id')
                $id = [int]$Arguments[$index + 1]
                $script:ImageTestReceiverPanes.Add($id)
                $text = & $script:ImageTestRealCli -Wezterm $Wezterm -Config $Config `
                    -Arguments @('get-text', '--pane-id', "$id", '--start-line', '-10000')
                $script:ImageTestReceiverText.Add([string]$text)
            }
            & $script:ImageTestRealCli @PSBoundParameters
        }
    }
    $beforeText = Get-PaneText $originalId
    $beforePromptCount = [IO.File]::ReadAllText($promptCount)
    $bytes = New-NoisyPng 512
    Assert ($bytes.Length -gt 65536) 'Noisy PNG exceeds 64 KiB and requires multiple transfer batches'
    $expectedHash = Get-WezboxClipboardSha256 $bytes
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $remotePath = Invoke-WezboxImageUpload -Wezterm $wezterm -Config $config -Domain Work `
        -PaneId $originalId -Bytes $bytes -TimeoutSeconds 120
    $clock.Stop()
    $outputPaths.Add($remotePath)
    Assert ($remotePath.StartsWith("$scratch\remote-localappdata\Wezbox\clipboard\", [StringComparison]::OrdinalIgnoreCase)) `
        'Receiver writes only to the fixture local application data root'
    Assert ($remotePath.Length -gt $original.size.cols) 'Completion path is longer than the actual terminal width'
    Assert (Test-Path -LiteralPath $remotePath) 'Successful upload creates a real remote PNG'
    Assert ((Get-Item -LiteralPath $remotePath).Length -eq $bytes.Length) 'Remote PNG length matches the source'
    Assert ((Get-FileHash -LiteralPath $remotePath -Algorithm SHA256).Hash -ieq $expectedHash) `
        'Every remote PNG byte matches the source SHA-256'
    Assert-PrivateAcl $remotePath
    Assert-PrivateAcl ([IO.Path]::GetDirectoryName($remotePath)) -Directory
    Assert (@(Get-ChildItem -LiteralPath ([IO.Path]::GetDirectoryName($remotePath)) -Force).Count -eq 1) `
        'Completed upload leaves no partial or auxiliary files'
    $observation = & $imageModule {
        [pscustomobject]@{
            PaneIds = $script:ImageTestReceiverPanes.ToArray()
            Text = $script:ImageTestReceiverText.ToArray()
            Targets = $script:ImageTestSentTargets.ToArray()
        }
    }
    Assert ($observation.PaneIds.Count -eq 1 -and $observation.PaneIds[0] -ne $originalId) `
        'Upload owns one separate temporary receiver pane'
    Assert ($observation.Targets.Count -gt 2 -and @($observation.Targets | Where-Object { $_ -eq $originalId }).Count -eq 0) `
        'All upload frames target only the receiver, never the original shell'
    $receiverText = $observation.Text[0] -replace '[\r\n]', ''
    Assert ($receiverText.Contains(':READY;') -and $receiverText.Contains(':ACK:1;') -and $receiverText.Contains(':DONE:')) `
        'Real narrow receiver scrollback contains ready, multiple batch acknowledgments, and completion'
    Assert ($receiverText -notmatch 'D:[0-9]+:') 'Receiver scrollback contains no echoed data frames'
    $payloadSample = [Convert]::ToBase64String($bytes, 1536, 96)
    Assert (-not $receiverText.Contains($payloadSample)) 'Receiver scrollback contains no image base64 payload'
    $afterPanes = @(Wait-Condition {
        $rows = @(Get-Panes)
        if ($rows.Count -eq 1 -and $rows[0].pane_id -eq $originalId) { return $rows }
    } -Description 'Receiver pane cleanup')
    Assert ($afterPanes.Count -eq 1) 'Receiver pane is killed while the original remote pane survives'
    Assert ((Get-PaneText $originalId) -ceq $beforeText) 'Upload never injects commands or a path into the original shell'
    Assert ([IO.File]::ReadAllText($promptCount) -ceq $beforePromptCount) 'Upload does not execute any original-shell input'

    # Exercise the launcher's final stdin paste path without invoking its clipboard
    # adapter. A prompt counter detects submission even though the path is valid.
    $quoted = "'" + $remotePath.Replace("'", "''") + "'"
    Invoke-WezboxImageCli -Wezterm $wezterm -Config $config `
        -Arguments @('send-text', '--pane-id', "$originalId") -InputText $quoted | Out-Null
    Wait-Condition { ((Get-PaneText $originalId) -replace '[\r\n]', '').Contains($quoted) } `
        -Description 'Quoted final path paste' | Out-Null
    Start-Sleep -Milliseconds 500
    Assert ([IO.File]::ReadAllText($promptCount) -ceq $beforePromptCount) 'Final stdin path paste does not append Enter or submit the shell'
    Assert (@(Get-Panes).Count -eq 1) 'Final paste preserves the original pane without a leftover receiver'
    Write-Host "PASS: $script:checks checks: real GUI/TLS, $($bytes.Length)-byte PNG in $([Math]::Round($clock.Elapsed.TotalSeconds, 2))s, SHA-256, private ACL, no echo/injection, cleanup, and no-Enter stdin paste"
}
catch {
    Write-Host "Image integration failure: $($_.Exception.Message)"
    foreach ($process in @($gui, $server)) {
        if ($process) {
            $process.Refresh()
            Write-Host "Owned process pid=$($process.Id), exited=$($process.HasExited)"
        }
    }
    if ($gui -and -not $gui.HasExited) {
        try {
            foreach ($pane in @(Get-Panes)) {
                Write-Host "Owned pane $($pane.pane_id): $(Get-PaneText $pane.pane_id)"
            }
        } catch { Write-Host "Pane diagnostics unavailable: $($_.Exception.Message)" }
    }
    throw
}
finally {
    $env:WEZTERM_UNIX_SOCKET = $originalSocket
    $env:USER = $originalUser
    foreach ($process in @($gui, $server)) {
        if ($process) {
            if (-not $process.HasExited) { Stop-Process -Id $process.Id -ErrorAction SilentlyContinue }
            $process.WaitForExit(10000) | Out-Null
            $process.Dispose()
        }
    }
    foreach ($path in $outputPaths) {
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Force
            # Delete only the unique upload directory, not the shared storage root.
            [IO.Directory]::Delete([IO.Path]::GetDirectoryName($path), $false)
        }
    }
    for ($attempt = 0; (Test-Path -LiteralPath $scratch); $attempt++) {
        try { Remove-Item -LiteralPath $scratch -Recurse -Force; break }
        catch {
            if ($attempt -ge 99) { throw }
            Start-Sleep -Milliseconds 100
        }
    }
}
