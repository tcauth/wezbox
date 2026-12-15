# Dot-source from the shared harness ($source/$scratch/Assert/Assert-Throws).
Import-Module "$source\lib\ClipboardImage.psm1" -Force -DisableNameChecking
$png = [Convert]::FromBase64String('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aGNcAAAAASUVORK5CYII=')
Assert-WezboxClipboardPng $png
Assert ((Get-WezboxClipboardSha256 $png) -ceq 'a7c5a8d5f489b3a66dfc28bed7b64becd265aec64d887d57aab2091bb570b3c7') 'Clipboard image SHA256 covers the exact bytes'
Assert-Throws { Assert-WezboxClipboardPng ([byte[]]::new(8388609)) } 'Clipboard image rejects more than 8 MiB'
Assert-Throws { Assert-WezboxClipboardPng ([byte[]]::new(56)) } 'Clipboard image rejects a truncated header'
$badPng = [byte[]]$png.Clone()
$badPng[0] = 0
Assert-Throws { Assert-WezboxClipboardPng $badPng } 'Clipboard image rejects non-PNG signatures'
$badPng = [byte[]]$png.Clone()
$badPng[16] = 127
Assert-Throws { Assert-WezboxClipboardPng $badPng } 'Clipboard image bounds dimensions and decoded pixels'
$badPng = [byte[]]$png.Clone()
$badPng[24] = 3
Assert-Throws { Assert-WezboxClipboardPng $badPng } 'Clipboard image rejects invalid IHDR bit depths'
$badPng = [byte[]]$png.Clone()
$badPng[-1] = 0
Assert-Throws { Assert-WezboxClipboardPng $badPng } 'Clipboard image requires IEND'

$testId = [guid]::NewGuid().ToString('N')
$safePath = "C:\Users\some user\AppData\Local\Wezbox\clipboard\$testId\clipboard.png"
$safeEncoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($safePath))
Assert ((ConvertFrom-WezboxImagePath $safeEncoded $testId) -ceq $safePath) 'Clipboard completion decodes a bounded absolute PNG destination'
foreach ($badPath in @("$safePath`nexit", "\\server\share\Wezbox\clipboard\$testId\clipboard.png",
        "C:\escape\..\Wezbox\clipboard\$testId\clipboard.png", $safePath.Replace($testId, ('b' * 32)),
        $safePath.Replace('clipboard.png', 'clipboard.txt'), $safePath.Replace('some user', 'some user:stream'))) {
    $badEncoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($badPath))
    Assert-Throws { ConvertFrom-WezboxImagePath $badEncoded $testId } 'Clipboard completion rejects unsafe, mismatched and non-PNG paths'
}
Assert-Throws { ConvertFrom-WezboxImagePath '***' $testId } 'Clipboard completion rejects invalid base64'
Assert-Throws { ConvertFrom-WezboxImagePath '/w==' $testId } 'Clipboard completion rejects invalid UTF8'

