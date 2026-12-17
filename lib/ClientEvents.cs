using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

public sealed class WezboxPipeRequest
{
    public long Id { get; private set; }
    public bool Restart { get; private set; }
    public bool Hello { get; private set; }
    public int ClientPid { get; private set; }
    public int PeerPid { get; internal set; }
    public long Started { get; private set; }
    public string Socket { get; private set; }
    internal readonly TaskCompletionSource<string> Reply =
        new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);

    public static WezboxPipeRequest Parse(string text)
    {
        using (JsonDocument doc = JsonDocument.Parse(text))
        {
            JsonElement root = doc.RootElement;
            long id = root.GetProperty("request").GetInt64();
            if (id < 0) throw new InvalidDataException("Invalid request id.");
            var request = new WezboxPipeRequest { Id = id };
            JsonElement value;
            if (root.TryGetProperty("restart", out value)) request.Restart = value.GetBoolean();
            if (root.TryGetProperty("hello", out value)) request.Hello = value.GetBoolean();
            if (request.Hello)
            {
                if (id != 0) throw new InvalidDataException("Invalid hello request.");
                request.ClientPid = root.GetProperty("pid").GetInt32();
                request.Started = root.GetProperty("started").GetInt64();
                request.Socket = root.GetProperty("socket").GetString();
                if (request.ClientPid <= 0 || request.Started <= 0 ||
                    String.IsNullOrEmpty(request.Socket) || request.Socket.Length > 1024)
                    throw new InvalidDataException("Invalid bridge identity.");
            }
            else if (id == 0) throw new InvalidDataException("Missing hello request.");
            return request;
        }
    }

    public void Complete(string json)
    {
        if (json == null || json.Length > 4096 || json.Contains('\n') || json.Contains('\r'))
            throw new InvalidDataException("Invalid pipe response.");
        Reply.TrySetResult(json);
    }
}

// PowerShell remains the bootstrap; C# owns asynchronous IPC and process waits.
public sealed class WezboxClientEvents : IDisposable
{
    private readonly AutoResetEvent changed = new AutoResetEvent(false);
    private readonly ConcurrentQueue<WezboxPipeRequest> requests = new ConcurrentQueue<WezboxPipeRequest>();
    private readonly CancellationTokenSource stop = new CancellationTokenSource();
    private readonly Task server;
    private Process gui;
    private Process tunnel;
    private int disposed;
    private readonly int responseSeconds;
    private readonly bool requireBridgeIdentity;
    private readonly object bridgeLock = new object();
    private WezboxPipeRequest activeHello;
    private int bridgePid;
    private long bridgeStarted;
    private string bridgeSocket;
    public string PipeName { get; private set; }

    public WezboxClientEvents(string pipeName) : this(pipeName, 75, false) { }
    public WezboxClientEvents(string pipeName, int responseSeconds) : this(pipeName, responseSeconds, false) { }
    public WezboxClientEvents(string endpoint, int responseSeconds, bool requireBridgeIdentity)
    {
        if (responseSeconds < 75 || responseSeconds > 330) throw new ArgumentOutOfRangeException(nameof(responseSeconds));
        this.responseSeconds = responseSeconds;
        this.requireBridgeIdentity = requireBridgeIdentity;
        PipeName = endpoint;
        // Construct before starting the background loop so startup/access errors
        // fail the bootstrap rather than leave an invisible failed Task.
        NamedPipeServerStream first = NewServer();
        server = Serve(first);
    }

