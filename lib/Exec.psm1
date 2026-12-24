Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot/Wezbox.psm1" -DisableNameChecking

function Get-WezboxExecOptions {
    param([string[]]$Arguments)
    $options = @{ name = ''; operation = 'run'; id = [guid]::NewGuid().ToString('N'); cwd = ''
        timeoutSeconds = 300; waitSeconds = 360; maxOutputBytes = 1048576; json = $false
        kettlebridge = $false; broker = ''; remotePowerShell = 'pwsh.exe'; file = ''; arguments = @(); help = $false }
    if ($Arguments.Count -eq 0 -or $Arguments[0] -in @('--help', '-h')) { $options.help = $true; return $options }
    $options.name = $Arguments[0]
    Assert-WezboxName $options.name
    $seen = @{}
    for ($i = 1; $i -lt $Arguments.Count; $i++) {
        $flag = $Arguments[$i]
        if ($flag -ceq '--') {
            if ($options.operation -ne 'run' -or $i + 1 -ge $Arguments.Count) { throw 'Specify an executable after -- (not with --status).' }
            $options.file = $Arguments[++$i]
            $options.arguments = @($Arguments | Select-Object -Skip ($i + 1))
            break
        }
        if ($seen.ContainsKey($flag)) { throw "Duplicate exec option: $flag" }
        $seen[$flag] = $true
        switch -CaseSensitive ($flag) {
            '--help' { $options.help = $true }
            '--json' { $options.json = $true }
            '--kettlebridge' { $options.kettlebridge = $true }
            { $_ -in @('--id', '--status', '--cwd', '--timeout-seconds', '--wait-seconds', '--max-output-bytes', '--broker', '--remote-pwsh') } {
                if (++$i -ge $Arguments.Count) { throw "Missing value for $flag" }
                $value = $Arguments[$i]
                switch ($flag) {
                    '--id' { $options.id = $value }
                    '--status' { $options.operation = 'status'; $options.id = $value }
                    '--cwd' { $options.cwd = $value }
                    '--broker' { $options.broker = $value }
                    '--remote-pwsh' { $options.remotePowerShell = $value }
                    default {
                        $number = 0
                        if (-not [int]::TryParse($value, [ref]$number)) { throw "Invalid integer for $flag" }
                        switch ($flag) {
                            '--timeout-seconds' { $options.timeoutSeconds = $number }
                            '--wait-seconds' { $options.waitSeconds = $number }
                            '--max-output-bytes' { $options.maxOutputBytes = $number }
                        }
                    }
                }
            }
            default { throw "Unknown exec option: $flag. Command arguments must follow --." }
        }
    }
    if ($options.help) { return $options }
    if ($seen.ContainsKey('--status') -and $seen.ContainsKey('--id')) { throw 'Use --id or --status, not both.' }
    if ($options.id -cnotmatch '\A[a-fA-F0-9]{32}\z') { throw 'Execution ID must be 32 hexadecimal characters.' }
    $options.id = $options.id.ToLowerInvariant()
    if ($options.timeoutSeconds -lt 1 -or $options.timeoutSeconds -gt 86400 -or
        $options.waitSeconds -lt 1 -or $options.waitSeconds -gt 86760 -or
        $options.maxOutputBytes -lt 1024 -or $options.maxOutputBytes -gt 16777216) { throw 'Exec limits are out of range; see wezbox exec --help.' }
    if ($options.broker -and -not $options.kettlebridge) { throw '--broker requires --kettlebridge.' }
    if ($options.operation -eq 'run' -and [string]::IsNullOrWhiteSpace($options.file)) { throw 'Specify the remote executable after --.' }
    if ($options.cwd -and $options.cwd -cnotmatch '\A(?:[A-Za-z]:[\\/]|\\\\[^\\/]+[\\/][^\\/]+)') { throw '--cwd must be an absolute Windows host path.' }
    foreach ($value in @($options.file, $options.cwd, $options.remotePowerShell) + $options.arguments) {
        if ($value.Contains([char]0)) { throw 'NUL is not permitted in argv or cwd.' }
    }
    return $options
}