function Invoke-ClipboardReceiverTest {
    param([string]$Frames, [long]$Length = $png.Length, [string]$Hash = (Get-WezboxClipboardSha256 $png),
        [int]$Seconds = 3, [switch]$KeepInputOpen, [switch]$ExpectDone, [switch]$Encoded)
    $id = [guid]::NewGuid().ToString('N')
    $token = [guid]::NewGuid().ToString('N')
    $info = [Diagnostics.ProcessStartInfo]::new("$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe")
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $arguments = @('-NoLogo', '-NoProfile', '-NonInteractive')
    $receiver = [IO.File]::ReadAllText("$source\lib\Receive-ClipboardImage.ps1")
    # Isolate test storage without adding a production root override or changing
    # any real user's LocalApplicationData/Wezbox directory or permissions.
    $fixtureLocal = Join-Path $scratch 'clipboard-receiver-local'
    $literalRoot = "'" + $fixtureLocal.Replace("'", "''") + "'"
    $receiver = $receiver.Replace("[Environment]::GetFolderPath('LocalApplicationData')", $literalRoot)
    $command = "& {`n$receiver`n} -Token '$token' -UploadId '$id' -Length $Length -Sha256 '$Hash' -TimeoutSeconds $Seconds"
    $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    Assert ($encodedCommand.Length + 200 -lt 32760) 'Embedded receiver fits the Windows command line limit'
    $arguments += @('-EncodedCommand', $encodedCommand)
    foreach ($argument in $arguments) { $info.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($info)
    $destination = Join-Path $fixtureLocal "Wezbox\clipboard\$id"
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        $process.StandardInput.Write($Frames)
        $process.StandardInput.Flush()
        if (-not $KeepInputOpen) { $process.StandardInput.Close() }
        Assert ($process.WaitForExit(15000)) 'Receiver process respects a bounded lifetime'
        $output = $stdout.GetAwaiter().GetResult()
        $errors = $stderr.GetAwaiter().GetResult()
        Assert ([string]::IsNullOrWhiteSpace($errors)) 'Receiver does not expose raw exception or image data on stderr'
        if ($ExpectDone) {
            Assert ($output.Contains("WZI1:${token}:READY;")) 'Receiver suppresses input before READY'
            Assert ($output.Contains("WZI1:${token}:ACK:0;")) 'Receiver acknowledges a sequential batch'
            Assert ($output -cmatch ("WZI1:${token}:DONE:$Length`:$Hash`:([A-Za-z0-9+/=]+);")) 'Receiver returns only a length/hash-verified completion'
            $path = ConvertFrom-WezboxImagePath $Matches[1] $id
            Assert ([IO.File]::Exists($path)) 'Receiver creates the remote absolute PNG path'
            Assert ((Get-WezboxClipboardSha256 ([IO.File]::ReadAllBytes($path))) -ceq $Hash) 'Receiver persists identical bytes'
            $acl = Get-Acl -LiteralPath $destination
            Assert $acl.AreAccessRulesProtected 'Receiver directory disables inherited permissions'
            Assert ($acl.Access.Count -eq 3) 'Receiver directory permits only owner SYSTEM and Administrators'
        }
        else {
            Assert ($output.Contains("WZI1:${token}:ERROR:")) 'Receiver reports a bounded protocol failure'
            Assert (-not $output.Contains(':DONE:')) 'Receiver never returns a path after failure'
            Assert (-not (Test-Path -LiteralPath $destination)) 'Receiver failures leave no upload directory or partial PNG'
        }
        Assert (-not $output.Contains([Convert]::ToBase64String($png))) 'Receiver never echoes the image payload'
        return $output
    }
    finally {
        if (-not $process.HasExited) { $process.Kill($true); $process.WaitForExit(2000) | Out-Null }
        $process.Dispose()
        if (Test-Path -LiteralPath $destination) { Remove-Item -LiteralPath $destination -Recurse -Force }
    }
}

$frames = 'D:0:' + [Convert]::ToBase64String($png) + "`rB:0`rE`r"
Invoke-ClipboardReceiverTest $frames -ExpectDone -Encoded | Out-Null
Invoke-ClipboardReceiverTest "D:0:***`r" | Out-Null
Invoke-ClipboardReceiverTest ("D:1:" + [Convert]::ToBase64String($png) + "`r") | Out-Null
Invoke-ClipboardReceiverTest $frames -Hash ('0' * 64) | Out-Null
Invoke-ClipboardReceiverTest $frames -Length 8388609 | Out-Null
Invoke-ClipboardReceiverTest "B:0`r" | Out-Null
Invoke-ClipboardReceiverTest "E`r" | Out-Null
Invoke-ClipboardReceiverTest (('A' * 2081) + "`r") | Out-Null
$timeoutOutput = Invoke-ClipboardReceiverTest '' -Seconds 2 -KeepInputOpen
Assert ($timeoutOutput.Contains(':ERROR:TIMEOUT;')) 'Receiver times out even with a stalled open stdin'