    private NamedPipeServerStream NewServer()
    {
        return new NamedPipeServerStream(PipeName, PipeDirection.InOut, 1,
            PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly | PipeOptions.FirstPipeInstance,
            4096, 4096);
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetNamedPipeClientProcessId(IntPtr pipe, out uint pid);

    [DllImport("libc", SetLastError = true)]
    private static extern int getsockopt(int socket, int level, int option, out int value, ref uint length);

    private static int GetPeerPid(NamedPipeServerStream pipe)
    {
        var handle = pipe.SafePipeHandle;
        bool held = false;
        try
        {
            handle.DangerousAddRef(ref held);
            IntPtr native = handle.DangerousGetHandle();
            if (RuntimeInformation.IsOSPlatform(OSPlatform.Windows))
            {
                uint pid;
                if (!GetNamedPipeClientProcessId(native, out pid) || pid == 0 || pid > Int32.MaxValue)
                    throw new IOException("Cannot observe pipe peer PID: " + Marshal.GetLastWin32Error());
                return (int)pid;
            }
            if (RuntimeInformation.IsOSPlatform(OSPlatform.OSX))
            {
                // On .NET 8 Unix this is the accepted socket FD, not a HANDLE
                // wrapper or the listener. It is borrowed and must never be closed.
                long fd = native.ToInt64();
                uint length = sizeof(int);
                int pid;
                if (fd < 0 || fd > Int32.MaxValue ||
                    getsockopt((int)fd, 0 /* SOL_LOCAL */, 2 /* LOCAL_PEERPID */, out pid, ref length) != 0 ||
                    length != sizeof(int) || pid <= 0)
                    throw new IOException("Cannot observe pipe peer PID: " + Marshal.GetLastWin32Error());
                return pid;
            }
            return 0;
        }
        finally { if (held) handle.DangerousRelease(); }
    }

    private static bool IsLiveIdentity(int pid, long started)
    {
        try
        {
            using (Process process = Process.GetProcessById(pid))
                return !process.HasExited && process.StartTime.ToUniversalTime().Ticks == started;
        }
        catch (Exception error) when (error is ArgumentException || error is InvalidOperationException ||
            error is System.ComponentModel.Win32Exception || error is NotSupportedException)
        {
            return false;
        }
    }

    // The caller must additionally authenticate the GUI parent and mux socket.
    // Only the exact hello currently being serviced can establish this binding.
    public bool BindBridge(WezboxPipeRequest request)
    {
        lock (bridgeLock)
        {
            if (Volatile.Read(ref disposed) != 0 || request == null || !request.Hello ||
                !Object.ReferenceEquals(activeHello, request) || request.Reply.Task.IsCompleted ||
                request.PeerPid <= 0 || request.ClientPid != request.PeerPid ||
                !IsLiveIdentity(request.PeerPid, request.Started)) return false;
            if (bridgePid != 0)
                return bridgePid == request.PeerPid && bridgeStarted == request.Started &&
                    String.Equals(bridgeSocket, request.Socket, StringComparison.Ordinal);
            bridgePid = request.PeerPid;
            bridgeStarted = request.Started;
            bridgeSocket = request.Socket;
            return true;
        }
    }

    private bool Authenticate(WezboxPipeRequest request)
    {
        lock (bridgeLock)
        {
            if (requireBridgeIdentity)
            {
                if (request.PeerPid <= 0) return false;
                if (request.Hello)
                {
                    if (request.ClientPid != request.PeerPid || !IsLiveIdentity(request.PeerPid, request.Started))
                        return false;
                    if (bridgePid != 0 && (bridgePid != request.PeerPid || bridgeStarted != request.Started ||
                        !String.Equals(bridgeSocket, request.Socket, StringComparison.Ordinal))) return false;
                }
                else if (bridgePid == 0 || bridgePid != request.PeerPid || !IsLiveIdentity(bridgePid, bridgeStarted))
                    return false;
            }
            if (request.Hello) activeHello = request;
            return true;
        }
    }

    internal static async Task<string> ReadFrame(Stream stream, CancellationToken token)
    {
        var bytes = new byte[4096];
        var one = new byte[1];
        int count = 0;
        while (count < bytes.Length)
        {
            if (await stream.ReadAsync(one, 0, 1, token).ConfigureAwait(false) == 0)
                throw new EndOfStreamException("Pipe closed before a complete message.");
            if (one[0] == 10) return new UTF8Encoding(false, true).GetString(bytes, 0, count);
            bytes[count++] = one[0];
        }
        throw new InvalidDataException("Pipe message exceeds 4096 bytes.");
    }

    internal static async Task WriteFrame(Stream stream, string text, CancellationToken token)
    {
        byte[] bytes = Encoding.UTF8.GetBytes(text + "\n");
        if (bytes.Length > 4096) throw new InvalidDataException("Pipe message too large.");
        await stream.WriteAsync(bytes, 0, bytes.Length, token).ConfigureAwait(false);
        await stream.FlushAsync(token).ConfigureAwait(false);
    }

    private async Task Serve(NamedPipeServerStream pipe)
    {
        using (pipe)
        {
            while (!stop.IsCancellationRequested)
            {
                WezboxPipeRequest request = null;
                bool accepted = false;
                try
                {
                    await pipe.WaitForConnectionAsync(stop.Token).ConfigureAwait(false);
                    accepted = true;
                    int peerPid = GetPeerPid(pipe);
                    // Each request uses a fresh connection. A client cannot hold
                    // the sole pipe instance forever without sending a frame.
                    using (var read = CancellationTokenSource.CreateLinkedTokenSource(stop.Token))
                    {
                        read.CancelAfter(TimeSpan.FromSeconds(5));
                        request = WezboxPipeRequest.Parse(await ReadFrame(pipe, read.Token).ConfigureAwait(false));
                        request.PeerPid = peerPid;
                    }
                    if (!Authenticate(request)) continue;
                    requests.Enqueue(request);
                    Signal();
                    using (var response = CancellationTokenSource.CreateLinkedTokenSource(stop.Token))
                    {
                        response.CancelAfter(TimeSpan.FromSeconds(responseSeconds));
                        string json = await request.Reply.Task.WaitAsync(response.Token).ConfigureAwait(false);
                        await WriteFrame(pipe, json, response.Token).ConfigureAwait(false);
                        // Disconnect discards unread buffered output on Windows.
                        // The client closes only after reading the complete LF
                        // frame; wait for that EOF before reusing this pipe handle.
                        using (var drain = CancellationTokenSource.CreateLinkedTokenSource(stop.Token))
                        {
                            drain.CancelAfter(TimeSpan.FromSeconds(5));
                            await pipe.ReadAsync(new byte[1], 0, 1, drain.Token).ConfigureAwait(false);
                        }
                    }
                }
                catch (Exception error) when (error is IOException || error is InvalidDataException || error is OperationCanceledException ||
                    error is JsonException || error is InvalidOperationException ||
                    error is FormatException || error is KeyNotFoundException || error is OverflowException ||
                    error is DecoderFallbackException)
                {
                    // A broken/malformed client never terminates the supervisor.
                }
                finally
                {
                    lock (bridgeLock)
                    {
                        if (Object.ReferenceEquals(activeHello, request)) activeHello = null;
                        if (request != null) request.Reply.TrySetCanceled();
                    }
                    // ReadAsync may mark IsConnected=false on early client EOF,
                    // but the accepted Windows pipe still needs Disconnect before
                    // WaitForConnection can accept its next client.
                    if (accepted) pipe.Disconnect();
                }
            }
        }
    }

    private void Signal()
    {
        if (Volatile.Read(ref disposed) != 0) return;
        try { changed.Set(); } catch (ObjectDisposedException) { }
    }

    private void OnExit(object sender, EventArgs e) { Signal(); }
    public WezboxPipeRequest TakeRequest()
    {
        WezboxPipeRequest value;
        return requests.TryDequeue(out value) ? value : null;
    }
    public void ObserveGui(Process value) { Observe(ref gui, value); }
    public void ObserveTunnel(Process value) { Observe(ref tunnel, value); }
    private void Observe(ref Process current, Process value)
    {
        if (current != null) current.Exited -= OnExit;
        current = value;
        if (value == null) return;
        value.EnableRaisingEvents = true;
        value.Exited += OnExit;
        if (value.HasExited) Signal();
    }
    public void Wait() { changed.WaitOne(); }
    public void Dispose()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) return;
        stop.Cancel();
        if (gui != null) gui.Exited -= OnExit;
        if (tunnel != null) tunnel.Exited -= OnExit;
        try { server.GetAwaiter().GetResult(); } catch (OperationCanceledException) { }
        changed.Dispose();
        stop.Dispose();
    }
}

