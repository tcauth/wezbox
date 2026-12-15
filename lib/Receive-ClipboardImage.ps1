[CmdletBinding()]
param(
    [string]$Token,
    [string]$UploadId,
    [long]$Length,
    [string]$Sha256,
    [ValidateRange(1, 600)][int]$TimeoutSeconds = 120,
    [switch]$DefinitionsOnly
)

# This file is also embedded, verbatim, in an EncodedCommand. Keep it independent
# of installed modules and compatible with Windows PowerShell 5.1.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Assert-WezboxClipboardPng {
    param([byte[]]$Bytes)
    if ($null -eq $Bytes -or $Bytes.Length -lt 57 -or $Bytes.Length -gt 8388608) {
        throw 'Clipboard PNG must be between 57 bytes and 8 MiB.'
    }
    $signature = [byte[]](137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82)
    for ($i = 0; $i -lt $signature.Length; $i++) {
        if ($Bytes[$i] -ne $signature[$i]) { throw 'Clipboard image is not a PNG with an IHDR header.' }
    }
    [long]$width = ([long]$Bytes[16] * 16777216) + ($Bytes[17] * 65536) + ($Bytes[18] * 256) + $Bytes[19]
    [long]$height = ([long]$Bytes[20] * 16777216) + ($Bytes[21] * 65536) + ($Bytes[22] * 256) + $Bytes[23]
    if ($width -lt 1 -or $height -lt 1 -or $width -gt 32768 -or $height -gt 32768 -or $width * $height -gt 40000000) {
        throw 'Clipboard PNG dimensions exceed the image limit.'
    }
    $depths = switch ($Bytes[25]) {
        0 { @(1, 2, 4, 8, 16) }
        2 { @(8, 16) }
        3 { @(1, 2, 4, 8) }
        4 { @(8, 16) }
        6 { @(8, 16) }
        default { @() }
    }
    if ($Bytes[24] -notin $depths -or $Bytes[26] -ne 0 -or $Bytes[27] -ne 0 -or $Bytes[28] -gt 1) {
        throw 'Clipboard PNG has an invalid IHDR format.'
    }
    $iend = [byte[]](0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130)
    for ($i = 0; $i -lt $iend.Length; $i++) {
        if ($Bytes[$Bytes.Length - 12 + $i] -ne $iend[$i]) { throw 'Clipboard PNG is missing its IEND terminator.' }
    }
    # This is a bounded header/trailer sanity check, not an image decoder. The
    # transfer hash checks every byte; PNG chunk CRCs/decompression are not run.
}

function Get-WezboxClipboardSha256 {
    param([byte[]]$Bytes)
    $hash = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($hash.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $hash.Dispose() }
}

function Protect-WezboxClipboardDirectory {
    param([string]$Path)
    if ([IO.Directory]::Exists($Path) -and
            ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Clipboard storage cannot be a reparse point.'
    }
    [IO.Directory]::CreateDirectory($Path) | Out-Null
    $acl = [Security.AccessControl.DirectorySecurity]::new()
    $acl.SetAccessRuleProtection($true, $false)
    $owner = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl.SetOwner($owner)
    foreach ($identity in @($owner, [Security.Principal.SecurityIdentifier]::new('S-1-5-18'),
            [Security.Principal.SecurityIdentifier]::new('S-1-5-32-544'))) {
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $identity, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
    }
    $item = [IO.DirectoryInfo]::new($Path)
    if ($item.PSObject.Methods['SetAccessControl']) { $item.SetAccessControl($acl) }
    else { [IO.FileSystemAclExtensions]::SetAccessControl($item, $acl) }
}

if ($DefinitionsOnly) { return }

