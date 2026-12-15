Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Receive-ClipboardImage.ps1" -DefinitionsOnly

function Invoke-WezboxImageCli {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Wezterm,
        [Parameter(Mandatory)][string]$Config,
        [Parameter(Mandatory)][string[]]$Arguments,
        [AllowEmptyString()][string]$InputText,
        [ValidateRange(1, 300000)][int]$TimeoutMilliseconds = 10000
    )
    $process = $null
    try {
        $info = [Diagnostics.ProcessStartInfo]::new($Wezterm)
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardInput = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.StandardInputEncoding = [Text.UTF8Encoding]::new($false)
        $info.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
        # Do not replace Environment: the GUI's WEZTERM_UNIX_SOCKET selects the
        # already authenticated mux. Never launch another mux or use SSH here.
        foreach ($argument in (@('--config-file', $Config, 'cli', '--no-auto-start') + $Arguments)) {
            $info.ArgumentList.Add($argument)
        }
        $process = [Diagnostics.Process]::Start($info)
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $write = $process.StandardInput.WriteAsync([string]$InputText)
        $clock = [Diagnostics.Stopwatch]::StartNew()
        if (-not $write.Wait($TimeoutMilliseconds)) { throw 'Clipboard mux command timed out.' }
        $process.StandardInput.Close()
        $remaining = [Math]::Max(1, $TimeoutMilliseconds - [int]$clock.ElapsedMilliseconds)
        if (-not $process.WaitForExit($remaining)) { throw 'Clipboard mux command timed out.' }
        if (-not $stdout.IsCompleted -or -not $stderr.IsCompleted) {
            $remaining = [Math]::Max(1, $TimeoutMilliseconds - [int]$clock.ElapsedMilliseconds)
            if (-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdout, $stderr), $remaining)) {
                throw 'Clipboard mux command timed out.'
            }
        }
        if ($process.ExitCode -ne 0) { throw 'Clipboard mux command failed.' }
        $output = $stdout.GetAwaiter().GetResult()
        if ($output.Length -gt 2097152) { throw 'Clipboard mux response exceeded its limit.' }
        return $output
    }
    catch {
        # No raw stderr, arguments, encoded receiver or stdin in errors. Those
        # may contain private image data or authentication/configuration details.
        if ($_.Exception.Message -eq 'Clipboard mux command timed out.') { throw 'Clipboard mux command timed out.' }
        throw 'Clipboard mux command failed.'
    }
    finally {
        if ($process) {
            try { if (-not $process.HasExited) { $process.Kill($true); $process.WaitForExit(1000) | Out-Null } }
            catch { }
            $process.Dispose()
        }
    }
}