function New-WezboxExecBootstrap {
    param($Request)
    $json = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Request | ConvertTo-Json -Depth 5 -Compress)))
    $bytes = [IO.File]::ReadAllBytes("$PSScriptRoot/ExecRunner.ps1")
    $memory = [IO.MemoryStream]::new()
    $deflate = [IO.Compression.DeflateStream]::new($memory, [IO.Compression.CompressionLevel]::Optimal, $true)
    try { $deflate.Write($bytes, 0, $bytes.Length) } finally { $deflate.Dispose() }
    try { $payload = [Convert]::ToBase64String($memory.ToArray()) } finally { $memory.Dispose() }
    # Only canonical base64 is interpolated; executable/argv/cwd are JSON data.
    $bootstrap = @"
`$script:WezboxExecRequest = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('$json')) | ConvertFrom-Json
`$m = [IO.MemoryStream]::new([Convert]::FromBase64String('$payload'))
`$d = [IO.Compression.DeflateStream]::new(`$m, [IO.Compression.CompressionMode]::Decompress)
`$r = [IO.StreamReader]::new(`$d, [Text.Encoding]::UTF8)
try { `$s = `$r.ReadToEnd() } finally { `$r.Dispose(); `$m.Dispose() }
& ([scriptblock]::Create(`$s))
"@
    if ($bootstrap.Length -gt 28000) { throw 'Command request is too large for the Windows mux command line. Use a remote script file for large programs/arguments.' }
    return $bootstrap
}

function Invoke-WezboxExecCli {
    param([string]$Executable, [string]$Config, [string]$Socket, [string[]]$Arguments, [string]$InputText,
        [int]$TimeoutMilliseconds = 10000)
    $info = [Diagnostics.ProcessStartInfo]::new($Executable)
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true; $info.RedirectStandardInput = $true
    $info.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
    $info.Environment['WEZTERM_UNIX_SOCKET'] = $Socket
    $info.Environment.Remove('WEZTERM_PANE') | Out-Null
    foreach ($argument in @('--config-file', $Config, 'cli', '--no-auto-start') + $Arguments) { $info.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($info)
    $started = $process.StartTime.ToUniversalTime().Ticks
    try {
        $output = $process.StandardOutput.ReadToEndAsync(); $errorText = $process.StandardError.ReadToEndAsync()
        if ($InputText) { $process.StandardInput.Write($InputText) }
        $process.StandardInput.Close()
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (-not $process.WaitForExit(50)) {
            if ($clock.ElapsedMilliseconds -gt $TimeoutMilliseconds) { throw 'Headless mux CLI timed out.' }
        }
        if (-not $output.Wait(2000) -or -not $errorText.Wait(2000)) { throw 'Headless mux CLI did not close its output.' }
        if ($process.ExitCode -ne 0) { throw "Headless mux CLI failed (exit $($process.ExitCode))." }
        return $output.GetAwaiter().GetResult()
    }
    finally {
        if (-not $process.HasExited) {
            $current = Get-Process -Id $process.Id -ErrorAction SilentlyContinue
            try {
                if ($current -and $current.StartTime.ToUniversalTime().Ticks -eq $started -and $current.Path -eq $Executable) {
                    $current.Kill(); $null = $current.WaitForExit(2000)
                }
            }
            finally { if ($current) { $current.Dispose() } }
        }
        $process.Dispose()
    }
}

function ConvertFrom-WezboxExecPage {
    param([string]$Text, [string]$Id)
    $pattern = '(?m)^WBX1 ' + [regex]::Escape($Id) + ' ([0-9]+) ([0-9]+)\r?\nSHA256 ([a-f0-9]{64})\r?\n((?:[A-Za-z0-9+/=]+\r?\n)+)WBX1-END\s*$'
    # The pinned terminal keeps erased cells as right-padding after redraws.
    # Padding is not payload; still require the decoded page's exact SHA-256.
    $textLines = [regex]::Replace($Text, '(?m)[ \t]+(?=\r?$)', '')
    $match = [regex]::Match($textLines.TrimEnd(), $pattern)
    if (-not $match.Success) { return $null }
    $sequence = [int]$match.Groups[1].Value; $count = [int]$match.Groups[2].Value
    if ($count -lt 1 -or $count -gt 4096 -or $sequence -ge $count) { throw 'Invalid result page sequence.' }
    $data = [Convert]::FromBase64String(($match.Groups[4].Value -replace '\s', ''))
    if ($data.Length -gt 8192 -or [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($data)).ToLowerInvariant() -cne $match.Groups[3].Value) {
        throw 'Result page integrity check failed.'
    }
    return @{ sequence = $sequence; count = $count; data = $data }
}

function Receive-WezboxExecResult {
    param([scriptblock]$Cli, [string]$Pane, [string]$Id, [int]$WaitSeconds)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $result = [IO.MemoryStream]::new()
    $next = 0; $count = 0
    try {
        while ($clock.Elapsed.TotalSeconds -lt $WaitSeconds) {
            $text = & $Cli @('get-text', '--pane-id', $Pane) $null
            $page = ConvertFrom-WezboxExecPage $text $Id
            if ($page) {
                if ($count -and $count -ne $page.count) { throw 'Result page count changed.' }
                $count = $page.count
                if ($page.sequence -eq $next) {
                    $result.Write($page.data, 0, $page.data.Length); $next++
                    if ($next -eq $count) {
                        $decoded = [Text.UTF8Encoding]::new($false, $true).GetString($result.ToArray()) | ConvertFrom-Json
                        if ($decoded.version -ne 1 -or $decoded.id -cne $Id -or $decoded.state -notin @('completed','failed','timedOut','outputLimit','unknown','running')) { throw 'Invalid execution receipt.' }
                        # We already have the complete durable result. A lost final
                        # delivery ACK cannot turn that known outcome into unknown.
                        try { & $Cli @('send-text', '--pane-id', $Pane, '--no-paste') "WBX1-ACK:$($Id):$($page.sequence)`r" | Out-Null }
                        catch { [Console]::Error.WriteLine('Final result received; delivery ACK could not be confirmed.') }
                        return $decoded
                    }
                    # No retry of spawn or command submission. Only identical page ACKs may repeat.
                    & $Cli @('send-text', '--pane-id', $Pane, '--no-paste') "WBX1-ACK:$($Id):$($page.sequence)`r" | Out-Null
                }
                elseif ($page.sequence -eq $next - 1) {
                    & $Cli @('send-text', '--pane-id', $Pane, '--no-paste') "WBX1-ACK:$($Id):$($page.sequence)`r" | Out-Null
                }
                else { throw 'Out-of-order result page.' }
            }
            Start-Sleep -Milliseconds 75
        }
        throw 'Result wait deadline expired; execution outcome is uncertain.'
    }
    finally { $result.Dispose() }
}

