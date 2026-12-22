# Keep all pipe traffic private to this test run. The client runs entirely in C#
# so PowerShell can dequeue and complete requests while its I/O is outstanding.
if (-not ('WezboxClientEvents' -as [type])) {
    Add-Type -Path "$source\lib\ClientEvents.cs"
}
if (-not ('WezboxPipeTestClient' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.IO.Pipes;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public static class WezboxPipeTestClient
{
    public static async Task<NamedPipeClientStream> Connect(string name, string context = "silent client")
    {
        var pipe = new NamedPipeClientStream(".", name, PipeDirection.InOut,
            PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
        try
        {
            using (var timeout = new CancellationTokenSource(4000))
                await pipe.ConnectAsync(3000, timeout.Token).ConfigureAwait(false);
            return pipe;
        }
        catch (Exception error)
        {
            pipe.Dispose();
            throw new InvalidOperationException(context + ": timed or failed at client ConnectAsync", error);
        }
    }

    public static async Task<string> Exchange(string name, byte[] frame, string context)
    {
        using (var timeout = new CancellationTokenSource(4000))
        using (var pipe = await Connect(name, context).ConfigureAwait(false))
        {
            string stage = "write request";
            try
            {
                await pipe.WriteAsync(frame, 0, frame.Length, timeout.Token).ConfigureAwait(false);
                await pipe.FlushAsync(timeout.Token).ConfigureAwait(false);
                stage = "read response";
                using (var response = new MemoryStream())
                {
                    var one = new byte[1];
                    while (response.Length < 4096)
                    {
                        int count = await pipe.ReadAsync(one, 0, 1, timeout.Token).ConfigureAwait(false);
                        if (count == 0) return Encoding.UTF8.GetString(response.ToArray());
                        response.WriteByte(one[0]);
                        if (one[0] == 10) return new UTF8Encoding(false, true).GetString(response.ToArray());
                    }
                    throw new InvalidDataException("Test response exceeded the frame limit.");
                }
            }
            catch (IOException) { return null; } // A rejected client may see a broken pipe.
            catch (Exception error)
            {
                throw new InvalidOperationException(context + ": timed or failed at client " + stage, error);
            }
        }
    }

    public static Task DisposeAsync(IDisposable value)
    {
        return Task.Run(() => value.Dispose());
    }
}
'@
}

# A macOS caller can supply a private, short /tmp root rather than inherit the
# potentially overlong per-user TMPDIR. Keep Windows fixture names unchanged.
function New-PipeTestName {
    $runtimeRoot = Get-Variable -Name pipeRuntimeRoot -ValueOnly -ErrorAction SilentlyContinue
    if ($runtimeRoot) { return Join-Path $runtimeRoot ('p-' + [guid]::NewGuid().ToString('N')) }
    return 'wezbox-test-' + [guid]::NewGuid().ToString('N')
}

function Get-PipeTestRequest {
    param([WezboxClientEvents]$Events)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        $request = $Events.TakeRequest()
        if ($null -ne $request) { return $request }
        Start-Sleep -Milliseconds 10
    } while ($clock.ElapsedMilliseconds -lt 3500)
    throw 'Pipe request was not queued within 3.5 seconds.'
}

function Assert-PipeTestReleased {
    param([string]$Name)
    $reservation = [IO.Pipes.NamedPipeServerStream]::new($Name, [IO.Pipes.PipeDirection]::InOut, 1,
        [IO.Pipes.PipeTransmissionMode]::Byte,
        ([IO.Pipes.PipeOptions]::Asynchronous -bor [IO.Pipes.PipeOptions]::CurrentUserOnly))
    try { Assert ($null -ne $reservation) 'Disposed supervisor releases its named pipe for reuse' }
    finally { $reservation.Dispose() }
}

$pipeChecksBefore = $script:checks
$pipeEncoding = [Text.UTF8Encoding]::new($false, $true)
$pipeName = New-PipeTestName
$pipeEvents = [WezboxClientEvents]::new($pipeName)
try {
    Assert ($pipeEvents.PipeName -eq $pipeName) 'Supervisor exposes only the isolated test pipe name'
    Assert-Throws {
        $pipeDuplicate = [WezboxClientEvents]::new($pipeName)
        $pipeDuplicate.Dispose()
    } 'A second supervisor cannot claim the active test pipe name'
    Assert ($null -eq $pipeEvents.TakeRequest()) 'New supervisor starts with no queued request'
    $pipeHello = '{"request":0,"hello":true,"pid":4242,"started":637000000000000000,"socket":"test-bridge.sock"}'
    $pipeClient = [WezboxPipeTestClient]::Exchange($pipeName, $pipeEncoding.GetBytes($pipeHello + "`n"), 'initial hello')
    $pipeRequest = Get-PipeTestRequest $pipeEvents
    Assert ($pipeRequest.Id -eq 0 -and $pipeRequest.Hello -and -not $pipeRequest.Restart) 'Hello frame queues a typed initial request'
    if ($IsWindows -or $IsMacOS) {
        Assert ($pipeRequest.PeerPid -eq $PID) 'Permissive fixtures still expose the real native peer PID'
    }
    Assert ($pipeRequest.ClientPid -eq 4242 -and $pipeRequest.Started -eq 637000000000000000 -and
        $pipeRequest.Socket -ceq 'test-bridge.sock') 'Hello preserves the bridge identity fields'
    Assert (-not $pipeClient.IsCompleted) 'Pipe client waits asynchronously until PowerShell completes its request'
    Assert ($null -eq $pipeEvents.TakeRequest()) 'Each incoming frame queues exactly one request'
    Assert-Throws { $pipeRequest.Complete([NullString]::Value) } 'Response rejects null'
    Assert-Throws { $pipeRequest.Complete('x' * 4097) } 'Response rejects oversized text'
    Assert-Throws { $pipeRequest.Complete("{} `n{}") } 'Response rejects newline injection'
    Assert-Throws { $pipeRequest.Complete("{} `r{}") } 'Response rejects carriage-return injection'
    $pipeReply = '{"request":0,"ok":true}'
    $pipeRequest.Complete($pipeReply)
    $pipeRequest.Complete('{"request":0,"ok":false}')
    Assert ($pipeClient.Wait(5000)) 'Completed hello response arrives within five seconds'
    Assert ($pipeClient.GetAwaiter().GetResult() -ceq ($pipeReply + "`n")) 'Complete sends exactly the first response as a newline-delimited frame'

    foreach ($pipeInvalid in @(
        '{"request":-1}', '{"request":0}', '{"request":1,"hello":true}',
        '{"request":0,"hello":true,"pid":0,"started":1,"socket":"test"}',
        '{"request":0,"hello":true,"pid":1,"started":0,"socket":"test"}',
        '{"request":0,"hello":true,"pid":1,"started":1,"socket":""}',
        ('{"request":0,"hello":true,"pid":1,"started":1,"socket":"' + ('s' * 1025) + '"}'),
        '{"request":9223372036854775808}', '{"request":"1"}', '{broken'
    )) {
        Assert-Throws { [WezboxPipeRequest]::Parse($pipeInvalid) } 'Parser rejects invalid or unbounded request fields'
    }
    Assert ([WezboxPipeRequest]::Parse('{"request":9223372036854775807}').Id -eq [long]::MaxValue) 'Request IDs retain Int64 precision'

    $pipeBadFrames = @(
        [pscustomobject]@{ Name = 'negative request id'; Bytes = $pipeEncoding.GetBytes("{`"request`":-1}`n") }
        [pscustomobject]@{ Name = 'malformed JSON'; Bytes = $pipeEncoding.GetBytes("{broken`n") }
        [pscustomobject]@{ Name = 'missing request field'; Bytes = $pipeEncoding.GetBytes("{}`n") }
        [pscustomobject]@{ Name = 'oversized frame'; Bytes = $pipeEncoding.GetBytes(('x' * 4096) + "`n") }
        [pscustomobject]@{ Name = 'invalid UTF-8'; Bytes = [byte[]]@(255, 10) }
    )
    $pipeId = 0
    foreach ($pipeBadFrame in $pipeBadFrames) {
        $pipeBadClient = [WezboxPipeTestClient]::Exchange($pipeName, $pipeBadFrame.Bytes, $pipeBadFrame.Name)
        Assert ($pipeBadClient.Wait(5000)) "Server promptly closes $($pipeBadFrame.Name)"
        Assert ([string]::IsNullOrEmpty($pipeBadClient.GetAwaiter().GetResult())) "Invalid client receives no response: $($pipeBadFrame.Name)"
        Assert ($null -eq $pipeEvents.TakeRequest()) "Invalid client is not queued: $($pipeBadFrame.Name)"

        $pipeId++
        $pipeFrame = '{"request":' + $pipeId + ',"restart":true}'
        $pipeClient = [WezboxPipeTestClient]::Exchange($pipeName, $pipeEncoding.GetBytes($pipeFrame + "`n"),
            "valid request $pipeId after $($pipeBadFrame.Name)")
        $pipeRequest = Get-PipeTestRequest $pipeEvents
        Assert ($pipeRequest.Id -eq $pipeId -and $pipeRequest.Restart -and -not $pipeRequest.Hello) "Server accepts the next valid request after $($pipeBadFrame.Name)"
        $pipeReply = '{"request":' + $pipeId + ',"ok":true}'
        $pipeRequest.Complete($pipeReply)
        Assert ($pipeClient.Wait(5000)) 'Recovery response arrives within five seconds'
        Assert ($pipeClient.GetAwaiter().GetResult() -ceq ($pipeReply + "`n")) 'Recovery response retains framing and request id'
    }

    $pipeEarlyConnect = [WezboxPipeTestClient]::Connect($pipeName, 'early EOF before request frame')
    Assert ($pipeEarlyConnect.Wait(5000)) 'Early-EOF test client connects within five seconds'
    $pipeEarlyConnect.GetAwaiter().GetResult().Dispose()
    $pipeClient = [WezboxPipeTestClient]::Exchange($pipeName,
        $pipeEncoding.GetBytes("{`"request`":77}`n"), 'valid request after early client EOF')
    $pipeRequest = Get-PipeTestRequest $pipeEvents
    Assert ($pipeRequest.Id -eq 77) 'Client EOF before a request frame does not strand the server instance'
    $pipeRequest.Complete('{"request":77,"ok":true}')
    Assert ($pipeClient.Wait(5000)) 'Next response after early client EOF arrives within five seconds'
    Assert ($pipeClient.GetAwaiter().GetResult() -ceq "{`"request`":77,`"ok`":true}`n") 'Next response after early client EOF preserves its full frame'
    Assert ($null -eq $pipeEvents.TakeRequest()) 'Early client EOF queues no spurious request'
}
finally { $pipeEvents.Dispose() }
Assert-PipeTestReleased $pipeName

# Cover cancellation while accepting, reading a partial frame, and awaiting the
# PowerShell reply. Dispose itself runs off-thread so every wait stays bounded.
foreach ($pipeStage in @('accept', 'read', 'reply')) {
    $pipeName = New-PipeTestName
    $pipeEvents = [WezboxClientEvents]::new($pipeName)
    $pipeIdleClient = $null
    $pipePendingClient = $null
    try {
        if ($pipeStage -eq 'read') {
            $pipeConnect = [WezboxPipeTestClient]::Connect($pipeName, 'dispose during read')
            Assert ($pipeConnect.Wait(5000)) 'Silent test client connects within five seconds'
            $pipeIdleClient = $pipeConnect.GetAwaiter().GetResult()
        }
        elseif ($pipeStage -eq 'reply') {
            $pipePendingClient = [WezboxPipeTestClient]::Exchange($pipeName,
                $pipeEncoding.GetBytes("{`"request`":99}`n"), 'dispose during pending reply')
            $pipeRequest = Get-PipeTestRequest $pipeEvents
            Assert ($pipeRequest.Id -eq 99) 'Disposal test reaches the pending-response stage'
        }
        $pipeDispose = [WezboxPipeTestClient]::DisposeAsync($pipeEvents)
        Assert ($pipeDispose.Wait(3500)) "Disposal cancels the $pipeStage wait within 3.5 seconds"
        $pipeDispose.GetAwaiter().GetResult()
        if ($pipePendingClient) {
            Assert ($pipePendingClient.Wait(5000)) 'Disposal releases a client awaiting its response'
            Assert ([string]::IsNullOrEmpty($pipePendingClient.GetAwaiter().GetResult())) 'Disposal does not fabricate a successful response'
        }
        Assert-PipeTestReleased $pipeName
    }
    finally {
        if ($pipeIdleClient) { $pipeIdleClient.Dispose() }
        $pipeEvents.Dispose()
    }
}
Assert (($script:checks - $pipeChecksBefore) -gt 0) 'Named-pipe test selection executes positive checks'