function ConvertFrom-WezboxImagePath {
    param([string]$EncodedPath, [string]$UploadId)
    if ($UploadId -cnotmatch '^[a-f0-9]{32}$' -or $EncodedPath.Length -gt 4096 -or
            $EncodedPath -cnotmatch '^[A-Za-z0-9+/]+={0,2}$') { throw 'Invalid clipboard destination.' }
    try {
        $bytes = [Convert]::FromBase64String($EncodedPath)
        $path = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    }
    catch { throw 'Invalid clipboard destination.' }
    # The receiver creates a drive-absolute local path, never UNC/device paths.
    # Control characters (especially newlines) must never reach the agent pane.
    if ($path -notmatch '^[A-Za-z]:\\' -or $path -match '[\x00-\x1f\x7f"<>|*?]' -or
            $path.Substring(2).Contains(':') -or $path.Contains('/') -or
            $path -cnotmatch ('\\Wezbox\\clipboard\\' + $UploadId + '\\clipboard\.png$')) {
        throw 'Invalid clipboard destination.'
    }
    foreach ($component in $path.Substring(3).Split('\')) {
        if ([string]::IsNullOrWhiteSpace($component) -or $component -in @('.', '..') -or
                $component.EndsWith('.') -or $component.EndsWith(' ')) { throw 'Invalid clipboard destination.' }
    }
    return $path
}

function Invoke-WezboxImageUpload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Wezterm,
        [Parameter(Mandatory)][string]$Config,
        [Parameter(Mandatory)][string]$Domain,
        [Parameter(Mandatory)][ValidateRange(0, 2147483647)][int]$PaneId,
        [Parameter(Mandatory)][byte[]]$Bytes,
        [ValidateRange(5, 600)][int]$TimeoutSeconds = 120,
        [string]$PowerShell = 'powershell.exe'
    )
    Assert-WezboxClipboardPng $Bytes
    if ($Domain -cnotmatch '^[A-Za-z][A-Za-z0-9_-]{0,31}$' -or $Domain -ieq 'local') {
        throw 'Select an attached remote Wezbox domain.'
    }
    if ([string]::IsNullOrWhiteSpace($env:WEZTERM_UNIX_SOCKET)) {
        throw 'Clipboard upload requires the existing WezTerm GUI connection.'
    }
    if ([string]::IsNullOrWhiteSpace($PowerShell) -or $PowerShell -match '[\x00-\x1f]') {
        throw 'Invalid remote PowerShell executable.'
    }
    $hash = Get-WezboxClipboardSha256 $Bytes
    $token = [guid]::NewGuid().ToString('N')
    $uploadId = [guid]::NewGuid().ToString('N')
    $receiver = [IO.File]::ReadAllText("$PSScriptRoot\Receive-ClipboardImage.ps1")
    $command = "& {`n$receiver`n} -Token '$token' -UploadId '$uploadId' -Length $($Bytes.Length) -Sha256 '$hash' -TimeoutSeconds $TimeoutSeconds"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    if ($encoded.Length + $PowerShell.Length + 100 -gt 32760) { throw 'Clipboard receiver exceeds the Windows command limit.' }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $receiverPane = $null
    $context = @{ Wezterm = $Wezterm; Config = $Config }

    function Invoke-TransferCli {
        param([string[]]$CliArguments, [string]$Text)
        $remaining = ($TimeoutSeconds * 1000) - [int]$clock.ElapsedMilliseconds
        if ($remaining -le 0) { throw 'Clipboard upload timed out.' }
        Invoke-WezboxImageCli @context -Arguments $CliArguments -InputText $Text -TimeoutMilliseconds ([Math]::Min(10000, $remaining))
    }
    function Wait-TransferMarker {
        param([string]$Expected)
        while ($true) {
            # get-text reports physical wrapped rows. Remove only line endings;
            # acknowledgments and base64 paths have no embedded whitespace.
            $text = (Invoke-TransferCli @('get-text', '--pane-id', [string]$receiverPane, '--start-line', '-1024')) -replace '[\r\n]', ''
            if ($text.Contains("WZI1:${token}:ERROR:")) { throw 'Remote clipboard receiver rejected the upload.' }
            if ($text.Contains("WZI1:${token}:${Expected};")) { return $text }
            if ($Expected -eq 'DONE' -and $text -cmatch ("WZI1:${token}:DONE:([0-9]{1,8}):([a-f0-9]{64}):([A-Za-z0-9+/]{1,4096}={0,2});")) {
                return $text
            }
            if ($clock.ElapsedMilliseconds -ge $TimeoutSeconds * 1000) { throw 'Clipboard upload timed out.' }
            Start-Sleep -Milliseconds 40
        }
    }
    try {
        # Pinned WezTerm's list JSON has pane_id/window_id but NO domain. The Lua
        # launcher must authoritatively check get_domain_name() before invoking
        # this function. Here we recheck existence, and explicitly select Domain
        # for spawn; we never send-text to PaneId or infer a default domain.
        try { $panes = @(Invoke-TransferCli @('list', '--format', 'json') | ConvertFrom-Json) }
        catch { throw 'Cannot inspect the existing WezTerm pane.' }
        $original = @($panes | Where-Object { $_.pane_id -eq $PaneId })
        if ($original.Count -ne 1) { throw 'The original WezTerm pane is no longer available.' }
        if ($original[0].PSObject.Properties['domain_name'] -and $original[0].domain_name -cne $Domain) {
            throw 'The original pane does not belong to the selected domain.'
        }
        $spawn = (Invoke-TransferCli @('spawn', '--pane-id', [string]$PaneId, '--domain-name', $Domain,
            '--', $PowerShell, '-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded)).Trim()
        if ($spawn -cnotmatch '^[0-9]{1,10}$' -or [long]$spawn -gt [int]::MaxValue -or [int]$spawn -eq $PaneId) {
            throw 'Cannot identify the temporary clipboard pane.'
        }
        $receiverPane = [int]$spawn
        Wait-TransferMarker 'READY' | Out-Null
        $sequence = 0
        $batch = 0
        $offset = 0
        while ($offset -lt $Bytes.Length) {
            $frames = [Text.StringBuilder]::new(66000)
            for ($i = 0; $i -lt 32 -and $offset -lt $Bytes.Length; $i++) {
                $count = [Math]::Min(1536, $Bytes.Length - $offset)
                $base64 = [Convert]::ToBase64String($Bytes, $offset, $count)
                $frames.Append("D:${sequence}:${base64}`r") | Out-Null
                $offset += $count
                $sequence++
            }
            $frames.Append("B:${batch}`r") | Out-Null
            Invoke-TransferCli @('send-text', '--pane-id', [string]$receiverPane, '--no-paste') $frames.ToString() | Out-Null
            Wait-TransferMarker "ACK:${batch}" | Out-Null
            $batch++
        }
        Invoke-TransferCli @('send-text', '--pane-id', [string]$receiverPane, '--no-paste') "E`r" | Out-Null
        $result = Wait-TransferMarker 'DONE'
        if ($result -cnotmatch ("WZI1:${token}:DONE:([0-9]{1,8}):([a-f0-9]{64}):([A-Za-z0-9+/]{1,4096}={0,2});") -or
                [long]$Matches[1] -ne $Bytes.Length -or $Matches[2] -cne $hash) { throw 'Clipboard completion integrity check failed.' }
        return ConvertFrom-WezboxImagePath $Matches[3] $uploadId
    }
    finally {
        if ($null -ne $receiverPane) {
            try { Invoke-WezboxImageCli @context -Arguments @('kill-pane', '--pane-id', [string]$receiverPane) -TimeoutMilliseconds 3000 | Out-Null }
            catch { } # Receiver also has an independent overall deadline.
        }
    }
}

Export-ModuleMember -Function Invoke-WezboxImageUpload, Invoke-WezboxImageCli, Assert-WezboxClipboardPng,
    Get-WezboxClipboardSha256, ConvertFrom-WezboxImagePath