// Runs inside the local Connection pane, not in a GUI callback. Pane stdin
// carries requests; OSC 1337 user variables deliver asynchronous GUI events.
public static class WezboxPipeBridge
{
    private static string Exchange(string pipeName, string request, int responseSeconds)
    {
        using (var pipe = new NamedPipeClientStream(".", pipeName, PipeDirection.InOut,
            PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly))
        using (var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(responseSeconds)))
        {
            pipe.ConnectAsync(3000, timeout.Token).GetAwaiter().GetResult();
            WezboxClientEvents.WriteFrame(pipe, request, timeout.Token).GetAwaiter().GetResult();
            return WezboxClientEvents.ReadFrame(pipe, timeout.Token).GetAwaiter().GetResult();
        }
    }

    private static void Emit(string json)
    {
        Console.Write("\x1b]1337;SetUserVar=wezbox_result=" +
            Convert.ToBase64String(Encoding.UTF8.GetBytes(json)) + "\a");
        Console.Out.Flush();
    }

    private static bool IsLiveOwner(int ownerPid, long ownerStarted)
    {
        if (ownerPid <= 0 || ownerStarted <= 0) return false;
        try
        {
            // Never retain a Process object's cached StartTime across observations.
            using (Process owner = Process.GetProcessById(ownerPid))
                return !owner.HasExited && owner.StartTime.ToUniversalTime().Ticks == ownerStarted;
        }
        catch (Exception) { return false; }
    }

    public static void RunOwned(string endpoint, string socket, int responseSeconds, int ownerPid, long ownerStarted)
    {
        if (responseSeconds < 80 || responseSeconds > 340) throw new ArgumentOutOfRangeException(nameof(responseSeconds));
        if (!IsLiveOwner(ownerPid, ownerStarted))
        {
            Environment.Exit(1);
            return;
        }
        using (var stopOwner = new CancellationTokenSource())
        {
            // This must run independently of both the pipe exchange and pane stdin:
            // the status PTY can have its own session after the GUI has disappeared.
            Task monitor = Task.Run(async () =>
            {
                while (!stopOwner.IsCancellationRequested)
                {
                    if (!IsLiveOwner(ownerPid, ownerStarted))
                    {
                        if (!stopOwner.IsCancellationRequested) Environment.Exit(1);
                        return;
                    }
                    await Task.Delay(250, stopOwner.Token).ConfigureAwait(false);
                }
            });
            try { Run(endpoint, socket, responseSeconds); }
            finally
            {
                stopOwner.Cancel();
                try { monitor.GetAwaiter().GetResult(); }
                catch (OperationCanceledException) { }
            }
        }
    }

    public static void Run(string pipeName, string socket) { Run(pipeName, socket, 80); }
    public static void Run(string pipeName, string socket, int responseSeconds)
    {
        if (responseSeconds < 80 || responseSeconds > 340) throw new ArgumentOutOfRangeException(nameof(responseSeconds));
        Process self = Process.GetCurrentProcess();
        string next = JsonSerializer.Serialize(new { request = 0, hello = true,
            pid = self.Id, started = self.StartTime.ToUniversalTime().Ticks, socket = socket });
        while (next != null)
        {
            long id = 0;
            try
            {
                WezboxPipeRequest request = WezboxPipeRequest.Parse(next);
                id = request.Id;
                Emit(Exchange(pipeName, next, responseSeconds));
            }
            catch (Exception error) when (error is IOException || error is InvalidDataException || error is TimeoutException ||
                error is OperationCanceledException || error is JsonException ||
                error is InvalidOperationException || error is FormatException ||
                error is KeyNotFoundException || error is OverflowException || error is DecoderFallbackException)
            {
                Emit(JsonSerializer.Serialize(new { request = id, ok = false,
                    error = "Local connection helper is unavailable or received an invalid message." }));
            }
            // GUI generates tiny frames; cap accidental pasted input too.
            next = ReadConsoleFrame();
        }
    }

    private static string ReadConsoleFrame()
    {
        var line = new StringBuilder();
        bool oversized = false;
        int c;
        while ((c = Console.Read()) >= 0)
        {
            if (c == '\r') continue;
            if (c == '\n') return oversized ? "{}" : line.ToString();
            if (line.Length < 4096) line.Append((char)c); else oversized = true;
        }
        return null;
    }
}
