[CmdletBinding()]
param([switch]$CompilationOnly)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
$jobSource = Join-Path $source 'lib/ProcessJob.cs'
$watchdog = Join-Path $source 'lib/MacWatchdog.ps1'
$script:macChecks = 0

function Assert-MacProcess {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "FAIL: $Message" }
    $script:macChecks++
}

function Assert-MacException {
    param([scriptblock]$Action, [type]$Expected, [string]$Message)
    try { & $Action | Out-Null }
    catch {
        $errorValue = $_.Exception
        while ($null -ne $errorValue) {
            if ($Expected.IsInstanceOfType($errorValue)) {
                Assert-MacProcess $true $Message
                return
            }
            $errorValue = $errorValue.InnerException
        }
        throw
    }
    throw "FAIL: $Message (did not throw)"
}

if (-not ('WezboxProcessJob' -as [type])) { Add-Type -Path $jobSource }
$self = [Diagnostics.Process]::GetCurrentProcess()
try {
    $selfStarted = $self.StartTime.ToUniversalTime().Ticks
    Assert-MacProcess ([WezboxProcessJob]::IsSameProcess($self.Id, $selfStarted)) 'Fresh identity matches the current process'
    Assert-MacProcess (-not [WezboxProcessJob]::IsSameProcess($self.Id, $selfStarted + 1)) 'Wrong creation identity is rejected'
    Assert-MacProcess (-not [WezboxProcessJob]::IsSameProcess(0, $selfStarted)) 'PID zero is not a process identity'
    Assert-MacProcess (-not [WezboxProcessJob]::IsSameProcess(-1, $selfStarted)) 'Negative PIDs are rejected'
    Assert-MacProcess (-not [WezboxProcessJob]::IsSameProcess($self.Id, 0)) 'Missing creation identity is rejected'
    Assert-MacProcess (-not [WezboxProcessJob]::IsSameProcess([int]::MaxValue, $selfStarted)) 'A missing PID is rejected'
}
finally { $self.Dispose() }

# Exercise the exact bounded control reader without native process/signal calls.
# READY and STOP share one stream and must never read ahead into the next frame.
$frameReader = [WezboxProcessJob].GetMethod('ReadMacFrame', ([Reflection.BindingFlags]::NonPublic -bor [Reflection.BindingFlags]::Static))
function Read-MacTestFrame {
    param([IO.Stream]$Stream, [int]$Maximum)
    $task = $frameReader.Invoke($null, @($Stream, $Maximum, [Threading.CancellationToken]::None))
    return $task.GetAwaiter().GetResult()
}
$controlStream = [IO.MemoryStream]::new([Text.Encoding]::ASCII.GetBytes("READY 1 2`nSTOP 1 2`n"))
try {
    Assert-MacProcess ((Read-MacTestFrame $controlStream 512) -ceq 'READY 1 2') 'Control reader reads only READY before ownership passes to the stop monitor'
    Assert-MacProcess ($controlStream.Position -eq 10) 'READY reader does not consume any byte of an already buffered STOP frame'
    Assert-MacProcess ((Read-MacTestFrame $controlStream 512) -ceq 'STOP 1 2') 'Next reader receives the complete buffered stop frame'
}
finally { $controlStream.Dispose() }
foreach ($badFrame in @(
    @{ bytes = [Text.Encoding]::ASCII.GetBytes('STOP'); maximum = 512; error = [IO.EndOfStreamException]; label = 'Unexpected EOF without a complete frame is rejected' },
    @{ bytes = [Text.Encoding]::ASCII.GetBytes("STOP`t1`n"); maximum = 512; error = [IO.InvalidDataException]; label = 'Malformed control bytes are rejected' },
    @{ bytes = [Text.Encoding]::ASCII.GetBytes("STOP 1 2`n"); maximum = 4; error = [IO.InvalidDataException]; label = 'A frame exceeding its byte bound is rejected' }
)) {
    $controlStream = [IO.MemoryStream]::new($badFrame.bytes)
    try { Assert-MacException { Read-MacTestFrame $controlStream $badFrame.maximum } $badFrame.error $badFrame.label }
    finally { $controlStream.Dispose() }
}

$shippedLauncher = Join-Path $source 'lib/Invoke-Wezbox.ps1'
foreach ($path in @($watchdog, $shippedLauncher, $PSCommandPath)) {
    $parseErrors = $null
    $parsed = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$parseErrors)
    Assert-MacProcess ($parseErrors.Count -eq 0) "PowerShell parses: $path"
    foreach ($literal in $parsed.FindAll({
        param($node)
        $node -is [Management.Automation.Language.StringConstantExpressionAst] -and
            $node.StringConstantType -eq [Management.Automation.Language.StringConstantType]::SingleQuotedHereString
    }, $true)) {
        $fixtureErrors = $null
        [Management.Automation.Language.Parser]::ParseInput($literal.Value, [ref]$null, [ref]$fixtureErrors) | Out-Null
        Assert-MacProcess ($fixtureErrors.Count -eq 0) 'PowerShell parses the isolated native fixture template'
    }
}