function Get-WezboxExecExitCode {
    param($Result)
    switch ($Result.state) {
        'completed' { return [int]$Result.exitCode }
        'timedOut' { return 124 }
        { $_ -in @('failed','outputLimit') } { return 126 }
        default { return 125 }
    }
}

function Invoke-WezboxExec {
    param([string]$Root, $Options)
    $platform = Get-WezboxPlatform
    if (-not $platform.isWindows) { throw 'Headless exec currently supports Windows clients only; macOS GUI Kettlebridge connections are unchanged.' }
    if (-not ('WezboxExecTransport' -as [type])) { Add-Type -Path "$PSScriptRoot/ExecTransport.cs" }
    if (-not ('WezboxOwnershipClient' -as [type])) { Add-Type -Path "$PSScriptRoot/Ownership.cs" }
    # Exec is a dedicated launcher process, never an imported interactive-shell command.
    if (-not ('WezboxProcessJob' -as [type])) { Add-Type -Path "$PSScriptRoot/ProcessJob.cs" }
    [WezboxProcessJob]::Attach()
    $request = @{ version = 1; id = $Options.id; transportNonce = [guid]::NewGuid().ToString('N'); operation = $Options.operation; file = $Options.file
        args = @($Options.arguments); cwd = $Options.cwd; timeoutSeconds = $Options.timeoutSeconds; maxOutputBytes = $Options.maxOutputBytes }
    $bootstrap = New-WezboxExecBootstrap $request
    # AF_UNIX has a ~108-byte pathname limit even on Windows. Do not inherit
    # an arbitrarily nested TEMP from an automation host for this endpoint.
    $temporary = [Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)
    $workspace = Join-Path $temporary ('w-' + [guid]::NewGuid().ToString('N').Substring(0, 20))
    $tunnel = $null; $transport = $null; $ownership = $null; $session = $null; $pane = $null; $cli = $null
    $submitted = $false; $record = $null
    Protect-WezboxDirectory $workspace
    try {
        if ($Options.kettlebridge) {
            Import-Module "$PSScriptRoot/Kettlebridge.psm1" -DisableNameChecking
            # Resolve into this invocation's private copy. Refresh must never overwrite a live GUI's certificates/profile.
            $sourceDirectory = Join-Path $Root "profiles/$($Options.name)/kettlebridge"
            $sourcePath = Join-Path $sourceDirectory 'profile.json'
            if (-not (Test-Path -LiteralPath $sourcePath)) { throw 'Configure this Kettlebridge profile first with setup-laptop.ps1 -Kettlebridge -NoConnect.' }
            $profile = Get-Content -LiteralPath $sourcePath -Raw | ConvertFrom-Json
            if ($profile.role -ne 'laptop' -or $profile.authMode -cne 'kettlebridge' -or $profile.target -cne $Options.name) { throw 'Invalid Kettlebridge laptop profile.' }
            if ($Options.broker) { $profile.broker = [WezboxKettlebridge]::Origin($Options.broker) }
            $profilePath = Join-Path $workspace 'profile.json'
            Save-WezboxJson $profilePath $profile
            $session = New-WezboxKettlebridgeSession $profile $workspace $profilePath
            # Approval is still the normal phone flow, but this CLI never opens a browser/window.
            $session.showPage = { param($Projection)
                $page = [WezboxKettlebridgePage]::new("$PSScriptRoot/kettlebridge.html", "$PSScriptRoot/kettlebridge-qr-1.4.4.js",
                    "$PSScriptRoot/kettlebridge-app.js", ($Projection | ConvertTo-Json -Compress))
                [Console]::Error.WriteLine("Phone approval: $($Projection.approvalUrl) (compare $($Projection.code)). Local QR page: $($page.Url)")
                return $page
            }
            $directory = $workspace
        }
        else {
            $directory = Join-Path $Root "profiles/$($Options.name)"
            $profile = Get-Content -LiteralPath (Join-Path $directory 'profile.json') -Raw | ConvertFrom-Json
            if ($profile.role -ne 'laptop') { throw 'Exec requires a laptop profile.' }
        }
        $executable = [IO.Path]::GetFullPath((Join-Path $profile.weztermDirectory 'wezterm.exe'))
        $dependency = Get-Content -LiteralPath (Join-Path $Root 'dependencies.json') -Raw | ConvertFrom-Json
        if ((Get-FileHash -LiteralPath $executable).Hash -ine $dependency.wezterm.files.'wezterm.exe') { throw 'Headless exec requires the checksum-pinned WezTerm CLI.' }
        $tunnel = Start-WezboxClientTunnel $profile $workspace -Session $session
        $certificates = Join-Path $directory 'certs'
        $socket = Join-Path $workspace 'mux.sock'
        # Exec is authenticated but never acquires or displaces GUI ownership.
        $ownership = [WezboxOwnershipClient]::new([int]$tunnel.port, $certificates, $null, $true)
        if (-not $ownership.EnsureConnected($false)) { throw 'Authenticated exec transport could not be established.' }
        if ($profile.PSObject.Properties['singleInteractiveClient'] -and $profile.singleInteractiveClient -eq $true -and -not $ownership.Supported) {
            throw 'This profile requires ownership transport but the host did not negotiate it.'
        }
        $transport = [WezboxExecTransport]::new($socket, $ownership.Port, (Join-Path $certificates 'ca.pem'),
            (Join-Path $certificates 'client.pem'), (Join-Path $certificates 'client-key.pem'))
        $config = Join-Path $workspace 'cli.lua'
        Write-WezboxText $config 'return { unix_domains = {}, tls_clients = {}, automatically_reload_config = false, initial_cols = 120, initial_rows = 256 }'
        $cli = { param($Arguments, $InputText) Invoke-WezboxExecCli $executable $config $socket $Arguments $InputText }.GetNewClosure()
        # Read-only protocol roundtrip proves authenticated mux readiness before marking submission possible.
        & $cli @('list', '--format', 'json') $null | Out-Null
        $records = Join-Path $Root 'exec'
        Protect-WezboxDirectory $records
        $record = Join-Path $records ($Options.id + '-' + [guid]::NewGuid().ToString('N') + '.json')
        $metadata = @{ version = 1; id = $Options.id; profile = $Options.name; operation = $Options.operation
            kettlebridge = $Options.kettlebridge; state = 'submitting'; paneId = $null; createdAt = [DateTimeOffset]::UtcNow.ToString('o') }
        Save-WezboxJson $record $metadata
        [Console]::Error.WriteLine("Wezbox execution $($Options.id); local receipt: $record")
        # Set BEFORE sending: timeout/nonzero cannot prove spawn did not run. Never replay it.
        $submitted = $true
        $pane = (& $cli @('spawn', '--new-window', '--workspace', ('wezbox-exec-' + $request.transportNonce), '--', $Options.remotePowerShell, '-NoLogo', '-NoProfile', '-Command', $bootstrap) $null).Trim()
        if ($pane -cnotmatch '\A[0-9]+\z') { $pane = $null; throw 'Mux returned no unambiguous owned pane ID.' }
        $metadata.paneId = $pane; $metadata.state = 'submitted'; Save-WezboxJson $record $metadata
        $result = Receive-WezboxExecResult $cli $pane $Options.id $Options.waitSeconds
        $metadata.state = $result.state
        try { Save-WezboxJson $record $metadata }
        catch { [Console]::Error.WriteLine('Remote result received; local metadata update failed. Retain the execution ID.') }
        return $result
    }
    catch {
        if (-not $submitted) { throw }
        if ($record) {
            $metadata.state = 'unknown'
            try { Save-WezboxJson $record $metadata } catch { }
        }
        $authFlag = if ($Options.kettlebridge) { ' --kettlebridge' } else { '' }
        [Console]::Error.WriteLine("Execution $($Options.id) may have run. Do not retry under a new ID. Query: wezbox exec $($Options.name) --status $($Options.id) --json$authFlag")
        return [pscustomobject]@{ version = 1; id = $Options.id; state = 'unknown'; exitCode = $null; stdout = ''; stderr = ''; message = 'Transport/result failure after possible submission. Inspect the receipt; no command replay was attempted.' }
    }
    finally {
        if ($pane -and $cli) {
            try {
                $panes = @((& $cli @('list', '--format', 'json') $null) | ConvertFrom-Json)
                $owned = @($panes | Where-Object { [string]$_.pane_id -ceq $pane })
                if ($owned.Count -eq 1) {
                    if ($owned[0].workspace -cne "wezbox-exec-$($request.transportNonce)") {
                        throw 'Remote pane ownership could not be verified; refusing to kill it.'
                    }
                    & $cli @('kill-pane', '--pane-id', $pane) $null | Out-Null
                }
            }
            catch { [Console]::Error.WriteLine("Could not confirm cleanup of owned pane $pane for execution $($Options.id). Remote runner has bounded execution/delivery deadlines; inspect local receipt.") }
        }
        if ($transport) { $transport.Dispose() }
        if ($ownership) { $ownership.Dispose() }
        if ($tunnel) {
            $process = $tunnel.process
            try {
                if (-not $process.HasExited) {
                    $current = Get-Process -Id $process.Id -ErrorAction SilentlyContinue
                    try {
                        if ($current -and $current.StartTime.ToUniversalTime().Ticks -eq $process.StartTime.ToUniversalTime().Ticks -and $current.Path -eq $profile.devtunnel) {
                            $current.Kill(); $null = $current.WaitForExit(3000)
                        }
                    }
                    finally { if ($current) { $current.Dispose() } }
                }
            }
            finally { $process.Dispose() }
        }
        if ($session) { $session.key.Dispose(); $session.grant = $null }
        Remove-Item -LiteralPath $workspace -Recurse -Force -ErrorAction SilentlyContinue
    }
}
