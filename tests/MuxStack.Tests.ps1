& {
    . "$source\lib\MuxStack.ps1"
    $stackRoot = Join-Path $scratch 'mux-stack-tests'
    Protect-WezboxDirectory $stackRoot
    $fixtureSource = Join-Path $stackRoot 'source'
    $original = Join-Path $stackRoot 'original'
    Protect-WezboxDirectory $fixtureSource
    Protect-WezboxDirectory $original

    function New-StackTestImage {
        $bytes = [byte[]]::new(1024)
        $bytes[0] = 0x4d; $bytes[1] = 0x5a
        [BitConverter]::GetBytes([uint32]128).CopyTo($bytes, 60)
        [BitConverter]::GetBytes([uint32]0x4550).CopyTo($bytes, 128)
        [BitConverter]::GetBytes([uint16]0x8664).CopyTo($bytes, 132)
        [BitConverter]::GetBytes([uint16]240).CopyTo($bytes, 148)
        [BitConverter]::GetBytes([uint16]0x20b).CopyTo($bytes, 152)
        [BitConverter]::GetBytes([uint64]1048576).CopyTo($bytes, 224)
        [BitConverter]::GetBytes([uint64]4096).CopyTo($bytes, 232)
        [BitConverter]::GetBytes([uint32]16).CopyTo($bytes, 260)
        return ,$bytes
    }

    $bytes = New-StackTestImage
    $patched = ConvertTo-WezboxStackImage $bytes
    Assert ([BitConverter]::ToUInt64($patched, 224) -eq 8388608) 'Mux reserve increases to 8 MiB'
    Assert ([BitConverter]::ToUInt64($patched, 232) -eq 4096) 'Stack commit stays at 4 KiB'
    Assert ([BitConverter]::ToUInt64($bytes, 224) -eq 1048576) 'Original byte buffer remains unchanged'
    $outside = @(for ($i = 0; $i -lt $bytes.Length; $i++) {
        if (($i -lt 224 -or $i -ge 232) -and $bytes[$i] -ne $patched[$i]) { $i }
    })
    Assert ($outside.Count -eq 0) 'Only the PE stack reserve field changes'
    Assert-Throws { ConvertTo-WezboxStackImage ([byte[]]::new(20)) } 'Reject truncated DOS header'
    Assert-Throws { ConvertTo-WezboxStackImage $patched } 'Never repatch or shrink an already enlarged reserve'
    foreach ($case in @(
        @{ name = 'DOS signature'; offset = 0; value = [byte[]]@(0) },
        @{ name = 'PE signature'; offset = 128; value = [byte[]]@(0) },
        @{ name = 'PE offset bounds'; offset = 60; value = [BitConverter]::GetBytes([uint32]4294967280) },
        @{ name = 'architecture'; offset = 132; value = [BitConverter]::GetBytes([uint16]0x14c) },
        @{ name = 'optional header bounds'; offset = 148; value = [BitConverter]::GetBytes([uint16]1024) },
        @{ name = 'short optional header'; offset = 148; value = [BitConverter]::GetBytes([uint16]80) },
        @{ name = 'optional header magic'; offset = 152; value = [BitConverter]::GetBytes([uint16]0x10b) },
        @{ name = 'directory count bounds'; offset = 260; value = [BitConverter]::GetBytes([uint32]100) },
        @{ name = 'missing certificate directory'; offset = 260; value = [BitConverter]::GetBytes([uint32]4) },
        @{ name = 'certificate offset'; offset = 296; value = [BitConverter]::GetBytes([uint32]800) },
        @{ name = 'certificate size'; offset = 300; value = [BitConverter]::GetBytes([uint32]8) },
        @{ name = 'nonzero checksum'; offset = 216; value = [BitConverter]::GetBytes([uint32]1) },
        @{ name = 'unexpected commit'; offset = 232; value = [BitConverter]::GetBytes([uint64]8192) },
        @{ name = 'larger reserve'; offset = 224; value = [BitConverter]::GetBytes([uint64]16777216) }
    )) {
        $bad = [byte[]]$bytes.Clone()
        $case.value.CopyTo($bad, $case.offset)
        Assert-Throws { ConvertTo-WezboxStackImage $bad } "Reject unsupported PE $($case.name)"
    }

    $signatureStatus = 'NotSigned'
    $signaturePaths = [Collections.Generic.List[string]]::new()
    function Get-AuthenticodeSignature {
        param($LiteralPath, $ErrorAction)
        $signaturePaths.Add($LiteralPath)
        return @{ Status = $signatureStatus }
    }
    foreach ($signatureStatus in @('Valid', 'HashMismatch', 'UnknownError', 'NotTrusted')) {
        Assert-Throws { Assert-WezboxStackUnsigned 'original.exe' } "Reject signature status $signatureStatus"
    }
    $signatureStatus = 'NotSigned'
    Assert-WezboxStackUnsigned 'original.exe'

    $hashes = @{}
    foreach ($name in @('wezterm.exe', 'wezterm-mux-server.exe', 'OpenConsole.exe', 'conpty.dll')) {
        $content = if ($name -eq 'wezterm-mux-server.exe') { $bytes } else { [Text.Encoding]::UTF8.GetBytes("fixture $name") }
        [IO.File]::WriteAllBytes((Join-Path $original $name), $content)
        $hashes[$name] = Get-WezboxStackHash $content
    }
    Save-WezboxJson "$fixtureSource\dependencies.json" @{ wezterm = @{ version = 'fixture'; files = $hashes } }
    $profileDirectory = Join-Path $stackRoot 'Work'
    Protect-WezboxDirectory $profileDirectory
    $profilePath = Join-Path $profileDirectory 'profile.json'
    Save-WezboxJson $profilePath @{
        schema = 1; role = 'host'; name = 'Work'; weztermVersion = 'fixture'; weztermDirectory = $original
        port = 19879; unrelated = @{ preserved = 'yes' }
    }
    $before = [IO.File]::ReadAllBytes($profilePath)
    Set-WezboxMuxStack $profilePath 0 $fixtureSource
    Assert ((Get-WezboxStackHash ([IO.File]::ReadAllBytes($profilePath))) -eq (Get-WezboxStackHash $before)) 'Disabled default does not rewrite profile'
    $signatureStatus = 'Valid'
    Assert-Throws { Set-WezboxMuxStack $profilePath 8 $fixtureSource } 'Signed input cannot stage or select a variant'
    $signatureStatus = 'NotSigned'
    Set-WezboxMuxStack $profilePath 8 $fixtureSource
    $enabled = Get-Content -LiteralPath $profilePath -Raw | ConvertFrom-Json -AsHashtable
    $variant = $enabled.weztermDirectory
    Assert ($variant -ne $original) 'Enable selects a separate runtime directory'
    Assert ($enabled.unrelated.preserved -eq 'yes' -and $enabled.port -eq 19879) 'Enable preserves unrelated profile fields'
    Assert ((Get-ChildItem -LiteralPath $variant -File).Count -eq 4) 'Variant includes all four sibling runtime files'
    Assert ((Get-WezboxStackHash ([IO.File]::ReadAllBytes("$original\wezterm-mux-server.exe"))) -eq $hashes['wezterm-mux-server.exe']) 'Shared source remains pristine'
    Assert ($signaturePaths[-1] -eq "$original\wezterm-mux-server.exe") 'Signature checked on original path before copy'
    $enabledHash = Get-WezboxStackHash ([IO.File]::ReadAllBytes($profilePath))
    Set-WezboxMuxStack $profilePath 8 $fixtureSource
    Assert ((Get-WezboxStackHash ([IO.File]::ReadAllBytes($profilePath))) -eq $enabledHash) 'Repeat enable verifies without rewriting profile'

    $otherProfile = Join-Path $stackRoot 'other.json'
    Save-WezboxJson $otherProfile @{ schema = 1; role = 'host'; weztermVersion = 'fixture'; weztermDirectory = $original }
    $otherHash = Get-WezboxStackHash ([IO.File]::ReadAllBytes($otherProfile))
    Assert ((Get-Content $otherProfile -Raw | ConvertFrom-Json).weztermDirectory -eq $original) 'Other host keeps original runtime'
    $locked = [IO.File]::Open("$profilePath.mux-stack.lock", 'Open', 'ReadWrite', 'None')
    try { Assert-Throws { Set-WezboxMuxStack $profilePath 0 $fixtureSource } 'Concurrent helper cannot acquire profile lock' }
    finally { $locked.Dispose() }

    [IO.File]::WriteAllText("$variant\unexpected.txt", 'extra')
    Assert-Throws { Set-WezboxMuxStack $profilePath 8 $fixtureSource } 'Reject extra files in immutable variant'
    Remove-Item -LiteralPath "$variant\unexpected.txt"
    [IO.File]::WriteAllText("$variant\conpty.dll", 'tampered')
    Assert-Throws { Set-WezboxMuxStack $profilePath 8 $fixtureSource } 'Refuse tampered existing variant'
    Assert (([IO.File]::ReadAllText("$variant\conpty.dll")) -eq 'tampered') 'Conflicting variant is not overwritten'
    [IO.File]::WriteAllBytes("$variant\conpty.dll", [IO.File]::ReadAllBytes("$original\conpty.dll"))
    $conflict = Get-Content $profilePath -Raw | ConvertFrom-Json -AsHashtable
    $conflict.weztermDirectory = $original
    Save-WezboxJson $profilePath $conflict
    Assert-Throws { Set-WezboxMuxStack $profilePath 0 $fixtureSource } 'Rollback refuses independently changed runtime selection'
    Save-WezboxJson $profilePath $enabled
    [IO.File]::WriteAllText("$original\conpty.dll", 'changed original')
    Assert-Throws { Set-WezboxMuxStack $profilePath 0 $fixtureSource } 'Rollback verifies original runtime integrity'
    [IO.File]::WriteAllBytes("$original\conpty.dll", [IO.File]::ReadAllBytes("$variant\conpty.dll"))
    Save-WezboxJson "$fixtureSource\dependencies.json" @{ wezterm = @{ version = 'future' } }
    Set-WezboxMuxStack $profilePath 0 $fixtureSource
    $restored = Get-Content $profilePath -Raw | ConvertFrom-Json -AsHashtable
    Assert ($restored.weztermDirectory -eq $original -and -not $restored.Contains('muxStackWorkaround')) 'Rollback restores original pointer and removes only owned metadata'
    Assert ($restored.unrelated.preserved -eq 'yes') 'Rollback preserves unrelated profile fields'
    Assert (Test-Path -LiteralPath $variant) 'Rollback never deletes a potentially running variant'
    Assert ((Get-WezboxStackHash ([IO.File]::ReadAllBytes($otherProfile))) -eq $otherHash) 'Other profiles remain byte-for-byte unchanged'

    Save-WezboxJson "$fixtureSource\dependencies.json" @{ wezterm = @{ version = 'fixture'; files = $hashes } }
    Set-WezboxMuxStack $profilePath 8 $fixtureSource
    Assert ((Get-Content $profilePath -Raw | ConvertFrom-Json).weztermDirectory -eq $variant) 'Re-enable reuses verified immutable artifact'
    Set-WezboxMuxStack $profilePath 0 $fixtureSource
    function Assert-WezboxStackUnsigned {
        param($Path)
        $edited = Get-Content $profilePath -Raw | ConvertFrom-Json -AsHashtable
        $edited.unrelated.preserved = 'concurrent edit'
        Save-WezboxJson $profilePath $edited
    }
    Assert-Throws { Set-WezboxMuxStack $profilePath 8 $fixtureSource } 'Detect profile edits made during preparation'
    $edited = Get-Content $profilePath -Raw | ConvertFrom-Json -AsHashtable
    Assert ($edited.unrelated.preserved -eq 'concurrent edit' -and $edited.weztermDirectory -eq $original) 'Profile conflict preserves external edit and original selection'
    [IO.File]::WriteAllText("$original\conpty.dll", 'bad source')
    Assert-Throws { Set-WezboxMuxStack $profilePath 8 $fixtureSource } 'Reject source checksum mismatch'
    $restored.role = 'laptop'
    Save-WezboxJson $profilePath $restored
    Assert-Throws { Set-WezboxMuxStack $profilePath 8 $fixtureSource } 'Reject laptop profile'

    $commands = (Get-Command Set-WezboxMuxStack).ScriptBlock.Ast.FindAll({
        param($node) $node -is [Management.Automation.Language.CommandAst]
    }, $true) | ForEach-Object { $_.GetCommandName() }
    Assert (@($commands | Where-Object { $_ -match '^(Start|Stop|Register|Unregister)-(Process|ScheduledTask)$|^Invoke-WebRequest$' }).Count -eq 0) 'Maintenance helper has no process, task or download operations'
}