# Exercise the real client state machine without a GUI. Its only send-text
# targets must be the owned receiver, and its payload must be stdin, never argv.
$module = Get-Module ClipboardImage
& $module {
    $script:SavedClipboardCli = ${function:Invoke-WezboxImageCli}
    $script:ClipboardCalls = [Collections.Generic.List[object]]::new()
    $script:ClipboardSpawnFails = $false
    $script:ClipboardMarker = 'READY'
    function script:Invoke-WezboxImageCli {
        param([string]$Wezterm, [string]$Config, [string[]]$Arguments, [string]$InputText, [int]$TimeoutMilliseconds)
        $script:ClipboardCalls.Add(@{ Arguments = $Arguments; InputText = $InputText })
        switch ($Arguments[0]) {
            'list' { return '[{"pane_id":7,"window_id":1}]' }
            'spawn' {
                if ($script:ClipboardSpawnFails) { throw 'Synthetic spawn failure.' }
                $command = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($Arguments[-1]))
                $null = $command -cmatch "\} -Token '([a-f0-9]{32})' -UploadId '([a-f0-9]{32})' -Length ([0-9]+) -Sha256 '([a-f0-9]{64})'"
                $script:ClipboardToken = $Matches[1]
                $script:ClipboardId = $Matches[2]
                $script:ClipboardLength = $Matches[3]
                $script:ClipboardHash = $Matches[4]
                return '9'
            }
            'get-text' {
                if ($script:ClipboardMarker -eq 'DONE') {
                    $path = "C:\Users\fixture\AppData\Local\Wezbox\clipboard\$script:ClipboardId\clipboard.png"
                    $encodedPath = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($path))
                    $text = "WZI1:$script:ClipboardToken`:DONE:$script:ClipboardLength`:$script:ClipboardHash`:${encodedPath};"
                    # Physical terminal wrapping can bisect both marker and path.
                    return [regex]::Replace($text, '.{19}', '$0' + "`r`n")
                }
                return "WZI1:$script:ClipboardToken`:$script:ClipboardMarker;"
            }
            'send-text' {
                if ($InputText -ceq "E`r") { $script:ClipboardMarker = 'DONE' }
                elseif ($InputText -cmatch 'B:([0-9]+)\r$') { $script:ClipboardMarker = 'ACK:' + $Matches[1] }
                return ''
            }
            'kill-pane' { return '' }
            default { throw 'Unexpected CLI operation.' }
        }
    }
}
$oldSocket = $env:WEZTERM_UNIX_SOCKET
try {
    $env:WEZTERM_UNIX_SOCKET = 'fixture-existing-socket'
    $uploaded = Invoke-WezboxImageUpload -Wezterm 'fixture.exe' -Config "$scratch\fixture.lua" -Domain Work -PaneId 7 -Bytes $png
    Assert ($uploaded -match '\\clipboard\\[a-f0-9]{32}\\clipboard.png$') 'Client handles physically wrapped completion and returns the PNG path'
    $calls = & $module { $script:ClipboardCalls.ToArray() }
    $sends = @($calls | Where-Object { $_.Arguments[0] -eq 'send-text' })
    Assert ($sends.Count -eq 2) 'Client batches image input then sends a separate completion frame'
    foreach ($call in $sends) {
        Assert ($call.Arguments[2] -eq '9' -and $call.Arguments[-1] -eq '--no-paste') 'Client sends only to its temporary pane with --no-paste'
        Assert ($call.Arguments -notcontains [Convert]::ToBase64String($png)) 'Client keeps image data out of CLI arguments'
    }
    Assert ($calls[-1].Arguments[0] -eq 'kill-pane' -and $calls[-1].Arguments[-1] -eq '9') 'Client always kills its owned receiver pane'
    # Header/trailer sanity permits this synthetic payload; it is not decoded.
    $manyBytes = [byte[]]::new(100000)
    [Array]::Copy($png, 0, $manyBytes, 0, 33)
    [Array]::Copy($png, $png.Length - 12, $manyBytes, $manyBytes.Length - 12, 12)
    & $module { $script:ClipboardCalls.Clear(); $script:ClipboardMarker = 'READY' }
    Invoke-WezboxImageUpload -Wezterm fixture.exe -Config fixture.lua -Domain Work -PaneId 7 -Bytes $manyBytes | Out-Null
    $batchCalls = & $module { $script:ClipboardCalls.ToArray() }
    $batchSends = @($batchCalls | Where-Object { $_.Arguments[0] -eq 'send-text' -and $_.InputText -cne "E`r" })
    Assert ($batchSends.Count -eq 3) 'Client uses batches of 32 small frames rather than one CLI process per line'
    $nextSequence = 0
    for ($batchIndex = 0; $batchIndex -lt $batchSends.Count; $batchIndex++) {
        $dataLines = @($batchSends[$batchIndex].InputText.Split("`r") | Where-Object { $_.StartsWith('D:') })
        Assert ($dataLines.Count -le 32 -and $batchSends[$batchIndex].InputText.EndsWith("B:${batchIndex}`r")) 'Each bounded batch has a sequential acknowledgment barrier'
        foreach ($dataLine in $dataLines) {
            $parts = $dataLine.Split(':')
            Assert ([int]$parts[1] -eq $nextSequence -and $parts[2].Length -le 2048) 'Data frames have global sequence numbers and remain below console line limits'
            $nextSequence++
        }
    }
    & $module { $script:ClipboardSpawnFails = $true; $script:ClipboardCalls.Clear() }
    Assert-Throws { Invoke-WezboxImageUpload -Wezterm fixture.exe -Config fixture.lua -Domain Work -PaneId 7 -Bytes $png } 'Client surfaces spawn failure without typing into another pane'
    $failedCalls = & $module { $script:ClipboardCalls.ToArray() }
    Assert (@($failedCalls | Where-Object { $_.Arguments[0] -in @('send-text', 'kill-pane') }).Count -eq 0) 'Failed spawn cannot send or kill the original pane'
}
finally {
    $env:WEZTERM_UNIX_SOCKET = $oldSocket
    & $module { ${function:Invoke-WezboxImageCli} = $script:SavedClipboardCli }
}