# Keep this regression visible in Windows compilation-only CI as well. Inspect
# only the shipped Mac launcher branch, not unrelated host/mux process waits.
$shippedText = [IO.File]::ReadAllText($shippedLauncher)
$launcherStart = $shippedText.IndexOf('if (-not $MacWorker) {', [StringComparison]::Ordinal)
$attachPattern = '(?m)^[ \t]*\[WezboxProcessJob\]::AttachMac\([^\r\n]*\)[ \t]*\r?$'
$attachMatches = [regex]::Matches($shippedText, $attachPattern)
Assert-MacProcess ($launcherStart -ge 0 -and $attachMatches.Count -eq 1 -and $attachMatches[0].Index -gt $launcherStart) 'Shipped Mac launcher and actual AttachMac injection boundary are identifiable'
$shippedOuterBlock = $shippedText.Substring($launcherStart, $attachMatches[0].Index - $launcherStart)
Assert-MacProcess ($shippedOuterBlock -match 'while\s*\(\s*-not\s+\$worker\.WaitForExit\(\s*250\s*\)\s*\)') 'Shipped Mac launcher uses cancellation-friendly bounded worker waits'
Assert-MacProcess ($shippedOuterBlock -notmatch '\$worker\.WaitForExit\(\s*\)') 'Shipped Mac launcher does not block pipeline cancellation in a parameterless worker wait'
Assert-MacProcess ($shippedOuterBlock -match '(?s)finally\s*\{.*\[WezboxProcessJob\]::RequestMacStop\(') 'Shipped Mac launcher cancellation finally invokes the guarded stop protocol'

$isNativeMac = [Runtime.InteropServices.RuntimeInformation]::IsOSPlatform([Runtime.InteropServices.OSPlatform]::OSX)
if (-not $isNativeMac) {
    # These public entrypoints must fail at the OS guard, before any libSystem
    # call, process launch, endpoint change or kill can happen on Windows/Linux.
    Assert-MacException { [WezboxProcessJob]::AttachMac('', '', 1, 1, '') } ([PlatformNotSupportedException]) 'AttachMac is OS-guarded'
    Assert-MacException { [WezboxProcessJob]::RequestMacStop('', 1, 1) } ([PlatformNotSupportedException]) 'RequestMacStop is OS-guarded'
    Assert-MacException { [WezboxProcessJob]::RunMacWatchdog(1, 1, 2, 1, '') } ([PlatformNotSupportedException]) 'RunMacWatchdog is OS-guarded'
    Write-Host "PASS: $script:macChecks standalone compilation/identity/OS-guard checks; native macOS cases not run."
    return
}
if ($CompilationOnly) {
    Write-Host "PASS: $script:macChecks standalone compilation/identity checks; native cases omitted by -CompilationOnly."
    return
}

# Every native case has its own disposable launcher -> setsid worker -> guardian
# and fake GUI/tunnel children. Nothing starts a broker, GUI, tunnel or auth flow.
$shell = (Get-Process -Id $PID).Path
$scratch = Join-Path ([IO.Path]::GetTempPath()) ('wezbox-process-tests-' + [guid]::NewGuid().ToString('N'))
[IO.Directory]::CreateDirectory($scratch) | Out-Null
$fixture = Join-Path $scratch 'fixture.ps1'
$hungWatchdog = Join-Path $scratch 'hung-watchdog.ps1'
$wrongWatchdog = Join-Path $scratch 'wrong-watchdog.ps1'
$utf8 = [Text.UTF8Encoding]::new($false)

