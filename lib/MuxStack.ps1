Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-WezboxStackPath {
    param([string]$Path)
    if (-not [IO.Path]::IsPathFullyQualified($Path)) { throw "Expected an absolute path: $Path" }
    $entry = [IO.Path]::GetFullPath($Path)
    while ($entry) {
        if ((Test-Path -LiteralPath $entry) -and
            ((Get-Item -LiteralPath $entry -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Refusing a reparse-point path: $entry"
        }
        $entry = [IO.Path]::GetDirectoryName($entry)
    }
}

function Get-WezboxStackHash {
    param([byte[]]$Bytes)
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

function ConvertTo-WezboxStackImage {
    param([byte[]]$Bytes)
    if ($Bytes.Length -lt 64 -or $Bytes[0] -ne 0x4d -or $Bytes[1] -ne 0x5a) {
        throw 'Invalid DOS header.'
    }
    $pe = [long][BitConverter]::ToUInt32($Bytes, 60)
    if ($pe -lt 64 -or $pe + 24 -gt $Bytes.Length -or
        [BitConverter]::ToUInt32($Bytes, [int]$pe) -ne 0x4550 -or
        [BitConverter]::ToUInt16($Bytes, [int]$pe + 4) -ne 0x8664) {
        throw 'Expected a bounded AMD64 PE header.'
    }
    $optional = [int]$pe + 24
    $length = [BitConverter]::ToUInt16($Bytes, [int]$pe + 20)
    if ($length -lt 152 -or [long]$optional + $length -gt $Bytes.Length -or
        [BitConverter]::ToUInt16($Bytes, $optional) -ne 0x20b) {
        throw 'Expected a bounded PE32+ optional header.'
    }
    $directories = [BitConverter]::ToUInt32($Bytes, $optional + 108)
    if ($directories -lt 5 -or 112L + 8L * $directories -gt $length -or
        [BitConverter]::ToUInt32($Bytes, $optional + 144) -ne 0 -or
        [BitConverter]::ToUInt32($Bytes, $optional + 148) -ne 0) {
        throw 'Unsupported or certificate-bearing PE data directories.'
    }
    if ([BitConverter]::ToUInt64($Bytes, $optional + 72) -ne 1048576 -or
        [BitConverter]::ToUInt64($Bytes, $optional + 80) -ne 4096 -or
        [BitConverter]::ToUInt32($Bytes, $optional + 64) -ne 0) {
        throw 'Expected the pinned mux with 1 MiB reserve, 4 KiB commit and zero checksum.'
    }
    $result = [byte[]]$Bytes.Clone()
    [BitConverter]::GetBytes([uint64]8388608).CopyTo($result, $optional + 72)
    return ,$result
}

function Assert-WezboxStackUnsigned {
    param([string]$Path)
    $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    if ($signature.Status -ne 'NotSigned') {
        throw "The mux must be conclusively unsigned; signature status: $($signature.Status)"
    }
}

function Get-WezboxStackFiles {
    param([string]$Directory, [System.Collections.IDictionary]$Hashes, [switch]$Exact)
    Assert-WezboxStackPath $Directory
    $names = @('wezterm.exe', 'wezterm-mux-server.exe', 'OpenConsole.exe', 'conpty.dll')
    if ($Exact) {
        $entries = @(Get-ChildItem -LiteralPath $Directory -Force)
        if ($entries.Count -ne $names.Count -or @($entries | Where-Object { $_.PSIsContainer -or $_.Name -notin $names }).Count) {
            throw 'The derived runtime must contain only the four expected host files.'
        }
    }
    $files = @{}
    foreach ($name in $names) {
        if (-not $Hashes.Contains($name) -or $Hashes[$name] -notmatch '^[0-9a-fA-F]{64}$') {
            throw "Missing or invalid expected hash: $name"
        }
        $path = Join-Path $Directory $name
        Assert-WezboxStackPath $path
        $bytes = [IO.File]::ReadAllBytes($path)
        if ((Get-WezboxStackHash $bytes) -ne $Hashes[$name]) {
            throw "Unexpected runtime checksum: $path"
        }
        $files[$name] = $bytes
    }
    return $files
}

function Set-WezboxMuxStack {
    param(
        [string]$ProfilePath,
        [ValidateSet(0, 8)][int]$StackReserveMiB,
        [string]$SourceRoot
    )
    Assert-WezboxStackPath $ProfilePath
    $ProfilePath = [IO.Path]::GetFullPath($ProfilePath)
    $directory = Split-Path $ProfilePath -Parent
    $lock = [IO.File]::Open("$ProfilePath.mux-stack.lock", 'OpenOrCreate', 'ReadWrite', 'None')
    try {
        $profileBytes = [IO.File]::ReadAllBytes($ProfilePath)
        $profileHash = Get-WezboxStackHash $profileBytes
        $profile = [Text.Encoding]::UTF8.GetString($profileBytes) | ConvertFrom-Json -AsHashtable
        if ($profile.schema -ne 1 -or $profile.role -ne 'host' -or
            -not $profile.weztermDirectory -or -not $profile.weztermVersion) {
            throw 'Select an existing schema-1 Wezbox host profile.'
        }
        $state = if ($profile.Contains('muxStackWorkaround')) { $profile.muxStackWorkaround } else { $null }
        if ($state) {
            if ($state.schema -ne 1 -or $state.reserveBytes -ne 8388608 -or
                $profile.weztermDirectory -ne $state.derivedDirectory -or
                $profile.weztermVersion -ne $state.version) {
                throw 'The profile no longer matches the recorded mux stack workaround.'
            }
            $variantRoot = [IO.Path]::GetFullPath((Join-Path $directory 'mux-stack')) + [IO.Path]::DirectorySeparatorChar
            if (-not ([IO.Path]::GetFullPath($state.derivedDirectory)).StartsWith($variantRoot, [StringComparison]::OrdinalIgnoreCase) -or
                $state.originalDirectory -eq $state.derivedDirectory) {
                throw 'Invalid mux stack workaround provenance.'
            }
            $original = $state.originalDirectory
        }
        else { $original = $profile.weztermDirectory }

        if ($StackReserveMiB -eq 0) {
            if (-not $state) { return }
            $null = Get-WezboxStackFiles $original $state.originalHashes
            $profile.weztermDirectory = $original
            $profile.Remove('muxStackWorkaround')
        }
        else {
            $dependency = (Get-Content -LiteralPath "$SourceRoot\dependencies.json" -Raw | ConvertFrom-Json -AsHashtable).wezterm
            if ($profile.weztermVersion -ne $dependency.version) {
                throw 'The profile version does not match the supported dependency manifest.'
            }
            $files = Get-WezboxStackFiles $original $dependency.files
            Assert-WezboxStackUnsigned (Join-Path $original 'wezterm-mux-server.exe')
            $files['wezterm-mux-server.exe'] = ConvertTo-WezboxStackImage $files['wezterm-mux-server.exe']
            $originalHashes = @{}
            $derivedHashes = @{}
            foreach ($name in $files.Keys) {
                $originalHashes[$name] = $dependency.files[$name]
                $derivedHashes[$name] = Get-WezboxStackHash $files[$name]
            }
            $variantRoot = Join-Path $directory 'mux-stack'
            Assert-WezboxStackPath $variantRoot
            $variant = Join-Path $variantRoot $derivedHashes['wezterm-mux-server.exe']
            Assert-WezboxStackPath $variant
            if ($state -and ($state.derivedDirectory -ne $variant -or $state.originalDirectory -ne $original)) {
                throw 'The recorded variant does not match this source binary.'
            }
            if (Test-Path -LiteralPath $variant) {
                $null = Get-WezboxStackFiles $variant $derivedHashes -Exact
            }
            else {
                if ($state) { throw 'The selected mux stack variant is missing; refusing to recreate it silently.' }
                Protect-WezboxDirectory $variantRoot
                $temporary = Join-Path $variantRoot ('.prepare-' + [guid]::NewGuid().ToString('N'))
                Protect-WezboxDirectory $temporary
                try {
                    foreach ($name in $files.Keys) {
                        [IO.File]::WriteAllBytes((Join-Path $temporary $name), $files[$name])
                    }
                    $null = Get-WezboxStackFiles $temporary $derivedHashes -Exact
                    [IO.Directory]::Move($temporary, $variant)
                }
                finally {
                    if (Test-Path -LiteralPath $temporary) { Remove-Item -LiteralPath $temporary -Recurse -Force }
                }
            }
            if ($state) {
                foreach ($name in $files.Keys) {
                    if ($state.originalHashes[$name] -ne $originalHashes[$name] -or
                        $state.derivedHashes[$name] -ne $derivedHashes[$name]) {
                        throw 'Recorded mux stack hashes do not match the verified source and variant.'
                    }
                }
                return
            }
            $profile.weztermDirectory = $variant
            $profile.muxStackWorkaround = @{
                schema = 1; version = $profile.weztermVersion; preparedAt = [DateTimeOffset]::Now.ToString('o')
                originalDirectory = $original; derivedDirectory = $variant
                originalHashes = $originalHashes; derivedHashes = $derivedHashes
                originalReserveBytes = 1048576; reserveBytes = 8388608; commitBytes = 4096
            }
        }
        if ((Get-WezboxStackHash ([IO.File]::ReadAllBytes($ProfilePath))) -ne $profileHash) {
            throw 'The profile changed during preparation; selection was not saved.'
        }
        Save-WezboxJson $ProfilePath $profile
    }
    finally { $lock.Dispose() }
}