$clock = [Diagnostics.Stopwatch]::StartNew()
$inputReader = $null
$directory = $null
$path = $null
$partial = $null
$createdFile = $false
$finalized = $false
$complete = $false
$failure = 'PROTOCOL'
try {
    if ($Token -cnotmatch '^[a-f0-9]{32}$' -or $UploadId -cnotmatch '^[a-f0-9]{32}$' -or
            $Sha256 -cnotmatch '^[a-f0-9]{64}$' -or $Length -lt 57 -or $Length -gt 8388608) {
        throw 'Invalid transfer metadata.'
    }
    $failure = 'INPUT'
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public sealed class WezboxClipboardInput : IDisposable {
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr GetStdHandle(int id);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetConsoleMode(IntPtr handle, out uint mode);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetConsoleMode(IntPtr handle, uint mode);
    readonly BlockingCollection<string> lines = new BlockingCollection<string>(64);
    readonly IntPtr handle;
    readonly uint savedMode;
    readonly bool console;
    volatile bool disposed;
    volatile bool invalid;
    public WezboxClipboardInput() {
        handle = GetStdHandle(-10);
        uint mode;
        console = GetConsoleMode(handle, out mode);
        savedMode = mode;
        // Disable both echo and cooked line input before advertising READY.
        // Raw input avoids the Windows ~4K cooked-console buffer entirely;
        // individual protocol lines are still limited to 2080 ASCII bytes.
        if (console) {
            if (!SetConsoleMode(handle, (mode & ~(2u | 4u | 64u)) | 128u))
                throw new IOException("Cannot secure clipboard console input.");
        } else if (!Console.IsInputRedirected) {
            throw new IOException("Cannot inspect clipboard console input.");
        }
        var worker = new Thread(Read) { IsBackground = true };
        worker.Start();
    }
    void Read() {
        try {
            var stream = Console.OpenStandardInput();
            var buffer = new byte[4096];
            var line = new StringBuilder(2080);
            bool afterCR = false;
            while (!disposed) {
                int count = stream.Read(buffer, 0, buffer.Length);
                if (count == 0) break;
                for (int i = 0; i < count; ++i) {
                    byte value = buffer[i];
                    if (value == 10 && afterCR) { afterCR = false; continue; }
                    afterCR = value == 13;
                    if (value == 10 || value == 13) {
                        lines.Add(line.ToString());
                        line.Clear();
                    } else {
                        if (value < 32 || value > 126 || line.Length >= 2080) {
                            invalid = true; return;
                        }
                        line.Append((char)value);
                    }
                }
            }
            if (line.Length != 0) invalid = true;
        } catch { if (!disposed) invalid = true; }
        finally { lines.CompleteAdding(); }
    }
    public string ReadLine(int timeoutMilliseconds) {
        string line;
        if (invalid) throw new IOException("Invalid clipboard input.");
        if (lines.TryTake(out line, timeoutMilliseconds)) return line;
        if (lines.IsCompleted) throw new EndOfStreamException("Clipboard input ended.");
        throw new TimeoutException("Clipboard input timed out.");
    }
    public void Dispose() {
        disposed = true;
        if (console) SetConsoleMode(handle, savedMode);
        // The reader is a background thread: do not block disposal on a console
        // ReadFile. The containing short-lived receiver process owns its lifetime.
    }
}
'@
    $inputReader = [WezboxClipboardInput]::new()
    $bytes = [byte[]]::new([int]$Length)
    [long]$received = 0
    $sequence = 0
    $batch = 0
    $pending = 0
    [Console]::WriteLine("WZI1:${Token}:READY;")
    $failure = 'PROTOCOL'
    while ($true) {
        $remaining = ($TimeoutSeconds * 1000) - [int]$clock.ElapsedMilliseconds
        if ($remaining -le 0) { $failure = 'TIMEOUT'; throw 'Clipboard input timed out.' }
        try { $line = $inputReader.ReadLine($remaining) }
        catch [TimeoutException] { $failure = 'TIMEOUT'; throw }
        if ($line -cmatch '^D:([0-9]{1,6}):([A-Za-z0-9+/]{1,2048}={0,2})$') {
            if ([int]$Matches[1] -ne $sequence -or $pending -ge 32) { throw 'Invalid sequence.' }
            $chunk = [Convert]::FromBase64String($Matches[2])
            $expected = [int][Math]::Min(1536, $Length - $received)
            if ($expected -le 0 -or $chunk.Length -ne $expected -or
                    [Convert]::ToBase64String($chunk) -cne $Matches[2]) { throw 'Invalid chunk length.' }
            [Array]::Copy($chunk, 0, $bytes, [int]$received, $chunk.Length)
            $received += $chunk.Length
            $sequence++
            $pending++
        }
        elseif ($line -cmatch '^B:([0-9]{1,6})$') {
            if ([int]$Matches[1] -ne $batch -or $pending -lt 1 -or
                    ($pending -ne 32 -and $received -ne $Length)) { throw 'Invalid batch.' }
            [Console]::WriteLine("WZI1:${Token}:ACK:${batch};")
            $batch++
            $pending = 0
        }
        elseif ($line -ceq 'E') {
            if ($received -ne $Length -or $pending -ne 0) { throw 'Incomplete image.' }
            break
        }
        else { throw 'Invalid frame.' }
    }
    $failure = 'INTEGRITY'
    if ((Get-WezboxClipboardSha256 $bytes) -cne $Sha256) { throw 'Clipboard hash mismatch.' }
    Assert-WezboxClipboardPng $bytes
    $failure = 'STORAGE'
    $local = [Environment]::GetFolderPath('LocalApplicationData')
    if ([string]::IsNullOrWhiteSpace($local) -or -not [IO.Path]::IsPathRooted($local)) { throw 'No local storage.' }
    $base = Join-Path $local 'Wezbox'
    if (Test-Path -LiteralPath $base) {
        if ((Get-Item -LiteralPath $base -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unsafe storage.' }
    }
    else { [IO.Directory]::CreateDirectory($base) | Out-Null }
    $root = Join-Path $base 'clipboard'
    Protect-WezboxClipboardDirectory $root
    $directory = Join-Path $root $UploadId
    if (Test-Path -LiteralPath $directory) { $directory = $null; throw 'Upload already exists.' }
    Protect-WezboxClipboardDirectory $directory
    $path = Join-Path $directory 'clipboard.png'
    $partial = Join-Path $directory 'clipboard.part'
    $stream = [IO.FileStream]::new($partial, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    $createdFile = $true
    try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush() }
    finally { $stream.Dispose() }
    [IO.File]::Move($partial, $path)
    $finalized = $true
    $encodedPath = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($path))
    if ($encodedPath.Length -gt 4096) { throw 'Storage path is too long.' }
    $complete = $true
    [Console]::WriteLine("WZI1:${Token}:DONE:${Length}:${Sha256}:${encodedPath};")
    # Keep the acknowledgment accessible to get-text until the client kills this
    # pane. A vanished client cannot leave an indefinitely running receiver.
    while ($clock.ElapsedMilliseconds -lt $TimeoutSeconds * 1000) { Start-Sleep -Milliseconds 100 }
}
catch {
    if ($Token -cmatch '^[a-f0-9]{32}$') { [Console]::WriteLine("WZI1:${Token}:ERROR:${failure};") }
}
finally {
    if ($inputReader) { $inputReader.Dispose() }
    if (-not $complete) {
        if ($createdFile) { [IO.File]::Delete($partial) }
        if ($finalized) { [IO.File]::Delete($path) }
        if ($directory -and [IO.Directory]::Exists($directory)) { [IO.Directory]::Delete($directory, $false) }
    }
}
