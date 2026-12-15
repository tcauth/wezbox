[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$ProfilePath,
    [Parameter(Mandatory)][ValidateRange(0, 2147483647)][int]$PaneId
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\Wezbox.psm1" -Force -DisableNameChecking
Import-Module "$PSScriptRoot\ClipboardImage.psm1" -Force -DisableNameChecking

try {
    $profile = Read-WezboxClientState $ProfilePath
    if (-not $profile -or $profile.role -ne 'laptop') { throw 'A laptop profile is required.' }
    Assert-WezboxName $profile.name
    if (-not $env:WEZTERM_UNIX_SOCKET) { throw 'Start image paste from the WezBox shortcut.' }
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
        throw 'Clipboard access requires PowerShell -STA.'
    }
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    $image = [Windows.Forms.Clipboard]::GetImage()
    if ($null -eq $image) { throw 'The clipboard has no image. Copy a screenshot first.' }
    $stream = [IO.MemoryStream]::new()
    try {
        if ([long]$image.Width * $image.Height -gt 40000000) { throw 'The image exceeds 40 million pixels.' }
        $image.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
        $bytes = $stream.ToArray()
    }
    finally { $stream.Dispose(); $image.Dispose() }

    $wezterm = Join-Path $profile.weztermDirectory 'wezterm.exe'
    Write-Host 'Uploading clipboard image over the existing authenticated WezBox connection...'
    $path = Invoke-WezboxImageUpload -Wezterm $wezterm -Config $profile.config `
        -Domain $profile.name -PaneId $PaneId -Bytes $bytes
    # A quoted path is data for the agent, not a command. Never append Enter.
    $quoted = "'" + $path.Replace("'", "''") + "'"
    Invoke-WezboxImageCli -Wezterm $wezterm -Config $profile.config `
        -Arguments @('send-text', '--pane-id', "$PaneId") -InputText $quoted | Out-Null
    Invoke-WezboxImageCli -Wezterm $wezterm -Config $profile.config `
        -Arguments @('activate-pane', '--pane-id', "$PaneId") | Out-Null
    Write-Host "Pasted image path (not submitted): $path"
}
catch {
    Write-Host "Image paste failed: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'The shortcut did not press Enter. Close this tab when ready.'
    exit 1
}
