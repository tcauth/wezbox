# No param block: everything after -- belongs to the remote executable, not PowerShell.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$result = $null
Import-Module "$PSScriptRoot/Exec.psm1" -DisableNameChecking
try {
    $options = Get-WezboxExecOptions @($args)
    if ($options.help) {
        @'
Usage:
  wezbox exec PROFILE [OPTIONS] -- EXECUTABLE [ARG ...]
  wezbox exec PROFILE --status ID [--json] [--kettlebridge]

Windows client -> Windows host, pinned WezTerm, no GUI required or launched.
Uses the existing profile, private Dev Tunnel and verified mutual TLS.

Options (before --):
  --cwd PATH                Absolute Windows host working directory
  --remote-pwsh PATH        Host PowerShell 7 executable (default pwsh.exe on host PATH)
  --id ID                   32 hexadecimal characters (default: fresh random ID)
  --status ID               Read a prior remote receipt; never runs its command
  --timeout-seconds N       Remote command deadline, 1..86400 (default 300)
  --wait-seconds N          Client result wait, 1..86760 (default 360)
  --max-output-bytes N      Combined stdout+stderr cap, 1024..16777216 (default 1MiB)
  --json                    Receipt JSON; stdout/stderr are base64 byte strings
  --kettlebridge            Normal phone approval; prints link/QR-page URL, no browser launch
  --broker HTTPS_ORIGIN     Override this invocation's trusted Kettlebridge broker
  --help                    Show this help

Stdin is closed (EOF); no piping, prompts or TTY programs. Output is buffered,
not streamed, then written as exact stdout/stderr bytes, without terminal escapes
or formatting added by Wezbox. No cross-stream ordering is promised. PowerShell
cmdlets require an explicit pwsh.exe -NoProfile -Command argument.

Exit: remote native code when completed; 124 remote timeout; 125 unknown/running;
126 launch/output-limit failure; 127 client/pre-submission failure. Remote codes
can overlap these values: use --json for unambiguous state.

Timeout or disconnect after submission can mean the command ran. Never blindly
replay under a new ID. Query --status with the SAME profile/auth mode and ID.
Receipts retain command output on the host; see docs/headless-exec.md.
'@ | Write-Output
        exit 0
    }
    $result = Invoke-WezboxExec (Split-Path $PSScriptRoot -Parent) $options
    if ($options.json) {
        [Console]::Out.WriteLine(($result | ConvertTo-Json -Depth 8 -Compress))
    }
    else {
        foreach ($pair in @(@('stdout', [Console]::OpenStandardOutput()), @('stderr', [Console]::OpenStandardError()))) {
            $bytes = [Convert]::FromBase64String([string]$result.($pair[0]))
            $pair[1].Write($bytes, 0, $bytes.Length); $pair[1].Flush()
        }
        if ($result.state -ne 'completed') { [Console]::Error.WriteLine("Wezbox $($result.state) ($($result.id)): $($result.message)") }
    }
    exit (Get-WezboxExecExitCode $result)
}
catch {
    if ($result) {
        [Console]::Error.WriteLine("Execution $($result.id) returned state $($result.state), but local output delivery failed. Query the same ID; do not replay the command.")
        exit 125
    }
    [Console]::Error.WriteLine("Wezbox exec failed before confirmed submission: $($_.Exception.Message)")
    exit 127
}