$fixtureText = @'
param(
    [string]$Role, [string]$Scratch, [string]$Root, [string]$Shell,
    [string]$JobSource, [string]$Watchdog, [string]$Mode, [string]$LeafName,
    [int]$LauncherPid, [long]$LauncherStarted, [int]$UnrelatedPid, [long]$UnrelatedStarted
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
function Save-Identity {
    param([string]$Name, [Diagnostics.Process]$Process)
    [IO.File]::WriteAllText((Join-Path $Scratch ($Name + '.json')), (@{
        pid = $Process.Id; started = $Process.StartTime.ToUniversalTime().Ticks
    } | ConvertTo-Json -Compress))
}
function Start-Fixture {
    param([string[]]$Arguments)
    $info = [Diagnostics.ProcessStartInfo]::new($Shell)
    $info.UseShellExecute = $false
    foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $PSCommandPath) + $Arguments) {
        $info.ArgumentList.Add($argument)
    }
    return [Diagnostics.Process]::Start($info)
}
if ($Role -eq 'Leaf') {
    Save-Identity $LeafName ([Diagnostics.Process]::GetCurrentProcess())
    [Threading.Thread]::Sleep([Threading.Timeout]::Infinite)
    return
}
Add-Type -Path $JobSource
if ($Role -eq 'Launcher') {
    $me = [Diagnostics.Process]::GetCurrentProcess()
    Save-Identity 'launcher' $me
    $child = Start-Fixture @('-Role', 'Worker', '-Scratch', $Scratch, '-Root', $Root,
        '-Shell', $Shell, '-JobSource', $JobSource, '-Watchdog', $Watchdog, '-Mode', $Mode,
        '-LauncherPid', [string]$me.Id, '-LauncherStarted', [string]$me.StartTime.ToUniversalTime().Ticks,
        '-UnrelatedPid', [string]$UnrelatedPid, '-UnrelatedStarted', [string]$UnrelatedStarted)
    Save-Identity 'worker-spawn' $child
    # Do not exit on worker death: that case must exercise the guardian rather
    # than accidentally passing because the launcher also died.
    [Threading.Thread]::Sleep([Threading.Timeout]::Infinite)
    return
}
if ($Role -ne 'Worker') { throw 'Unknown fixture role.' }
Save-Identity 'worker' ([Diagnostics.Process]::GetCurrentProcess())
if ($Mode -eq 'wrong-launcher') { $LauncherStarted++ }
[WezboxProcessJob]::AttachMac($Shell, $Watchdog, $LauncherPid, $LauncherStarted, $Root)
Save-Identity 'guardian' ([WezboxProcessJob]::MacGuardian)
$bridge = [IO.Pipes.NamedPipeServerStream]::new(($Root + '/bridge'), [IO.Pipes.PipeDirection]::InOut, 1,
    [IO.Pipes.PipeTransmissionMode]::Byte,
    ([IO.Pipes.PipeOptions]::Asynchronous -bor [IO.Pipes.PipeOptions]::CurrentUserOnly -bor [IO.Pipes.PipeOptions]::FirstPipeInstance))
if ($Mode -eq 'cleanup-failure') { [IO.File]::WriteAllText(($Root + '/unrelated'), 'must survive nonrecursive cleanup') }
$outsider = [Diagnostics.Process]::GetProcessById($UnrelatedPid)
$rejected = $false
try {
    if (-not [WezboxProcessJob]::IsSameProcess($UnrelatedPid, $UnrelatedStarted)) { throw 'Outsider identity changed.' }
    try { [WezboxProcessJob]::Include($outsider) } catch { $rejected = $true }
}
finally { $outsider.Dispose() }
if (-not $rejected) { throw 'Include accepted an unrelated process.' }
foreach ($name in @('gui', 'tunnel')) {
    $child = Start-Fixture @('-Role', 'Leaf', '-Scratch', $Scratch, '-Shell', $Shell, '-LeafName', $name)
    Save-Identity ($name + '-spawn') $child
    [WezboxProcessJob]::Include($child)
}
[IO.File]::WriteAllText((Join-Path $Scratch 'attached.json'), (@{
    root = [WezboxProcessJob]::MacEndpointRoot; unrelatedRejected = $rejected
    tmpdir = [Environment]::GetEnvironmentVariable('TMPDIR')
} | ConvertTo-Json -Compress))
# Deliberately block the PowerShell thread. Reciprocal monitoring cannot depend
# on a runspace timer, event dispatch or the caller returning from approval.
[Threading.Thread]::Sleep([Threading.Timeout]::Infinite)
'@
[IO.File]::WriteAllText($fixture, $fixtureText, $utf8)
$fakeWatchdogText = @'
param([int]$OwnerPid, [long]$OwnerStarted, [int]$LauncherPid, [long]$LauncherStarted, [string]$EndpointRoot)
[IO.File]::WriteAllText(($EndpointRoot + '.test-guardian'), (@{
    pid = $PID; started = (Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
} | ConvertTo-Json -Compress))
# READY_PLACEHOLDER
[Threading.Thread]::Sleep([Threading.Timeout]::Infinite)
'@
[IO.File]::WriteAllText($hungWatchdog, $fakeWatchdogText, $utf8)
[IO.File]::WriteAllText($wrongWatchdog, $fakeWatchdogText.Replace('# READY_PLACEHOLDER', '[Console]::Out.WriteLine("READY 1 1"); [Console]::Out.Flush()'), $utf8)

function Wait-MacCondition {
    param([scriptblock]$Condition, [int]$Milliseconds = 10000)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        if (& $Condition) { return $true }
        Start-Sleep -Milliseconds 50
    } while ($clock.ElapsedMilliseconds -lt $Milliseconds)
    return $false
}
function Read-MacIdentity {
    param([string]$Path)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        if (Test-Path -LiteralPath $Path) {
            try {
                $text = [IO.File]::ReadAllText($Path)
                if (-not [string]::IsNullOrWhiteSpace($text)) { return $text | ConvertFrom-Json }
            }
            catch [ArgumentException] { } # A writer may still be completing its JSON record.
        }
        Start-Sleep -Milliseconds 50
    } while ($clock.ElapsedMilliseconds -lt 20000)
    throw "Timed out waiting for $Path"
}
function Test-MacIdentity {
    param($Identity)
    return [WezboxProcessJob]::IsSameProcess([int]$Identity.pid, [long]$Identity.started)
}
function Stop-MacTestIdentity {
    param($Identity)
    if ($null -eq $Identity -or -not (Test-MacIdentity $Identity)) { return }
    $process = $null
    try {
        $process = [Diagnostics.Process]::GetProcessById([int]$Identity.pid)
        if ([WezboxProcessJob]::IsSameProcess($process.Id, [long]$Identity.started)) { $process.Kill() }
    }
    catch {
        # A concurrently terminating owned group can exit between observation
        # and acquiring its Process. Do not mask an error for a still-live PID.
        if (Test-MacIdentity $Identity) { throw }
    }
    finally { if ($null -ne $process) { $process.Dispose() } }
}
function Start-MacTestProcess {
    param([string[]]$Arguments, [string]$TempDirectory)
    $info = [Diagnostics.ProcessStartInfo]::new($shell)
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    if ($TempDirectory) { $info.Environment['TMPDIR'] = $TempDirectory }
    foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $fixture) + $Arguments) {
        $info.ArgumentList.Add($argument)
    }
    $process = [Diagnostics.Process]::Start($info)
    $process | Add-Member -NotePropertyName TestStarted -NotePropertyValue $process.StartTime.ToUniversalTime().Ticks
    # Drain diagnostics without blocking on inherited pipe handles after a kill.
    $null = $process.StandardOutput.ReadToEndAsync()
    $null = $process.StandardError.ReadToEndAsync()
    return $process
}

