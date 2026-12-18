[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { Write-Host 'SKIP: ExecRunner requires Windows'; exit 0 }
$source = Split-Path $PSScriptRoot -Parent
$shell = (Get-Process -Id $PID).Path
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('wezbox-exec-' + [guid]::NewGuid().ToString('N'))
$localData = Join-Path $scratch 'local-data'
$script:checks = 0
$script:runners = [Collections.Generic.List[Diagnostics.Process]]::new()
$runnerText = [IO.File]::ReadAllText((Join-Path $source 'lib/ExecRunner.ps1'))

function Assert {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:checks++
}
function New-Request {
    param([string]$Code, [int]$Limit = 65536, [int]$Timeout = 10)
    return @{
        version = 1; id = [guid]::NewGuid().ToString('N'); operation = 'run'; file = $shell
        args = @('-NoLogo', '-NoProfile', '-NonInteractive', '-Command', $Code)
        timeoutSeconds = $Timeout; maxOutputBytes = $Limit
    }
}
function Get-ReceiptRoot {
    param([string]$Id)
    return Join-Path $localData "Wezbox/exec-receipts/$Id"
}
function Start-Runner {
    param($Request)
    # Exercise the real remote contract: request plus payload in a Deflate-compressed
    # EncodedCommand, not dot sourcing helper functions in the test runspace.
    $request64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Request | ConvertTo-Json -Compress -Depth 16)))
    $payload = '$script:WezboxExecRequest = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(''' + $request64 + ''')) | ConvertFrom-Json' + "`n" + $runnerText
    $memory = [IO.MemoryStream]::new()
    $zip = [IO.Compression.DeflateStream]::new($memory, [IO.Compression.CompressionLevel]::Optimal, $true)
    $bytes = [Text.Encoding]::UTF8.GetBytes($payload)
    $zip.Write($bytes, 0, $bytes.Length); $zip.Dispose()
    $compressed = [Convert]::ToBase64String($memory.ToArray()); $memory.Dispose()
    $command = '$m=[IO.MemoryStream]::new([Convert]::FromBase64String(''' + $compressed + '''));$z=[IO.Compression.DeflateStream]::new($m,[IO.Compression.CompressionMode]::Decompress);$r=[IO.StreamReader]::new($z);& ([scriptblock]::Create($r.ReadToEnd()))'
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    Assert ($encoded.Length -lt 32000) 'Compressed remote payload fits a Windows command line'
    $info = [Diagnostics.ProcessStartInfo]::new($shell)
    $info.UseShellExecute = $false; $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true; $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true
    $info.Environment['LOCALAPPDATA'] = $localData
    foreach ($arg in @('-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded)) { $info.ArgumentList.Add($arg) }
    $process = [Diagnostics.Process]::Start($info)
    $script:runners.Add($process)
    return @{ process = $process; errors = $process.StandardError.ReadToEndAsync(); id = $Request.id.ToLowerInvariant(); request = $Request }
}
function Read-Line {
    param($Runner, [int]$Milliseconds = 20000)
    $read = $Runner.process.StandardOutput.ReadLineAsync()
    if (-not $read.Wait($Milliseconds)) { throw 'Timed out waiting for runner protocol output.' }
    $line = $read.GetAwaiter().GetResult()
    if ($null -eq $line) { throw "Runner ended before protocol completion: $($Runner.errors.GetAwaiter().GetResult())" }
    return $line
}
function Read-Page {
    param($Runner)
    $header = Read-Line $Runner
    if ($header.StartsWith("`e]2;")) {
        $expectedTitle = 'Wezbox exec ' + $Runner.id
        if ($Runner.request.ContainsKey('transportNonce')) { $expectedTitle += ' ' + $Runner.request.transportNonce.ToLowerInvariant() }
        Assert ($header.StartsWith("`e]2;$expectedTitle`a")) 'Runner sets a validated ownership title'
        $header = $header.Substring($header.IndexOf([char]7) + 1)
    }
    Assert ($header.StartsWith("`e[2J`e[H")) 'Each page clears the previous frame'
    $header = $header.Substring(7)
    Assert ($header -cmatch '^WBX1 ([0-9a-f]{32}) ([0-9]+) ([0-9]+)$') 'Frame header is ASCII and unambiguous'
    $id = $Matches[1]; $sequence = [int]$Matches[2]; $count = [int]$Matches[3]
    Assert ($id -ceq $Runner.id -and $count -gt 0) 'Frame belongs to requested id'
    $hashLine = Read-Line $Runner
    Assert ($hashLine -cmatch '^SHA256 [0-9a-f]{64}$') 'Frame carries a SHA256 digest'
    $hash = $hashLine.Substring(7)
    $encoded = [Text.StringBuilder]::new()
    while (($line = Read-Line $Runner) -cne 'WBX1-END') {
        Assert ($line.Length -le 64 -and $line -cmatch '^[A-Za-z0-9+/]+={0,2}$') 'Only wrapped base64 reaches the terminal'
        [void]$encoded.Append($line)
    }
    $bytes = [Convert]::FromBase64String($encoded.ToString())
    Assert ($bytes.Length -gt 0 -and $bytes.Length -le 8192) 'Decoded page respects the wire limit'
    Assert ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant() -ceq $hash) 'Frame digest matches its decoded raw bytes'
    return @{ bytes = $bytes; sequence = $sequence; count = $count }
}
function Send-Ack {
    param($Runner, [int]$Sequence)
    if ($Runner.ContainsKey('ackEnding')) {
        $Runner.process.StandardInput.Write("WBX1-ACK:$($Runner.id):$Sequence" + $Runner.ackEnding)
    }
    else { $Runner.process.StandardInput.WriteLine("WBX1-ACK:$($Runner.id):$Sequence") }
    $Runner.process.StandardInput.Flush()
}
function Complete-Runner {
    param($Runner, $FirstPage, [switch]$DuplicateAck)
    $all = [IO.MemoryStream]::new()
    try {
        $page = $FirstPage
        if (-not $page) { $page = Read-Page $Runner }
        $count = $page.count
        for ($sequence = 0; $sequence -lt $count; $sequence++) {
            Assert ($page.sequence -eq $sequence -and $page.count -eq $count) 'Pages are complete and ordered'
            $all.Write($page.bytes, 0, $page.bytes.Length)
            if ($DuplicateAck -and $sequence -gt 0) { Send-Ack $Runner ($sequence - 1) }
            Send-Ack $Runner $sequence
            if ($sequence + 1 -lt $count) { $page = Read-Page $Runner }
        }
        Assert ($Runner.process.WaitForExit(10000)) 'Final ACK exits runner promptly'
        Assert ($Runner.process.ExitCode -eq 0) 'Normal delivery has zero transport exit code'
        Assert ($Runner.errors.GetAwaiter().GetResult() -ceq '') 'Runner does not leak PowerShell diagnostics to stderr'
        Assert ($Runner.process.StandardOutput.ReadToEnd() -ceq '') 'No child bytes or diagnostics escape the protocol'
        return [Text.Encoding]::UTF8.GetString($all.ToArray()) | ConvertFrom-Json
    }
    finally { $all.Dispose() }
}
function Invoke-Runner {
    param($Request)
    return Complete-Runner (Start-Runner $Request)
}
function Quote-Literal {
    param([string]$Text)
    return "'" + $Text.Replace("'", "''") + "'"
}
function Wait-File {
    param([string]$Path)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while (-not [IO.File]::Exists($Path) -and $clock.ElapsedMilliseconds -lt 20000) { Start-Sleep -Milliseconds 50 }
    Assert ([IO.File]::Exists($Path)) 'Owned fixture publishes its process identity'
}
function Read-ChildIdentity {
    param([string]$Path)
    Wait-File $Path
    return [IO.File]::ReadAllText($Path) | ConvertFrom-Json
}
function Assert-ChildGone {
    param($Identity, [string]$Message)
    $same = $false
    for ($i = 0; $i -lt 60; $i++) {
        $process = Get-Process -Id $Identity.pid -ErrorAction SilentlyContinue
        if (-not $process) { $same = $false; break }
        try { $same = -not $process.HasExited -and $process.StartTime.ToUniversalTime().Ticks -eq $Identity.started }
        finally { $process.Dispose() }
        if (-not $same) { break }
        Start-Sleep -Milliseconds 50
    }
    Assert (-not $same) $Message
}

try {
    [IO.Directory]::CreateDirectory($localData) | Out-Null
    $errors = $null
    [Management.Automation.Language.Parser]::ParseFile((Join-Path $source 'lib/ExecRunner.ps1'), [ref]$null, [ref]$errors) | Out-Null
    Assert ($errors.Count -eq 0) 'Self-contained runner parses'

    $raw = New-Request @'
$o=[Console]::OpenStandardOutput();$e=[Console]::OpenStandardError()
$o.Write([byte[]](0,255,254,27,91,50,74,13,10,128,65));$o.Flush()
$e.Write([byte[]](255,0,10,27,93,50,59,101,118,105,108,7));$e.Flush()
if ([Console]::OpenStandardInput().ReadByte() -ne -1) { exit 99 }
exit 23
'@
    $raw.transportNonce = [guid]::NewGuid().ToString('N')
    $result = Invoke-Runner $raw
    Assert ($result.state -ceq 'completed' -and $result.exitCode -eq 23) 'Nonzero native exit is completed, not an infrastructure failure'
    Assert ($result.stdout -ceq [Convert]::ToBase64String([byte[]](0,255,254,27,91,50,74,13,10,128,65))) 'stdout preserves NUL, non-UTF8, ESC, CR and LF bytes exactly'
    Assert ($result.stderr -ceq [Convert]::ToBase64String([byte[]](255,0,10,27,93,50,59,101,118,105,108,7))) 'stderr remains a separate raw byte stream'
    Assert ($result.stdoutBytes -eq 11 -and $result.stderrBytes -eq 12 -and -not $result.outputTruncated) 'Byte metadata describes unmodified native output'
    Assert ($null -ne $result.startedAt -and $null -ne $result.finishedAt -and $result.durationMs -ge 0) 'Execution metadata uses durable timestamps and duration'
    $root = Get-ReceiptRoot $raw.id
    Assert ([IO.File]::Exists((Join-Path $root 'owner.lock')) -and [IO.File]::Exists((Join-Path $root 'result.json'))) 'Permanent owner lock and atomic final receipt persist'
    Assert (-not [IO.File]::Exists((Join-Path $root 'result.new'))) 'Successful atomic receipt publication leaves no temporary file'
    $status = Invoke-Runner @{ version = 1; id = $raw.id; operation = 'status' }
    Assert (($status | ConvertTo-Json -Compress) -ceq ($result | ConvertTo-Json -Compress)) 'Status returns the exact durable execution result'

    $cwd = Join-Path $scratch "working directory's Unicode-λ"
    [IO.Directory]::CreateDirectory($cwd) | Out-Null
    $argvScript = Join-Path $scratch 'argv.ps1'
    [IO.File]::WriteAllText($argvScript, '[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false);[Console]::Out.Write((@{args=@($args);cwd=[Environment]::CurrentDirectory}|ConvertTo-Json -Compress))')
    $arguments = @('', 'a b', '"quoted"', 'a\b\', "apostrophe's", '; $HOME & | > <', 'λαμβδα', 'line1' + "`n" + 'line2')
    $literal = New-Request ''
    $literal.file = 'pwsh.exe' # Native PATH resolution, not PowerShell command discovery.
    $literal.args = @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $argvScript) + $arguments
    $literal.cwd = $cwd
    $result = Invoke-Runner $literal
    Assert ($result.state -ceq 'completed' -and $result.exitCode -eq 0) 'Resolve native executable names through PATH'
    $echoed = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($result.stdout)) | ConvertFrom-Json
    Assert ($echoed.cwd -ceq $cwd) "Set the exact requested native working directory: expected '$cwd', actual '$($echoed.cwd)'"
    Assert ($echoed.args.Count -eq $arguments.Count) 'ArgumentList preserves empty arguments'
    for ($i = 0; $i -lt $arguments.Count; $i++) { Assert ($echoed.args[$i] -ceq $arguments[$i]) "ArgumentList preserves literal argument $i" }
    $inherited = New-Request '[Console]::Out.Write([Environment]::CurrentDirectory)'
    $inherited.cwd = ''
    Assert ((Invoke-Runner $inherited).state -ceq 'completed') 'Empty cwd means inherited mux working directory'

    $large = New-Request '$b=[byte[]]::new(24000);for($i=0;$i -lt $b.Length;$i++){$b[$i]=[byte]($i%256)};[Console]::OpenStandardOutput().Write($b)' 65536
    $runner = Start-Runner $large
    $page = Read-Page $runner
    Assert ($page.count -gt 1) 'Large raw output uses multiple pages'
    Start-Sleep -Milliseconds 200
    Assert (-not $runner.process.HasExited) 'First page remains pinned until ACK'
    $result = Complete-Runner $runner $page -DuplicateAck
    $expected = [byte[]]::new(24000)
    for ($i = 0; $i -lt $expected.Length; $i++) { $expected[$i] = [byte]($i % 256) }
    Assert ($result.stdout -ceq [Convert]::ToBase64String($expected)) 'Multipart assembly preserves output across stale duplicate ACKs'
    $crOnly = Start-Runner (New-Request '[Console]::OpenStandardOutput().Write([byte[]]::new(7000))')
    $crOnly.ackEnding = "`r"
    Assert ((Complete-Runner $crOnly).stdoutBytes -eq 7000) 'CR-only terminal ACKs advance every page including the final frame'
    $longAck = Start-Runner (New-Request 'exit 0')
    $page = Read-Page $longAck
    $longAck.process.StandardInput.WriteLine('x' * 8192); $longAck.process.StandardInput.Flush()
    Assert ((Complete-Runner $longAck $page).state -ceq 'completed') 'Oversized unrelated ACK lines are discarded with bounded storage'

    $exact = New-Request '$b=[byte[]]::new(1024);[Console]::OpenStandardOutput().Write($b)' 1024
    $result = Invoke-Runner $exact
    Assert ($result.state -ceq 'completed' -and $result.stdoutBytes -eq 1024 -and -not $result.outputTruncated) 'Exactly the combined byte limit is not overflow'
    $pluses = New-Request '$b=[byte[]]::new(12000);for($i=0;$i -lt $b.Length;$i+=3){$b[$i]=251;$b[$i+1]=239;$b[$i+2]=190};[Console]::OpenStandardOutput().Write($b)' 16384
    $result = Invoke-Runner $pluses
    $receiptJson = [IO.File]::ReadAllText((Join-Path (Get-ReceiptRoot $pluses.id) 'result.json'))
    $escapedPlusUpper = [string][char]92 + 'u002B'; $escapedPlusLower = [string][char]92 + 'u002b'
    Assert ($result.stdout.StartsWith('++++') -and $receiptJson.Contains('++++') -and -not $receiptJson.Contains($escapedPlusUpper) -and -not $receiptJson.Contains($escapedPlusLower)) 'Base64 plus characters are not inflated by JSON HTML escaping'
    Assert ($receiptJson.Length -lt 17000) 'Worst-case base64 alphabet stays within predictable receipt and framing bounds'
    Assert ((Invoke-Runner @{ version = 1; id = $pluses.id; operation = 'status' }).stdout -ceq $result.stdout) 'Plus-heavy output remains recoverable from the durable receipt'
    $flood = New-Request '$b=[byte[]]::new(8192);$o=[Console]::OpenStandardOutput();$e=[Console]::OpenStandardError();while($true){$o.Write($b);$o.Flush();$e.Write($b);$e.Flush()}' 1024
    $result = Invoke-Runner $flood
    Assert ($result.state -ceq 'outputLimit' -and $null -eq $result.exitCode -and $result.outputTruncated) 'Overflow terminates child and returns a distinct bounded result'
    Assert ($result.stdoutBytes + $result.stderrBytes -eq 1024) 'stdout and stderr share one strict byte budget'
    $mixed = New-Request '$b=[byte[]]::new(700);$o=[Console]::OpenStandardOutput();$e=[Console]::OpenStandardError();$o.Write($b);$o.Flush();$e.Write($b);$e.Flush()' 1024
    $result = Invoke-Runner $mixed
    Assert ($result.state -ceq 'outputLimit' -and $result.stdoutBytes + $result.stderrBytes -eq 1024) 'Combined cap applies even when each stream separately fits'

    # Concurrent producers exceed pipe-buffer sizes without synchronous read deadlock.
    $parallel = New-Request @'
Add-Type -TypeDefinition 'using System;using System.Threading.Tasks;public static class Flood{public static void Go(){var a=Task.Run(()=>{var s=Console.OpenStandardOutput();var b=new byte[200000];Array.Fill<byte>(b,65);s.Write(b);});var c=Task.Run(()=>{var s=Console.OpenStandardError();var b=new byte[200000];Array.Fill<byte>(b,66);s.Write(b);});Task.WaitAll(a,c);}}'
[Flood]::Go()
'@ 500000 15
    $result = Invoke-Runner $parallel
    Assert ($result.state -ceq 'completed' -and $result.stdoutBytes -eq 200000 -and $result.stderrBytes -eq 200000) 'Concurrent bounded binary reads avoid stdout/stderr pipe deadlock'

    $counter = Join-Path $scratch 'execute-once.txt'
    $once = New-Request ('[IO.File]::AppendAllText(' + (Quote-Literal $counter) + ',"once`n");[Console]::Out.Write("done")')
    $first = Invoke-Runner $once
    $once.transportNonce = [guid]::NewGuid().ToString('N')
    $second = Invoke-Runner $once
    Assert ($second.state -ceq 'completed' -and [IO.File]::ReadAllLines($counter).Count -eq 1) 'Duplicate request id returns receipt and never executes twice'
    $changed = $once.Clone(); $changed.args = @('-NoProfile', '-Command', 'exit 77')
    $result = Invoke-Runner $changed
    Assert ($result.state -ceq 'failed' -and $result.message.Contains('different command')) 'Duplicate id with different command is rejected explicitly'
    Assert ([IO.File]::ReadAllLines($counter).Count -eq 1) 'Conflicting duplicate leaves original execution untouched'
    Assert ((Invoke-Runner @{ version = 1; id = $once.id; operation = 'status' }).stdout -ceq $first.stdout) 'Conflicting duplicate does not replace the original receipt'
    foreach ($field in @('file', 'cwd', 'timeoutSeconds', 'maxOutputBytes')) {
        $changed = $once.Clone()
        switch ($field) {
            file { $changed.file = 'pwsh.exe' }
            cwd { $changed.cwd = $scratch }
            timeoutSeconds { $changed.timeoutSeconds++ }
            maxOutputBytes { $changed.maxOutputBytes++ }
        }
        $result = Invoke-Runner $changed
        Assert ($result.state -ceq 'failed' -and $result.message.Contains('different command')) "Receipt binds command field $field"
    }

    $identityPath = Join-Path $scratch 'grandchild.json'
    $grandchild = Join-Path $scratch 'grandchild.ps1'
    [IO.File]::WriteAllText($grandchild, '[IO.File]::WriteAllText(' + (Quote-Literal $identityPath) + ',((@{pid=$PID;started=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks})|ConvertTo-Json -Compress));Start-Sleep 120')
    $spawn = '$i=[Diagnostics.ProcessStartInfo]::new(' + (Quote-Literal $shell) + ');$i.UseShellExecute=$false;foreach($a in @(''-NoProfile'',''-File'',' + (Quote-Literal $grandchild) + ')){$i.ArgumentList.Add($a)};[Diagnostics.Process]::Start($i)|Out-Null;'
    $timed = New-Request ($spawn + 'Start-Sleep 120') 65536 3
    $runner = Start-Runner $timed
    $identity = Read-ChildIdentity $identityPath
    $result = Complete-Runner $runner
    Assert ($result.state -ceq 'timedOut' -and $null -eq $result.exitCode) 'Timeout has a distinct state and nullable exit code'
    Assert-ChildGone $identity 'Timeout kills inherited grandchildren, not only direct child'

    Remove-Item -LiteralPath $identityPath
    $orphan = New-Request ($spawn + 'while(-not [IO.File]::Exists(' + (Quote-Literal $identityPath) + ')){Start-Sleep -Milliseconds 20};exit 0') 65536 3
    $result = Invoke-Runner $orphan
    $identity = Read-ChildIdentity $identityPath
    Assert ($result.state -ceq 'timedOut') 'Deadline includes descendants retaining redirected output handles'
    Assert-ChildGone $identity 'Exited root cannot orphan a pipe-holding descendant'

    Remove-Item -LiteralPath $identityPath
    $abandoned = New-Request ($spawn + 'Start-Sleep 120')
    $runner = Start-Runner $abandoned
    $identity = Read-ChildIdentity $identityPath
    $status = Invoke-Runner @{ version = 1; id = $abandoned.id; operation = 'status' }
    Assert ($status.state -ceq 'running') 'Status observes the live owner without executing a command'
    $duplicate = Invoke-Runner $abandoned
    Assert ($duplicate.state -ceq 'running') 'Concurrent duplicate never replays a running command'
    $runner.process.Kill(); Assert ($runner.process.WaitForExit(5000)) 'Owned runner can be terminated externally'
    Assert-ChildGone $identity 'Killing runner closes inherited Windows job and kills descendants'
    $status = Invoke-Runner @{ version = 1; id = $abandoned.id; operation = 'status' }
    Assert ($status.state -ceq 'unknown') 'Dead owner without final receipt remains unknown'
    Assert ((Invoke-Runner $abandoned).state -ceq 'unknown') 'Stale receipt is never permission to replay'

    $missing = [guid]::NewGuid().ToString('N')
    $result = Invoke-Runner @{ version = 1; id = $missing; operation = 'status'; file = $shell; args = @('-Command', 'throw "must not run"') }
    Assert ($result.state -ceq 'unknown' -and -not [IO.Directory]::Exists((Get-ReceiptRoot $missing))) 'Absent status reads do not create receipts or execute supplied commands'
    $broken = New-Request ''
    $broken.file = Join-Path $scratch 'not-installed.exe'
    $result = Invoke-Runner $broken
    Assert ($result.state -ceq 'failed' -and $null -eq $result.exitCode) 'Launch failures return structured nullable results'
    Assert (-not $result.message.Contains($scratch)) 'Failure message does not expose host paths or command details'
    Assert ([IO.File]::Exists((Join-Path (Get-ReceiptRoot $broken.id) 'result.json'))) 'Launch failures are also durable'

    foreach ($change in @(
        @{ timeoutSeconds = 0 }, @{ timeoutSeconds = 86401 }, @{ maxOutputBytes = 1023 }, @{ maxOutputBytes = 16777217 },
        @{ args = @('ok', $null) }, @{ cwd = 'relative\path' }, @{ file = "bad`0file" }, @{ version = 2 }, @{ operation = 'delete' },
        @{ timeoutSeconds = '1' }, @{ maxOutputBytes = 1.5 }, @{ cwd = 42 }, @{ transportNonce = "unsafe`e]2;title" }
    )) {
        $invalid = New-Request 'exit 0'
        foreach ($key in $change.Keys) { $invalid[$key] = $change[$key] }
        $result = Invoke-Runner $invalid
        Assert ($result.state -ceq 'failed' -and $null -eq $result.exitCode) 'Invalid requests produce safe structured failure'
        Assert (-not [IO.File]::Exists((Join-Path (Get-ReceiptRoot $invalid.id) 'owner.lock'))) 'Invalid command never acquires an executable owner receipt'
    }
    $invalid = New-Request 'exit 0'; $invalid.id = '../escape'
    $runner = Start-Runner $invalid; $runner.id = '0' * 32
    Assert ((Complete-Runner $runner).state -ceq 'failed') 'Invalid receipt id cannot traverse outside receipt root'

    $tampered = Join-Path (Get-ReceiptRoot $raw.id) 'result.json'
    [IO.File]::WriteAllText($tampered, '{not json')
    Assert ((Invoke-Runner @{ version = 1; id = $raw.id; operation = 'status' }).state -ceq 'unknown') 'Corrupt final receipts are reported unknown, never replayed'
    $linkedId = [guid]::NewGuid().ToString('N')
    $target = Join-Path $scratch 'unrelated-target'
    [IO.Directory]::CreateDirectory($target) | Out-Null
    $linkedPath = Get-ReceiptRoot $linkedId
    New-Item -ItemType Junction -Path $linkedPath -Target $target | Out-Null
    try {
        $linked = New-Request 'exit 0'; $linked.id = $linkedId
        Assert ((Invoke-Runner $linked).state -ceq 'unknown') 'Receipt directories reject Windows reparse points'
        Assert (@([IO.Directory]::EnumerateFileSystemEntries($target)).Count -eq 0) 'Reparse rejection does not modify the target'
    }
    finally { [IO.Directory]::Delete($linkedPath) }

    # End-of-input and missing ACK are transport failures, never lost execution
    # receipts. This intentionally exercises the actual 30-second ACK deadline.
    $noAck = New-Request '[Console]::Out.Write("persisted")'
    $runner = Start-Runner $noAck; $page = Read-Page $runner
    Assert ([IO.File]::Exists((Join-Path (Get-ReceiptRoot $noAck.id) 'result.json'))) 'Final receipt is durable before first protocol page'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Assert ($runner.process.WaitForExit(35000)) 'A peer that never ACKs cannot hold the runner indefinitely'
    Assert ($runner.process.ExitCode -eq 2 -and $clock.Elapsed.TotalSeconds -ge 27) 'ACK wait has the documented bounded transport failure'
    Assert ($runner.errors.GetAwaiter().GetResult() -ceq '') 'ACK timeout does not leak diagnostics'
    Assert ((Invoke-Runner @{ version = 1; id = $noAck.id; operation = 'status' }).state -ceq 'completed') 'A fresh status invocation recovers after delivery timeout'

    # Do not drain even the first page: synchronous console/pipe backpressure
    # must be covered by the same watchdog, not just the subsequent ACK read.
    $blocked = New-Request '[Console]::OpenStandardOutput().Write([byte[]]::new(65536))' -Limit 65536
    $blockedRunner = Start-Runner $blocked
    $clock = [Diagnostics.Stopwatch]::StartNew()
    Assert ($blockedRunner.process.WaitForExit(40000)) 'A non-draining output peer cannot hold the runner indefinitely'
    Assert ($blockedRunner.process.ExitCode -eq 2 -and $clock.Elapsed.TotalSeconds -ge 27) 'Output backpressure has a bounded transport deadline'
    Assert ((Invoke-Runner @{ version = 1; id = $blocked.id; operation = 'status' }).state -ceq 'completed') 'A fresh status recovers the durable result after output backpressure'

    $closed = Start-Runner (New-Request 'exit 0'); $page = Read-Page $closed
    $closed.process.StandardInput.Close()
    Assert ($closed.process.WaitForExit(5000) -and $closed.process.ExitCode -eq 2) 'Closed transport stdin terminates delivery promptly'
    Write-Host "PASS: $script:checks exec runner checks"
}
finally {
    foreach ($process in $script:runners) {
        try {
            if (-not $process.HasExited) { $process.Kill() }
            if (-not $process.WaitForExit(5000)) { throw 'Owned runner failed to exit during cleanup.' }
        }
        finally { $process.Dispose() }
    }
    for ($attempt = 0; [IO.Directory]::Exists($scratch); $attempt++) {
        try { Remove-Item -LiteralPath $scratch -Recurse -Force; break }
        catch { if ($attempt -ge 30) { throw }; Start-Sleep -Milliseconds 100 }
    }
}
exit 0
