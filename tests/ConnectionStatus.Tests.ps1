# Presentation checks use no tunnel, remote shell, or existing GUI.
if (-not ('WezboxConnectionStatus' -as [type])) { Add-Type -Path "$source/lib/ClientEvents.cs" }
foreach ($state in @('WAITING', 'CONNECTING', 'RETRYING', 'READY', 'OFFLINE')) {
    foreach ($columns in @(0, 1, 2, 3, 10, 40, 80, 240, 1000, [int]::MaxValue)) {
        foreach ($rows in @(0, 1, 2, 3, 60)) {
            $frame = [WezboxConnectionStatus]::GetFrame("Work`e]title`a`n雪", $state.ToLowerInvariant(), $columns, $rows)
            Assert ($frame.Count -le [Math]::Max(0, $rows)) 'Banner never exceeds the viewport height'
            foreach ($line in $frame) {
                Assert ($line.Length -lt $columns -and $line.Length -le 240) 'Banner reserves the last column and bounds its width'
                Assert ($line -cnotmatch '[^\x20-\x7e]') 'Banner strips terminal controls and wide characters'
            }
        }
    }
    $frame = [WezboxConnectionStatus]::GetFrame('Work', $state, 100, 30)
    Assert ($frame[0].StartsWith("[$state] WezBox - Work")) 'Heading includes exactly the normalized state and profile'
    Assert ($frame.Count -eq 2) 'Normal view has one heading and one concise hint'
    Assert (($frame -join '') -notmatch '\d{2}:\d{2}|Exception|StackTrace') 'Banner has no timestamps or detailed errors'
}
Assert-Throws { [WezboxConnectionStatus]::GetFrame('Work', "READY`e", 80, 24) } 'Unknown display states cannot inject terminal controls'
$frame = [WezboxConnectionStatus]::GetFrame(('x' * 10000), 'READY', 1000, 24)
Assert ($frame[0].Length -le 240) 'Unbounded profile names cannot grow the display'

# Keep the renderer and OSC output serialized; redirected test processes stay silent.
$status = [WezboxConnectionStatus]::new('Work')
try {
    foreach ($state in @('connecting', 'retrying', 'ready', 'offline')) { $status.Set($state) }
    Assert-Throws { $status.Set('unknown') } 'Renderer rejects unknown states'
} finally { $status.Dispose(); $status.Dispose() }

$bridgeSource = [IO.File]::ReadAllText("$source/lib/ClientEvents.cs")
Assert ($bridgeSource.Contains('mode & ~4u')) 'Windows PTY input echo is disabled without changing line-input mode'
Assert ($bridgeSource.Contains('finally { restoreInput(); }')) 'Bridge restores original terminal input mode'
Assert ($bridgeSource.Contains('transport.Set("CONNECTING")')) 'Actual bridge updates pending exchanges through ownership-aware presentation'
Assert (-not $bridgeSource.Contains('status.Set("READY")')) 'Successful tunnel exchange alone never claims remote readiness'
