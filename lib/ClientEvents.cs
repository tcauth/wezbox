using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Globalization;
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
    public bool Takeover { get; private set; }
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
            if (root.TryGetProperty("takeover", out value)) request.Takeover = value.GetBoolean();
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
    private readonly Task notificationServer;
    private TaskCompletionSource<bool> notificationChanged = NewNotificationSignal();
    private bool displaced;
    private long notificationRevision;
    public Action OwnershipChangedCallback { get; private set; }
    public string NotificationPipeName { get; private set; }

    private static TaskCompletionSource<bool> NewNotificationSignal()
    {
        return new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
    }

    public void NotifyDisplaced() { SetDisplaced(true); }
    public void ClearDisplaced() { SetDisplaced(false); }
    private void SetDisplaced(bool value)
    {
        lock (bridgeLock)
        {
            if (Volatile.Read(ref disposed) != 0 || displaced == value) return;
            displaced = value;
            notificationRevision++;
            TaskCompletionSource<bool> previous = notificationChanged;
            notificationChanged = NewNotificationSignal();
            previous.TrySetResult(true);
        }
    }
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
        NotificationPipeName = GetNotificationPipeName(endpoint);
        OwnershipChangedCallback = Signal;
        // Construct both before background work so endpoint errors fail startup.
        NamedPipeServerStream first = NewServer(PipeName);
        NamedPipeServerStream notifications;
        try { notifications = NewServer(NotificationPipeName); }
        catch { first.Dispose(); throw; }
        server = Serve(first);
        notificationServer = ServeNotifications(notifications);
    }

    public static string GetNotificationPipeName(string endpoint)
    {
        if (String.IsNullOrEmpty(endpoint)) throw new ArgumentException("Missing pipe endpoint.", nameof(endpoint));
        string name = endpoint + "-notify";
        // Darwin sockaddr_un.sun_path includes the terminating NUL. Keep the
        // sibling inside the same private directory; never fall back to /tmp.
        if (RuntimeInformation.IsOSPlatform(OSPlatform.OSX) && Encoding.UTF8.GetByteCount(name) >= 104)
            throw new ArgumentException("Notification pipe endpoint is too long.", nameof(endpoint));
        return name;
    }

    private NamedPipeServerStream NewServer(string endpoint)
    {
        return new NamedPipeServerStream(endpoint, PipeDirection.InOut, 1,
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

    private async Task ServeNotifications(NamedPipeServerStream pipe)
    {
        using (pipe)
        {
            while (!stop.IsCancellationRequested)
            {
                bool accepted = false;
                try
                {
                    await pipe.WaitForConnectionAsync(stop.Token).ConfigureAwait(false);
                    accepted = true;
                    WezboxPipeRequest hello;
                    using (var read = CancellationTokenSource.CreateLinkedTokenSource(stop.Token))
                    {
                        read.CancelAfter(TimeSpan.FromSeconds(5));
                        hello = WezboxPipeRequest.Parse(await ReadFrame(pipe, read.Token).ConfigureAwait(false));
                        hello.PeerPid = GetPeerPid(pipe);
                    }
                    lock (bridgeLock)
                    {
                        if (!hello.Hello || bridgePid == 0 || hello.PeerPid != bridgePid || hello.ClientPid != bridgePid ||
                            hello.Started != bridgeStarted || !String.Equals(hello.Socket, bridgeSocket, StringComparison.Ordinal) ||
                            !IsLiveIdentity(bridgePid, bridgeStarted)) continue;
                    }
                    // Read waits only for EOF/invalid additional input. A notification
                    // connection cannot enqueue recovery or takeover requests.
                    Task<int> closed = pipe.ReadAsync(new byte[1], 0, 1, stop.Token);
                    long sent = -1;
                    while (!stop.IsCancellationRequested)
                    {
                        Task changedTask;
                        bool current;
                        long revision;
                        lock (bridgeLock)
                        {
                            current = displaced;
                            revision = notificationRevision;
                            changedTask = notificationChanged.Task;
                        }
                        if (sent != revision)
                        {
                            await WriteFrame(pipe, JsonSerializer.Serialize(new { displaced = current, revision = revision }), stop.Token).ConfigureAwait(false);
                            sent = revision;
                        }
                        if (await Task.WhenAny(closed, changedTask).ConfigureAwait(false) == closed) break;
                    }
                }
                catch (Exception error) when (error is IOException || error is OperationCanceledException || error is JsonException ||
                    error is ArgumentException || error is InvalidOperationException || error is KeyNotFoundException ||
                    error is FormatException || error is OverflowException || error is DecoderFallbackException)
                {
                    // Malformed/unbound peers do not consume the latched event.
                }
                finally { if (accepted) pipe.Disconnect(); }
            }
        }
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
                        lock (bridgeLock)
                        {
                            // Preserve legacy byte-for-byte replies until ownership
                            // state first changes. Revisions order push vs reply races.
                            if (notificationRevision > 0)
                            {
                                using (JsonDocument reply = JsonDocument.Parse(json))
                                {
                                    var fields = new Dictionary<string, object>();
                                    foreach (JsonProperty property in reply.RootElement.EnumerateObject())
                                        fields[property.Name] = property.Value.Clone();
                                    fields["ownershipRevision"] = notificationRevision;
                                    fields["displaced"] = displaced;
                                    json = JsonSerializer.Serialize(fields);
                                }
                            }
                        }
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
        try { notificationServer.GetAwaiter().GetResult(); } catch (OperationCanceledException) { }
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

    private static void Emit(string json, WezboxConnectionStatus status)
    {
        // Separate capabilities keep config reloads compatible with pre-banner
        // and banner-only bridges that cannot consume resize refresh frames.
        status.WriteControl("\x1b]1337;SetUserVar=wezbox_banner=MQ==\a" +
            "\x1b]1337;SetUserVar=wezbox_refresh=MQ==\a" +
            "\x1b]1337;SetUserVar=wezbox_result=" +
            Convert.ToBase64String(Encoding.UTF8.GetBytes(json)) + "\a");
    }

    private sealed class BridgeTransport
    {
        private readonly object gate = new object();
        private readonly WezboxConnectionStatus status;
        private bool displaced;
        private long revision = -1;
        public BridgeTransport(WezboxConnectionStatus status) { this.status = status; }
        public void Set(string state)
        {
            lock (gate) { status.Set(displaced ? "DISPLACED" : state); }
        }
        public void Displaced(bool value, long nextRevision)
        {
            lock (gate)
            {
                if (nextRevision < revision) return;
                revision = nextRevision;
                displaced = value;
                if (!value) return;
                status.Set("DISPLACED");
                string token = nextRevision.ToString(CultureInfo.InvariantCulture);
                status.WriteControl("\x1b]1337;SetUserVar=wezbox_displaced=" +
                    Convert.ToBase64String(Encoding.UTF8.GetBytes(token)) + "\a");
            }
        }
    }

    private static async Task WatchNotifications(string endpoint, string hello, BridgeTransport transport, CancellationToken token)
    {
        try
        {
            using (var pipe = new NamedPipeClientStream(".", WezboxClientEvents.GetNotificationPipeName(endpoint),
                PipeDirection.InOut, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly))
            {
                await pipe.ConnectAsync(3000, token).ConfigureAwait(false);
                await WezboxClientEvents.WriteFrame(pipe, hello, token).ConfigureAwait(false);
                while (!token.IsCancellationRequested)
                {
                    string text = await WezboxClientEvents.ReadFrame(pipe, token).ConfigureAwait(false);
                    using (JsonDocument frame = JsonDocument.Parse(text))
                    {
                        JsonElement value, revision;
                        if (frame.RootElement.TryGetProperty("displaced", out value) &&
                            frame.RootElement.TryGetProperty("revision", out revision) &&
                            revision.ValueKind == JsonValueKind.Number && revision.TryGetInt64(out long number) && number >= 0 &&
                            (value.ValueKind == JsonValueKind.True || value.ValueKind == JsonValueKind.False))
                            transport.Displaced(value.GetBoolean(), number);
                    }
                }
            }
        }
        catch (Exception error) when (error is IOException || error is TimeoutException || error is OperationCanceledException ||
            error is JsonException || error is ArgumentException || error is InvalidOperationException || error is DecoderFallbackException)
        {
            // Notification failure cannot manufacture a claim or clear a GUI latch.
        }
    }

    private static Process OpenOwner(int ownerPid, long ownerStarted)
    {
        if (ownerPid <= 0 || ownerStarted <= 0) return null;
        Process owner = null;
        try
        {
            owner = Process.GetProcessById(ownerPid);
            // Pin this process identity before validating it. Keep the same handle
            // for the exit wait rather than reopening a possibly reused PID.
            _ = owner.SafeHandle;
            if (!owner.HasExited && owner.StartTime.ToUniversalTime().Ticks == ownerStarted)
                return owner;
        }
        catch (Exception) { /* An unverifiable owner must never allow an unowned run. */ }
        if (owner != null) owner.Dispose();
        return null;
    }

    private static async Task WatchOwner(Process owner, CancellationToken token)
    {
        try
        {
            await owner.WaitForExitAsync(token).ConfigureAwait(false);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
        catch (Exception)
        {
            // Losing the ability to watch the validated owner is fail-closed too.
        }
        if (!token.IsCancellationRequested) Environment.Exit(1);
    }

    public static void RunOwned(string endpoint, string socket, int responseSeconds, int ownerPid, long ownerStarted)
    {
        RunOwned(endpoint, socket, responseSeconds, ownerPid, ownerStarted, "Wezbox");
    }

    public static void RunOwned(string endpoint, string socket, int responseSeconds, int ownerPid, long ownerStarted, string name)
    {
        if (responseSeconds < 80 || responseSeconds > 340) throw new ArgumentOutOfRangeException(nameof(responseSeconds));
        using (Process owner = OpenOwner(ownerPid, ownerStarted))
        {
            if (owner == null)
            {
                Environment.Exit(1);
                return;
            }
            using (var stopOwner = new CancellationTokenSource())
            {
                // Independent of pipe exchange and pane stdin: the status PTY
                // can have its own session after the GUI has disappeared.
                Task monitor = WatchOwner(owner, stopOwner.Token);
                try { Run(endpoint, socket, responseSeconds, name); }
                finally
                {
                    stopOwner.Cancel();
                    monitor.GetAwaiter().GetResult();
                }
            }
        }
    }

    public static void Run(string pipeName, string socket) { Run(pipeName, socket, 80); }
    public static void Run(string pipeName, string socket, int responseSeconds)
    {
        Run(pipeName, socket, responseSeconds, "Wezbox");
    }

    public static void Run(string pipeName, string socket, int responseSeconds, string name)
    {
        if (responseSeconds < 80 || responseSeconds > 340) throw new ArgumentOutOfRangeException(nameof(responseSeconds));
        using (var status = new WezboxConnectionStatus(name))
        {
            // Lua writes machine frames into the local PTY. Do not echo those
            // frames as scrolling JSON; restore the original console mode on exit.
            Action restoreInput = DisableInputEcho();
            try { RunLoop(pipeName, socket, responseSeconds, status); }
            finally { restoreInput(); }
        }
    }

    private static void RunLoop(string pipeName, string socket, int responseSeconds, WezboxConnectionStatus status)
    {
        using (Process self = Process.GetCurrentProcess())
        using (var stopNotifications = new CancellationTokenSource())
        {
            string hello = JsonSerializer.Serialize(new { request = 0, hello = true,
                pid = self.Id, started = self.StartTime.ToUniversalTime().Ticks, socket = socket });
            string next = hello;
            var transport = new BridgeTransport(status);
            Task notifications = null;
            try
            {
            while (next != null)
            {
                long id = 0;
                try
                {
                    using (JsonDocument frame = JsonDocument.Parse(next))
                    {
                        JsonElement display;
                        JsonElement refresh;
                        bool hasStatus = frame.RootElement.TryGetProperty("status", out display);
                        bool hasRefresh = frame.RootElement.TryGetProperty("refresh", out refresh);
                        if (hasStatus || hasRefresh)
                        {
                            // Presentation-only notifications never reach the pipe,
                            // complete a request, or affect reconnect/backoff state.
                            if (hasStatus && display.ValueKind == JsonValueKind.String)
                            {
                                try { transport.Set(display.GetString()); }
                                catch (ArgumentException) { /* Ignore unknown display states. */ }
                            }
                            if (hasRefresh && refresh.ValueKind == JsonValueKind.True) status.Refresh();
                            next = ReadConsoleFrame();
                            continue;
                        }
                    }
                    WezboxPipeRequest request = WezboxPipeRequest.Parse(next);
                    id = request.Id;
                    if (!request.Hello) transport.Set("CONNECTING");
                    // Forward only the parsed local schema, not arbitrary fields
                    // from pane stdin. No OSC event can invoke this local action.
                    string outgoing = request.Hello ? hello : JsonSerializer.Serialize(new {
                        request = request.Id, restart = request.Restart, takeover = request.Takeover });
                    string result = Exchange(pipeName, outgoing, responseSeconds);
                    using (JsonDocument reply = JsonDocument.Parse(result))
                    {
                        JsonElement ok, displaced, revision;
                        bool succeeded = reply.RootElement.TryGetProperty("ok", out ok) && ok.ValueKind == JsonValueKind.True;
                        long number = reply.RootElement.TryGetProperty("ownershipRevision", out revision) &&
                            revision.TryGetInt64(out long parsedRevision) ? parsedRevision : 0;
                        if (reply.RootElement.TryGetProperty("displaced", out displaced) && displaced.ValueKind == JsonValueKind.True)
                            transport.Displaced(true, number);
                        else if (succeeded && request.Takeover) transport.Displaced(false, number);
                        else if (!succeeded) transport.Set("RETRYING");
                        if (request.Hello && succeeded && notifications == null)
                            notifications = WatchNotifications(pipeName, hello, transport, stopNotifications.Token);
                    }
                    // READY is reported by Lua only after actual domain attachment.
                    Emit(result, status);
                }
                catch (Exception error) when (error is IOException || error is InvalidDataException || error is TimeoutException ||
                    error is OperationCanceledException || error is JsonException || error is ArgumentException ||
                    error is InvalidOperationException || error is FormatException ||
                    error is KeyNotFoundException || error is OverflowException || error is DecoderFallbackException)
                {
                    transport.Set("RETRYING");
                    Emit(JsonSerializer.Serialize(new { request = id, ok = false,
                        error = "Local connection helper is unavailable or received an invalid message." }), status);
                }
                // GUI generates tiny frames; cap accidental pasted input too.
                next = ReadConsoleFrame();
            }
            }
            finally
            {
                stopNotifications.Cancel();
                if (notifications != null) notifications.GetAwaiter().GetResult();
            }
        }
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr GetStdHandle(int handle);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetConsoleMode(IntPtr handle, out uint mode);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetConsoleMode(IntPtr handle, uint mode);

    private static Action DisableInputEcho()
    {
        if (RuntimeInformation.IsOSPlatform(OSPlatform.Windows))
        {
            IntPtr input = GetStdHandle(-10);
            uint mode;
            if (GetConsoleMode(input, out mode) && SetConsoleMode(input, mode & ~4u))
                return () => { SetConsoleMode(input, mode); };
        }
        else if (!Console.IsInputRedirected)
        {
            // stty is a local terminal operation, never a remote shell command.
            // Preserve its exact flags rather than assuming echo was enabled.
            string saved = TerminalMode("-g");
            if (!String.IsNullOrWhiteSpace(saved) && TerminalMode("-echo") != null)
                return () => { TerminalMode(saved.Trim()); };
        }
        return () => { };
    }

    private static string TerminalMode(string argument)
    {
        try
        {
            var info = new ProcessStartInfo("/bin/stty") { UseShellExecute = false,
                RedirectStandardOutput = true, RedirectStandardError = true };
            info.ArgumentList.Add(argument);
            using (Process process = Process.Start(info))
            {
                string output = process.StandardOutput.ReadToEnd();
                process.StandardError.ReadToEnd();
                return process.WaitForExit(2000) && process.ExitCode == 0 ? output : null;
            }
        }
        catch (Exception) { return null; }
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

// Owns only the local Connection pane; transport and stdin remain with the bridge.
public sealed class WezboxConnectionStatus : IDisposable
{
    private const int MaximumTextWidth = 240;
    private readonly object gate = new object();
    private readonly string name;
    private readonly bool interactive;
    private Thread renderer;
    private string state = "WAITING";
    private bool disposed;
    private bool outputFailed;
    private bool ownsScreen;
    private long renderRequested = 1;
    private long renderCompleted;

    public WezboxConnectionStatus(string name)
    {
        this.name = SanitizeName(name);
        try { interactive = !Console.IsOutputRedirected; }
        catch (Exception) { return; }
        if (!interactive) return;

        try
        {
            renderer = new Thread(RenderLoop);
            renderer.IsBackground = true;
            renderer.Name = "WezBox connection status";
            renderer.Start();
        }
        catch (Exception)
        {
            // A status display must never prevent the connection from starting.
            renderer = null;
        }
    }

    public void Set(string state)
    {
        string next = NormalizeState(state);
        lock (gate)
        {
            if (disposed || this.state == next) return;
            this.state = next;
            unchecked { renderRequested++; }
            Monitor.PulseAll(gate);
        }
    }

    // GUI resize notifications are presentation-only. Count requests, not states:
    // resizing back to the same dimensions must still repair terminal reflow.
    public void Refresh()
    {
        lock (gate)
        {
            if (disposed) return;
            unchecked { renderRequested++; }
            Monitor.PulseAll(gate);
        }
    }

    // The bridge supplies a complete OSC sequence, not banner text. Keep it intact
    // and under the same lock as an entire redraw (including its escape sequences).
    public void WriteControl(string text)
    {
        if (String.IsNullOrEmpty(text)) return;
        lock (gate)
        {
            // A failed banner (for example, unavailable viewport information)
            // must not suppress later bridge controls on a still-writable stream.
            if (disposed || !interactive) return;
            try
            {
                Console.Write(text);
                Console.Out.Flush();
            }
            catch (Exception)
            {
                outputFailed = true;
                Monitor.PulseAll(gate);
            }
        }
    }

    // Pure, bounded ASCII layout. Reserve the final column on every row, even
    // when it is the only column, so writing a frame never arms terminal autowrap.
    public static string[] GetFrame(string name, string state, int columns, int rows)
    {
        string normalized = NormalizeState(state);
        if (columns <= 1 || rows <= 0) return new string[0];
        int width = Math.Min(columns - 1, MaximumTextWidth);
        string heading = "[" + normalized + "] WezBox - " + SanitizeName(name);
        string hint;
        switch (normalized)
        {
            case "CONNECTING": hint = "Opening the remote terminal..."; break;
            case "RETRYING": hint = "Connection interrupted. Retrying automatically..."; break;
            case "READY": hint = "Connected. Use the remote terminal pane."; break;
            case "OFFLINE": hint = "Connection is offline. Reconnect to try again."; break;
            default: hint = "Waiting for the remote connection."; break;
        }
        if (normalized == "DISPLACED")
        {
            heading = "Disconnected because another client signed in.";
            hint = "Ctrl+Shift+R: reconnect (confirmation required).";
        }
        if (rows == 1) return new string[] { Truncate(heading, width) };
        return new string[] { Truncate(heading, width), Truncate(hint, width) };
    }

    private static string NormalizeState(string value)
    {
        string candidate = value == null ? null : value.Trim();
        if (String.Equals(candidate, "WAITING", StringComparison.OrdinalIgnoreCase)) return "WAITING";
        if (String.Equals(candidate, "CONNECTING", StringComparison.OrdinalIgnoreCase)) return "CONNECTING";
        if (String.Equals(candidate, "RETRYING", StringComparison.OrdinalIgnoreCase)) return "RETRYING";
        if (String.Equals(candidate, "READY", StringComparison.OrdinalIgnoreCase)) return "READY";
        if (String.Equals(candidate, "OFFLINE", StringComparison.OrdinalIgnoreCase)) return "OFFLINE";
        if (String.Equals(candidate, "DISPLACED", StringComparison.OrdinalIgnoreCase)) return "DISPLACED";
        throw new ArgumentException("Unknown connection state.", "state");
    }

    private static string SanitizeName(string value)
    {
        if (String.IsNullOrEmpty(value)) return "connection";
        int length = Math.Min(value.Length, MaximumTextWidth);
        var result = new StringBuilder(length);
        for (int i = 0; i < length; i++)
        {
            char ch = value[i];
            result.Append(ch >= ' ' && ch <= '~' ? ch : '?');
        }
        string safe = result.ToString().Trim();
        return safe.Length == 0 ? "connection" : safe;
    }

    private static string Truncate(string value, int width)
    {
        if (value.Length <= width) return value;
        if (width <= 3) return value.Substring(0, width);
        return value.Substring(0, width - 3) + "...";
    }

    private void RenderLoop()
    {
        try
        {
            lock (gate)
            {
                while (!disposed && !outputFailed)
                {
                    while (!disposed && !outputFailed && renderCompleted == renderRequested)
                        Monitor.Wait(gate);
                    if (disposed || outputFailed) break;
                    // Consume under gate so a Refresh cannot be lost between the
                    // render and the indefinite wait, even when state is unchanged.
                    long request = renderRequested;
                    Render();
                    renderCompleted = request;
                }
            }
        }
        catch (Exception)
        {
            // Console access may fail when a pane closes. Do not fault the bridge
            // or let an unhandled background exception terminate PowerShell.
            lock (gate) { outputFailed = true; }
        }
        finally
        {
            lock (gate) { RestoreConsole(); }
        }
    }

    // Called only under gate. No newline, relative movement or scroll operation.
    private void Render()
    {
        int columns = Console.WindowWidth;
        int rows = Console.WindowHeight;
        if (columns <= 0 || rows <= 0) return;

        string[] frame = GetFrame(name, state, columns, rows);
        var text = new StringBuilder(768);
        if (!ownsScreen)
        {
            // Disable wrapping as additional protection against a resize between
            // measuring the viewport and writing. Mark ownership before any I/O
            // so even a partial write gets a best-effort cleanup.
            text.Append("\x1b[?1049h\x1b[?25l\x1b[?7l");
            ownsScreen = true;
        }
        // ConPTY can move rows into scrollback when its viewport shrinks,
        // even in the alternate screen. This pane owns that history as well.
        text.Append("\x1b[H\x1b[2J\x1b[3J");
        for (int i = 0; i < frame.Length; i++)
        {
            text.Append("\x1b[");
            text.Append((i + 1).ToString(CultureInfo.InvariantCulture));
            text.Append(";1H");
            text.Append(frame[i]);
        }
        text.Append("\x1b[H");
        Console.Write(text.ToString());
        Console.Out.Flush();
    }

    private void RestoreConsole()
    {
        if (!ownsScreen) return;
        ownsScreen = false;
        try
        {
            Console.Write("\x1b[?1049l\x1b[?7h\x1b[?25h");
            Console.Out.Flush();
        }
        catch (Exception) { /* The output handle may already have closed. */ }
    }

    public void Dispose()
    {
        Thread thread;
        lock (gate)
        {
            if (disposed) return;
            disposed = true;
            thread = renderer;
            Monitor.PulseAll(gate);
        }
        // Never join while holding gate: the worker needs it for restoration.
        if (thread != null && thread != Thread.CurrentThread)
        {
            try { thread.Join(); }
            catch (ThreadStateException) { }
        }
    }
}