function Test-MacShippedLauncher {
    param($UnrelatedIdentity, [ValidateSet('stop', 'worker-death', 'guardian-death', 'stuck-stop', 'sigint')][string]$Mode)
    $caseDirectory = Join-Path $scratch ('shipped-launcher-' + $Mode)
    $runtimeLib = Join-Path $caseDirectory 'runtime/lib'
    [IO.Directory]::CreateDirectory($runtimeLib) | Out-Null
    # Copy only the source dependencies used before profile selection. The real
    # module/platform checks, outer launcher, AttachMac and guardian are retained.
    foreach ($name in @('Wezbox.psm1', 'Bootstrap.ps1', 'Platform.ps1', 'ProcessJob.cs', 'MacWatchdog.ps1')) {
        [IO.File]::Copy((Join-Path $source ('lib/' + $name)), (Join-Path $runtimeLib $name))
    }
    $injectedWorker = @'
# Test-only injection AFTER the real AttachMac, before profile/approval/network.
$macFixtureDirectory = [Environment]::GetEnvironmentVariable('WEZBOX_MAC_PROCESS_CASE')
$macLeafFixture = [Environment]::GetEnvironmentVariable('WEZBOX_MAC_PROCESS_FIXTURE')
if (-not $macFixtureDirectory -or -not $macLeafFixture) { throw 'Missing isolated Mac fixture environment.' }
function Save-MacLauncherTestIdentity {
    param([string]$Label, [Diagnostics.Process]$Process)
    $path = Join-Path $macFixtureDirectory ($Label + '.json')
    [IO.File]::WriteAllText(($path + '.new'), (@{
        pid = $Process.Id; started = $Process.StartTime.ToUniversalTime().Ticks
    } | ConvertTo-Json -Compress))
    [IO.File]::Move(($path + '.new'), $path, $true)
}
Save-MacLauncherTestIdentity 'worker' ([Diagnostics.Process]::GetCurrentProcess())
Save-MacLauncherTestIdentity 'guardian' ([WezboxProcessJob]::MacGuardian)
$macFixtureRoot = [WezboxProcessJob]::MacEndpointRoot
$macFixtureBridge = [IO.Pipes.NamedPipeServerStream]::new(($macFixtureRoot + '/bridge'), [IO.Pipes.PipeDirection]::InOut, 1,
    [IO.Pipes.PipeTransmissionMode]::Byte,
    ([IO.Pipes.PipeOptions]::Asynchronous -bor [IO.Pipes.PipeOptions]::CurrentUserOnly -bor [IO.Pipes.PipeOptions]::FirstPipeInstance))
foreach ($label in @('gui', 'tunnel')) {
    $leafInfo = [Diagnostics.ProcessStartInfo]::new($shell)
    $leafInfo.UseShellExecute = $false
    foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-File', $macLeafFixture,
        '-Role', 'Leaf', '-Scratch', $macFixtureDirectory, '-LeafName', $label)) {
        $leafInfo.ArgumentList.Add($argument)
    }
    $leaf = [Diagnostics.Process]::Start($leafInfo)
    Save-MacLauncherTestIdentity ($label + '-spawn') $leaf
    [WezboxProcessJob]::Include($leaf)
}
[IO.File]::WriteAllText((Join-Path $macFixtureDirectory 'attached.json.new'), (@{
    root = $macFixtureRoot
} | ConvertTo-Json -Compress))
[IO.File]::Move((Join-Path $macFixtureDirectory 'attached.json.new'), (Join-Path $macFixtureDirectory 'attached.json'), $true)
# An approval-like blocked worker must be cleaned up by cancellation of the
# shipped outer launcher's bounded wait, not by signalling this detached group.
[Threading.Thread]::Sleep([Threading.Timeout]::Infinite)
throw 'The blocking test worker unexpectedly resumed.'
'@
    $boundary = $attachMatches[0].Index + $attachMatches[0].Length
    $insertion = "`n" + $injectedWorker + "`n"
    $instrumented = $shippedText.Insert($boundary, $insertion)
    Assert-MacProcess ($instrumented.Remove($boundary, $insertion.Length) -ceq $shippedText) "${Mode}: fixture leaves every shipped launcher character unchanged outside the post-AttachMac injection"
    $runtimeScript = Join-Path $runtimeLib 'Invoke-Wezbox.ps1'
    [IO.File]::WriteAllText($runtimeScript, $instrumented, $utf8)
    $instrumentedErrors = $null
    [Management.Automation.Language.Parser]::ParseInput($instrumented, [ref]$null, [ref]$instrumentedErrors) | Out-Null
    Assert-MacProcess ($instrumentedErrors.Count -eq 0) 'Instrumented shipped launcher parses'

    $wrapper = Join-Path $caseDirectory 'run-shipped-launcher.ps1'
    $wrapperText = @'
param([string]$RuntimeScript, [string]$CaseDirectory)
$ErrorActionPreference = 'Stop'
try {
    & $RuntimeScript -Name MacSignalTest -Kettlebridge
}
finally {
    # This marker proves pipeline cancellation actually unwound finally blocks;
    # an OS-level process death followed by guardian cleanup is not sufficient.
    $me = [Diagnostics.Process]::GetCurrentProcess()
    try {
        $marker = '{"pid":' + $me.Id.ToString([Globalization.CultureInfo]::InvariantCulture) +
            ',"started":' + $me.StartTime.ToUniversalTime().Ticks.ToString([Globalization.CultureInfo]::InvariantCulture) + '}'
        [IO.File]::WriteAllText([IO.Path]::Combine($CaseDirectory, 'pipeline-finally.json'), $marker)
    }
    finally { $me.Dispose() }
}
'@
    [IO.File]::WriteAllText($wrapper, $wrapperText, $utf8)
    $launcher = $null
    $launcherIdentity = $null
    $root = $null
    $owned = @()
    try {
        $info = [Diagnostics.ProcessStartInfo]::new($shell)
        $info.UseShellExecute = $false
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.Environment['WEZBOX_MAC_PROCESS_CASE'] = $caseDirectory
        $info.Environment['WEZBOX_MAC_PROCESS_FIXTURE'] = $fixture
        foreach ($argument in @('-NoLogo', '-NoProfile', '-File', $wrapper,
            '-RuntimeScript', $runtimeScript, '-CaseDirectory', $caseDirectory)) {
            $info.ArgumentList.Add($argument)
        }
        $launcher = [Diagnostics.Process]::Start($info)
        $launcherIdentity = @{ pid = $launcher.Id; started = $launcher.StartTime.ToUniversalTime().Ticks }
        $stdoutTask = $launcher.StandardOutput.ReadToEndAsync()
        $stderrTask = $launcher.StandardError.ReadToEndAsync()
        $attached = Read-MacIdentity (Join-Path $caseDirectory 'attached.json')
        $root = [string]$attached.root
        Assert-MacProcess ($root -cmatch '^/tmp/wezbox-[0-9a-f]{32}$') "${Mode}: shipped launcher uses the production short endpoint root"
        foreach ($label in @('worker', 'guardian', 'gui-spawn', 'tunnel-spawn')) {
            $owned += Read-MacIdentity (Join-Path $caseDirectory ($label + '.json'))
        }
        $null = Read-MacIdentity (Join-Path $caseDirectory 'gui.json')
        $null = Read-MacIdentity (Join-Path $caseDirectory 'tunnel.json')
        Assert-MacProcess (Test-Path -LiteralPath ($root + '/bridge')) "${Mode}: shipped fixture starts fake tools and bridge after real AttachMac"
        $workerIdentity = $owned[0]
        $guardianIdentity = $owned[1]
        $clock = [Diagnostics.Stopwatch]::StartNew()
        if ($Mode -in @('sigint', 'stuck-stop')) {
            $target = if ($Mode -eq 'sigint') { $launcherIdentity } else { $workerIdentity }
            $signalName = if ($Mode -eq 'sigint') { '-INT' } else { '-STOP' }
            Assert-MacProcess (Test-MacIdentity $target) "${Mode}: signal targets only the identity-validated owned process"
            $signalInfo = [Diagnostics.ProcessStartInfo]::new('/bin/kill')
            $signalInfo.UseShellExecute = $false
            $signalInfo.ArgumentList.Add($signalName)
            $signalInfo.ArgumentList.Add([string]$target.pid)
            $signal = [Diagnostics.Process]::Start($signalInfo)
            try {
                Assert-MacProcess ($signal.WaitForExit(5000) -and $signal.ExitCode -eq 0) "${Mode}: native signal is delivered to only the owned PID, not its process group"
            }
            finally { $signal.Dispose() }
        }
        switch ($Mode) {
            'worker-death' { Stop-MacTestIdentity $workerIdentity }
            'guardian-death' { Stop-MacTestIdentity $guardianIdentity }
            { $_ -in @('stop', 'stuck-stop') } {
                # SIGSTOP freezes every worker thread without changing runtime
                # code or the real AttachMac/guardian injection boundary. Only
                # the guardian can bound this unresponsive cooperative stop.
                Assert-MacProcess ([WezboxProcessJob]::RequestMacStop($root, [int]$workerIdentity.pid, [long]$workerIdentity.started)) "${Mode}: matching stop receives ACK before worker/group exit"
                if ($Mode -eq 'stuck-stop') {
                    Assert-MacProcess (Test-MacIdentity $guardianIdentity) 'Stuck cooperative stop retains a live guardian group anchor after ACK'
                    Assert-MacProcess (Test-MacIdentity $workerIdentity) 'Stuck worker receives a cooperative grace period instead of immediate group SIGKILL'
                }
            }
        }
        Assert-MacProcess ($launcher.WaitForExit(10000)) "${Mode}: shipped launcher exits within ten seconds while its worker PowerShell thread is blocked"
        $unwound = Read-MacIdentity (Join-Path $caseDirectory 'pipeline-finally.json')
        Assert-MacProcess ($unwound.pid -eq $launcherIdentity.pid -and $unwound.started -eq $launcherIdentity.started) "${Mode}: shipped launcher unwinds its pipeline rather than merely losing its OS process"
        foreach ($identity in $owned) {
            Assert-MacProcess (Wait-MacCondition { -not (Test-MacIdentity $identity) } 5000) "${Mode}: cleans up owned process $($identity.pid)"
        }
        Assert-MacProcess ($clock.ElapsedMilliseconds -lt 15000) "${Mode}: launcher exit and complete guarded-group cleanup are bounded"
        Assert-MacProcess ($stdoutTask.Wait(5000) -and $stderrTask.Wait(5000)) "${Mode}: shipped launcher diagnostics close after owned group cleanup"
        $diagnostics = $stdoutTask.GetAwaiter().GetResult() + $stderrTask.GetAwaiter().GetResult()
        if ($Mode -eq 'stop') {
            Assert-MacProcess ($launcher.ExitCode -eq 0) 'Explicit stop makes the unmodified shipped outer launcher exit zero'
            Assert-MacProcess ($diagnostics -notmatch 'The Mac connector exited with code') 'Explicit stop does not produce the shipped launcher crash diagnostic'
        }
        elseif ($Mode -ne 'sigint') {
            Assert-MacProcess ($launcher.ExitCode -ne 0) "${Mode}: unexpected loss or failed cooperative stop does not masquerade as success"
            Assert-MacProcess ($diagnostics -match 'The Mac connector exited with code') "${Mode}: shipped launcher retains its crash diagnostic for forced termination"
        }
        Assert-MacProcess (-not (Test-Path -LiteralPath ($root + '/bridge'))) "${Mode}: removes the exact bridge endpoint"
        Assert-MacProcess (-not (Test-Path -LiteralPath ($root + '/stop'))) "${Mode}: removes the exact stop endpoint"
        Assert-MacProcess (-not (Test-Path -LiteralPath $root)) "${Mode}: removes the empty endpoint root"
        Assert-MacProcess (Test-MacIdentity $UnrelatedIdentity) "${Mode}: unrelated process survives shipped launcher cleanup"
        Write-Host "PASS: native Mac shipped launcher case $Mode"
    }
    finally {
        # Failure cleanup is still limited to known task-owned identities. Killing
        # the launcher first lets the real reciprocal guards terminate the group.
        Stop-MacTestIdentity $launcherIdentity
        foreach ($recordPath in @(Get-ChildItem -LiteralPath $caseDirectory -Filter '*.json' -File)) {
            $record = [IO.File]::ReadAllText($recordPath.FullName) | ConvertFrom-Json
            if ($record.PSObject.Properties.Name -contains 'pid') {
                $null = Wait-MacCondition { -not (Test-MacIdentity $record) } 5000
                Stop-MacTestIdentity $record
            }
        }
        if ($null -ne $launcher) { $null = $launcher.WaitForExit(5000); $launcher.Dispose() }
        if ($root -cmatch '^/tmp/wezbox-[0-9a-f]{32}$' -and (Test-Path -LiteralPath $root)) {
            foreach ($name in @('bridge', 'stop')) { try { [IO.File]::Delete($root + '/' + $name) } catch { } }
            try { [IO.Directory]::Delete($root, $false) } catch [IO.DirectoryNotFoundException] { }
        }
    }
}

$unrelated = $null
try {
    $unrelatedDirectory = Join-Path $scratch 'unrelated'
    [IO.Directory]::CreateDirectory($unrelatedDirectory) | Out-Null
    $unrelated = Start-MacTestProcess @('-Role', 'Leaf', '-Scratch', $unrelatedDirectory, '-LeafName', 'unrelated') ''
    $unrelatedIdentity = Read-MacIdentity (Join-Path $unrelatedDirectory 'unrelated.json')
    foreach ($launcherMode in @('stop', 'worker-death', 'guardian-death', 'stuck-stop', 'sigint')) {
        Test-MacShippedLauncher $unrelatedIdentity $launcherMode
    }
    $originalTmp = [Environment]::GetEnvironmentVariable('TMPDIR')
    $longTmp = Join-Path $scratch (('t' * 110) + '/' + ('u' * 110) + '/' + ('v' * 110))
    [IO.Directory]::CreateDirectory($longTmp) | Out-Null

    foreach ($mode in @('stop', 'launcher-death', 'worker-death', 'guardian-death', 'cleanup-failure',
        'long-tmpdir', 'startup-timeout', 'existing-root', 'root-link', 'wrong-ready', 'wrong-launcher')) {
        $caseDirectory = Join-Path $scratch $mode
        [IO.Directory]::CreateDirectory($caseDirectory) | Out-Null
        $root = '/tmp/wezbox-' + [guid]::NewGuid().ToString('N')
        $launcher = $null
        $rootIsLink = $false
        $workerIdentity = $null
        try {
            if ($mode -eq 'existing-root') {
                [IO.Directory]::CreateDirectory($root) | Out-Null
                [IO.File]::WriteAllText(($root + '/sentinel'), 'preexisting')
            }
            if ($mode -eq 'root-link') {
                $null = [IO.Directory]::CreateSymbolicLink($root, $caseDirectory)
                $rootIsLink = $true
                [IO.File]::WriteAllText((Join-Path $caseDirectory 'sentinel'), 'linked target')
            }
            $caseWatchdog = if ($mode -eq 'startup-timeout') { $hungWatchdog } elseif ($mode -eq 'wrong-ready') { $wrongWatchdog } else { $watchdog }
            $caseTmp = if ($mode -eq 'long-tmpdir') { $longTmp } else { '' }
            $launcher = Start-MacTestProcess @('-Role', 'Launcher', '-Scratch', $caseDirectory,
                '-Root', $root, '-Shell', $shell, '-JobSource', $jobSource, '-Watchdog', $caseWatchdog,
                '-Mode', $mode, '-UnrelatedPid', [string]$unrelatedIdentity.pid,
                '-UnrelatedStarted', [string]$unrelatedIdentity.started) $caseTmp
            $launcherIdentity = Read-MacIdentity (Join-Path $caseDirectory 'launcher.json')
            $workerIdentity = Read-MacIdentity (Join-Path $caseDirectory 'worker-spawn.json')

            if ($mode -in @('startup-timeout', 'existing-root', 'root-link', 'wrong-ready', 'wrong-launcher')) {
                Assert-MacProcess (Wait-MacCondition { -not (Test-MacIdentity $workerIdentity) } 22000) "${mode}: startup failure is bounded and terminates the worker"
                Assert-MacProcess (-not (Test-Path (Join-Path $caseDirectory 'attached.json'))) "${mode}: no tool launch after startup failure"
                Assert-MacProcess (-not (Test-Path (Join-Path $caseDirectory 'gui-spawn.json'))) "${mode}: no GUI child started"
                if ($mode -eq 'existing-root') {
                    Assert-MacProcess ([IO.File]::ReadAllText(($root + '/sentinel')) -eq 'preexisting') 'Existing root is rejected without deleting its data'
                }
                if ($mode -eq 'root-link') {
                    Assert-MacProcess ([IO.File]::ReadAllText((Join-Path $caseDirectory 'sentinel')) -eq 'linked target') 'Existing root link is rejected without touching its target'
                }
                if ($mode -in @('startup-timeout', 'wrong-ready')) {
                    $fakeIdentity = Read-MacIdentity ($root + '.test-guardian')
                    Assert-MacProcess (Wait-MacCondition { -not (Test-MacIdentity $fakeIdentity) }) "${mode}: failed startup kills the same-group guardian too"
                }
            }
            else {
                $attached = Read-MacIdentity (Join-Path $caseDirectory 'attached.json')
                $guardianIdentity = Read-MacIdentity (Join-Path $caseDirectory 'guardian.json')
                $guiIdentity = Read-MacIdentity (Join-Path $caseDirectory 'gui-spawn.json')
                $tunnelIdentity = Read-MacIdentity (Join-Path $caseDirectory 'tunnel-spawn.json')
                # Wait until both leaves are running rather than passing on a
                # process killed while PowerShell was still starting up.
                $null = Read-MacIdentity (Join-Path $caseDirectory 'gui.json')
                $null = Read-MacIdentity (Join-Path $caseDirectory 'tunnel.json')
                Assert-MacProcess ($attached.unrelatedRejected -and $attached.root -ceq $root) "${mode}: Include rejects an arbitrary outsider and preserves the exact root"
                Assert-MacProcess ([IO.File]::GetUnixFileMode($root) -eq ([IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)) "${mode}: guardian root is exactly 0700"
                Assert-MacProcess (Test-Path -LiteralPath ($root + '/bridge')) "${mode}: worker binds the short absolute bridge socket"
                if ($mode -eq 'long-tmpdir') {
                    Assert-MacProcess ($attached.tmpdir -ceq $longTmp -and $longTmp.Length -gt 250) 'Long TMPDIR stays unchanged in the worker while endpoints remain short'
                }
                switch ($mode) {
                    'launcher-death' { Stop-MacTestIdentity $launcherIdentity }
                    'worker-death' { Stop-MacTestIdentity $workerIdentity }
                    'guardian-death' { Stop-MacTestIdentity $guardianIdentity }
                    default {
                        Assert-MacProcess (-not [WezboxProcessJob]::RequestMacStop($root, [int]$workerIdentity.pid, [long]$workerIdentity.started + 1)) "${mode}: stop rejects a mismatched creation identity"
                        Assert-MacProcess (-not [WezboxProcessJob]::RequestMacStop($root, [int]$launcherIdentity.pid, [long]$launcherIdentity.started)) "${mode}: stop rejects a mismatched owner PID"
                        Assert-MacProcess (Test-MacIdentity $workerIdentity) "${mode}: rejected stop leaves the worker alive"
                        Assert-MacProcess ([WezboxProcessJob]::RequestMacStop($root, [int]$workerIdentity.pid, [long]$workerIdentity.started)) "${mode}: matching stop receives ACK before group termination"
                    }
                }
                foreach ($entry in @($workerIdentity, $guardianIdentity, $guiIdentity, $tunnelIdentity)) {
                    Assert-MacProcess (Wait-MacCondition { -not (Test-MacIdentity $entry) }) "${mode}: owned process $($entry.pid) terminates"
                }
                Assert-MacProcess (-not (Test-Path -LiteralPath ($root + '/bridge'))) "${mode}: exact bridge socket is removed"
                Assert-MacProcess (-not (Test-Path -LiteralPath ($root + '/stop'))) "${mode}: exact stop socket is removed"
                if ($mode -eq 'cleanup-failure') {
                    Assert-MacProcess ([IO.File]::ReadAllText(($root + '/unrelated')) -eq 'must survive nonrecursive cleanup') 'Nonempty-root cleanup failure still terminates the group without recursive deletion'
                }
                else { Assert-MacProcess (-not (Test-Path -LiteralPath $root)) "${mode}: empty endpoint root is removed" }
                if ($mode -in @('worker-death', 'guardian-death')) {
                    Assert-MacProcess (Test-MacIdentity $launcherIdentity) "${mode}: termination did not kill the unrelated launcher group"
                }
            }
            Assert-MacProcess (Test-MacIdentity $unrelatedIdentity) "${mode}: unrelated process survives"
            Assert-MacProcess ([Environment]::GetEnvironmentVariable('TMPDIR') -ceq $originalTmp) "${mode}: parent TMPDIR is unchanged"
            Write-Host "PASS: native Mac process case $mode"
        }
        finally {
            # Reconcile by identity, not process names, broad PID trees or a
            # numeric PGID from outside the group. Records belong only to this case.
            if ($null -ne $workerIdentity) {
                $null = [WezboxProcessJob]::RequestMacStop($root, [int]$workerIdentity.pid, [long]$workerIdentity.started)
            }
            foreach ($recordPath in @(Get-ChildItem -LiteralPath $caseDirectory -Filter '*.json' -File)) {
                $record = [IO.File]::ReadAllText($recordPath.FullName) | ConvertFrom-Json
                if ($record.PSObject.Properties.Name -contains 'pid') { Stop-MacTestIdentity $record }
            }
            if (Test-Path -LiteralPath ($root + '.test-guardian')) {
                Stop-MacTestIdentity ([IO.File]::ReadAllText(($root + '.test-guardian')) | ConvertFrom-Json)
                [IO.File]::Delete($root + '.test-guardian')
            }
            if ($null -ne $launcher) {
                $launcherIdentityForCleanup = @{ pid = $launcher.Id; started = $launcher.TestStarted }
                Stop-MacTestIdentity $launcherIdentityForCleanup
                $null = $launcher.WaitForExit(5000)
                $launcher.Dispose()
            }
            if ($rootIsLink) { [IO.Directory]::Delete($root, $false) }
            elseif (Test-Path -LiteralPath $root) {
                # Only test-created known entries; do not recursively clean roots.
                foreach ($name in @('sentinel', 'unrelated', 'bridge', 'stop')) {
                    try { [IO.File]::Delete($root + '/' + $name) } catch { }
                }
                [IO.Directory]::Delete($root, $false)
            }
        }
    }
    Write-Host "PASS: $script:macChecks Mac process checks."
}
finally {
    if ($null -ne $unrelated) {
        $identity = @{ pid = $unrelated.Id; started = $unrelated.TestStarted }
        Stop-MacTestIdentity $identity
        $null = $unrelated.WaitForExit(5000)
        $unrelated.Dispose()
    }
    # Only the randomly named, task-owned fixture directory is recursive.
    if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force }
}
