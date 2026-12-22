using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

// Transition-only, bounded diagnostics: no terminal contents, addresses, tokens,
// certificates or exception messages. Diagnostics must never break transport.
public static class WezboxDiagnostics
{
    private static readonly object gate = new object();
    private static string path;
    public static void Configure(string file) { lock (gate) { path = file; } }
    public static void Write(string kind, string reason, int value = 0)
    {
        lock (gate)
        {
            if (path == null) return;
            try
            {
                if (File.Exists(path) && new FileInfo(path).Length >= 1024 * 1024)
                    File.Move(path, path + ".1", true);
                File.AppendAllText(path, JsonSerializer.Serialize(new {
                    time = DateTimeOffset.UtcNow.ToString("o"), kind, reason, value
                }) + "\n");
            }
            catch (Exception) { }
        }
    }
}

// Event subscriptions do not hold Windows awake or poll the network. Recovery
// consults this gate on demand; an OS resume/network event starts a short grace.
public sealed class WezboxEnvironment : IDisposable
{
    private readonly object gate = new object();
    private bool suspended;
    private DateTimeOffset readyAfter;
    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    private delegate uint PowerCallback(IntPtr context, uint kind, IntPtr setting);
    [StructLayout(LayoutKind.Sequential)]
    private struct PowerSubscription { public PowerCallback Callback; public IntPtr Context; }
    [DllImport("powrprof.dll", SetLastError = true)]
    private static extern uint PowerRegisterSuspendResumeNotification(uint flags, ref PowerSubscription recipient, out IntPtr handle);
    [DllImport("powrprof.dll")]
    private static extern uint PowerUnregisterSuspendResumeNotification(IntPtr handle);
    private readonly PowerCallback powerHandler;
    private IntPtr powerHandle;

    public WezboxEnvironment()
    {
        try { NetworkChange.NetworkAvailabilityChanged += OnNetwork; }
        catch (Exception) { WezboxDiagnostics.Write("environment", "network-availability-events-unavailable"); }
        try { NetworkChange.NetworkAddressChanged += OnAddress; }
        catch (Exception) { WezboxDiagnostics.Write("environment", "network-address-events-unavailable"); }
        if (!RuntimeInformation.IsOSPlatform(OSPlatform.Windows)) return;
        try
        {
            powerHandler = OnPower;
            var subscription = new PowerSubscription { Callback = powerHandler };
            if (PowerRegisterSuspendResumeNotification(2, ref subscription, out powerHandle) != 0)
                WezboxDiagnostics.Write("environment", "power-events-unavailable");
        }
        catch (Exception) { WezboxDiagnostics.Write("environment", "power-events-unavailable"); }
    }
    private void Grace(string reason)
    {
        lock (gate) { readyAfter = DateTimeOffset.UtcNow.AddSeconds(5); }
        WezboxDiagnostics.Write("environment", reason);
    }
    private void OnNetwork(object sender, NetworkAvailabilityEventArgs e) { Grace(e.IsAvailable ? "network-up" : "network-down"); }
    private void OnAddress(object sender, EventArgs e) { Grace("network-address-changed"); }
    private uint OnPower(IntPtr context, uint kind, IntPtr setting)
    {
        // PBT_APMSUSPEND=4, RESUMECRITICAL=6, RESUMESUSPEND=7,
        // RESUMEAUTOMATIC=18. Callback does not access PowerShell or GUI state.
        if (kind != 4 && kind != 6 && kind != 7 && kind != 18) return 0;
        lock (gate)
        {
            suspended = kind == 4;
            if (!suspended) readyAfter = DateTimeOffset.UtcNow.AddSeconds(5);
        }
        WezboxDiagnostics.Write("environment", kind == 4 ? "power-suspend" : "power-resume");
        return 0;
    }
    public bool CanRecover
    {
        get
        {
            lock (gate) { if (suspended || DateTimeOffset.UtcNow < readyAfter) return false; }
            try { return NetworkInterface.GetIsNetworkAvailable(); }
            // An unsupported observation is not proof of no network. Ordinary
            // bounded foreground connection attempts remain the fallback.
            catch (Exception) { return true; }
        }
    }
    public void Dispose()
    {
        try { NetworkChange.NetworkAvailabilityChanged -= OnNetwork; } catch (Exception) { }
        try { NetworkChange.NetworkAddressChanged -= OnAddress; } catch (Exception) { }
        if (powerHandle != IntPtr.Zero) PowerUnregisterSuspendResumeNotification(powerHandle);
        GC.KeepAlive(powerHandler);
    }
}

// Observe provider output without polling or persisting raw log contents. Event
// timestamps are local observation time, not necessarily the failure's onset.
public sealed class WezboxTunnelLogObserver : IDisposable
{
    private readonly object gate = new object();
    private readonly string path;
    private readonly FileSystemWatcher watcher;
    private long position;
    private string partial = "";
    private bool disposed;
    public WezboxTunnelLogObserver(string file)
    {
        path = file;
        if (File.Exists(file)) position = new FileInfo(file).Length;
        watcher = new FileSystemWatcher(Path.GetDirectoryName(file), Path.GetFileName(file));
        watcher.NotifyFilter = NotifyFilters.LastWrite | NotifyFilters.Size | NotifyFilters.FileName;
        watcher.Changed += Changed;
        watcher.Created += Changed;
        watcher.Error += Error;
        try { watcher.EnableRaisingEvents = true; }
        catch { watcher.Dispose(); throw; }
        ReadChanges();
    }
    private void Error(object sender, ErrorEventArgs e) { WezboxDiagnostics.Write("relay", "log-watch-overflow"); }
    private void Changed(object sender, FileSystemEventArgs e) { ReadChanges(); }
    public void ReadChanges()
    {
        lock (gate)
        {
            if (disposed) return;
            try
            {
                using (var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                {
                    if (stream.Length < position) { position = 0; partial = ""; }
                    stream.Position = position;
                    // Bound processing per notification; provider output is ASCII
                    // for these markers. Do not retain arbitrary stack traces.
                    var bytes = new byte[65536];
                    int count = stream.Read(bytes, 0, bytes.Length);
                    position = stream.Position;
                    string text = partial + System.Text.Encoding.UTF8.GetString(bytes, 0, count);
                    string[] lines = text.Split('\n');
                    partial = lines[lines.Length - 1];
                    if (partial.Length > 4096) partial = "";
                    for (int i = 0; i < lines.Length - 1; i++)
                    {
                        string line = lines[i];
                        string reason = line.Contains("Connection to client tunnel relay restored") ? "restored" :
                            line.Contains("Connection lost") || line.Contains("Reason: ConnectionLost") ? "connection-lost" :
                            line.Contains("Socket closed prematurely") ? "websocket-aborted" :
                            line.Contains("Connection to client tunnel relay closed") ? "closed" :
                            line.Contains("Forwarding from 127.0.0.1:") ? "forwarding-ready" : null;
                        if (reason != null) WezboxDiagnostics.Write("relay", reason);
                    }
                }
            }
            catch (Exception error) when (error is IOException || error is UnauthorizedAccessException) { }
        }
    }
    public void Dispose()
    {
        lock (gate) { disposed = true; }
        watcher.Dispose();
    }
}

public sealed class WezboxConnection : IDisposable
{
    private readonly TcpListener listener;
    private readonly CancellationTokenSource cancellation = new CancellationTokenSource();
    private readonly HashSet<TcpClient> clients = new HashSet<TcpClient>();
    private int targetPort;
    private long connectionId;
    private long closeGeneration;

    [DllImport("user32.dll")]
    private static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")]
    private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);

    public static bool IsForeground(int processId)
    {
        if (RuntimeInformation.IsOSPlatform(OSPlatform.Windows))
        {
            uint owner;
            GetWindowThreadProcessId(GetForegroundWindow(), out owner);
            return owner == processId;
        }
        if (!RuntimeInformation.IsOSPlatform(OSPlatform.OSX) || processId <= 0) return false;
        try { return MacWorkspace.FrontmostProcessId() == processId; }
        // Missing AppKit, no frontmost application, or any unavailable observation
        // is not evidence of focus. No AppleScript/Accessibility/TCC automation.
        catch (Exception) { return false; }
    }

    // Call once for a hello, only AFTER the accepted pipe's actual peer PID has
    // matched bridgePid. This authenticates OS identities, not application focus.
    public static bool IsGuiBridge(int guiPid, long guiStarted, int bridgePid, long bridgeStarted, string socket)
    {
        if (!RuntimeInformation.IsOSPlatform(OSPlatform.OSX) || guiPid <= 0 || bridgePid <= 0 ||
            guiPid == bridgePid || guiStarted <= 0 || bridgeStarted <= 0 ||
            guiStarted > DateTime.MaxValue.Ticks || bridgeStarted > DateTime.MaxValue.Ticks) return false;
        try
        {
            if (!IsSocketPath(socket) || !string.Equals(Path.GetFileName(socket),
                "gui-sock-" + guiPid.ToString(CultureInfo.InvariantCulture), StringComparison.Ordinal)) return false;
            if (!IsLiveProcess(guiPid, guiStarted) || !IsLiveProcess(bridgePid, bridgeStarted)) return false;
            if (GetParentProcessId(bridgePid) != guiPid || GetSocketPeerPid(socket) != guiPid) return false;
            // Reopen both processes: cached Process objects must not bless PID reuse
            // or an exit while the bounded parent/socket observations were running.
            return IsLiveProcess(guiPid, guiStarted) && IsLiveProcess(bridgePid, bridgeStarted);
        }
        catch (Exception) { return false; }
    }

    private static bool IsLiveProcess(int processId, long started)
    {
        using (Process process = Process.GetProcessById(processId))
            return !process.HasExited && process.StartTime.ToUniversalTime().Ticks == started && !process.HasExited;
    }

    private static bool IsSocketPath(string path)
    {
        return !string.IsNullOrWhiteSpace(path) && path.IndexOf('\0') < 0 && Path.IsPathFullyQualified(path);
    }

    private static int GetParentProcessId(int processId)
    {
        var info = new ProcessStartInfo("/bin/ps")
        {
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };
        info.ArgumentList.Add("-o");
        info.ArgumentList.Add("ppid=");
        info.ArgumentList.Add("-p");
        info.ArgumentList.Add(processId.ToString(CultureInfo.InvariantCulture));
        using (Process process = Process.Start(info))
        {
            if (process == null) return 0;
            Task<string> output = process.StandardOutput.ReadToEndAsync();
            Task<string> error = process.StandardError.ReadToEndAsync();
            try
            {
                if (!process.WaitForExit(1000)) return 0;
                if (!output.Wait(1000) || !error.Wait(1000) || process.ExitCode != 0 ||
                    !string.IsNullOrWhiteSpace(error.Result)) return 0;
                int parent;
                return int.TryParse(output.Result.Trim(), NumberStyles.None, CultureInfo.InvariantCulture, out parent) &&
                    parent > 0 ? parent : 0;
            }
            finally
            {
                if (!process.HasExited)
                {
                    process.Kill();
                    process.WaitForExit(1000);
                }
            }
        }
    }

    // A diagnostic/test seam. Only the PID from the connected Darwin socket is
    // accepted; a filename, filesystem owner, or failed native call is not proof.
    // Returns 0 (fail closed) on non-macOS or any missing/ambiguous observation.
    public static int GetSocketPeerPid(string path)
    {
        if (!RuntimeInformation.IsOSPlatform(OSPlatform.OSX)) return 0;
        try
        {
            if (!IsSocketPath(path)) return 0;
            using (var socket = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified))
            using (var timeout = new CancellationTokenSource(1000))
            {
                socket.ConnectAsync(new UnixDomainSocketEndPoint(path), timeout.Token).AsTask().GetAwaiter().GetResult();
                var handle = socket.SafeHandle;
                bool held = false;
                try
                {
                    handle.DangerousAddRef(ref held);
                    int descriptor = handle.DangerousGetHandle().ToInt32();
                    if (descriptor < 0) return 0;
                    int peer;
                    uint length = sizeof(int);
                    int result = MacSocket.GetPeerPid(descriptor, 0 /* SOL_LOCAL */, 2 /* LOCAL_PEERPID */,
                        out peer, ref length);
                    return result == 0 && length == sizeof(int) && peer > 0 ? peer : 0;
                }
                finally
                {
                    if (held) handle.DangerousRelease();
                    // The SafeHandle owns the descriptor. Never close this borrowed fd.
                }
            }
        }
        catch (Exception) { return 0; }
    }

    private static class MacSocket
    {
        [DllImport("/usr/lib/libSystem.B.dylib", EntryPoint = "getsockopt", SetLastError = true)]
        internal static extern int GetPeerPid(int socket, int level, int option, out int value, ref uint length);
    }

    private static class MacWorkspace
    {
        private const string ObjC = "/usr/lib/libobjc.A.dylib";
        // Keep AppKit loaded for the lifetime of the Objective-C class references.
        private static readonly IntPtr appKit;
        static MacWorkspace()
        {
            appKit = NativeLibrary.Load("/System/Library/Frameworks/AppKit.framework/AppKit");
        }

        [DllImport(ObjC)]
        private static extern IntPtr objc_getClass([MarshalAs(UnmanagedType.LPUTF8Str)] string name);
        [DllImport(ObjC)]
        private static extern IntPtr sel_registerName([MarshalAs(UnmanagedType.LPUTF8Str)] string name);
        [DllImport(ObjC, EntryPoint = "objc_msgSend")]
        private static extern IntPtr SendObject(IntPtr receiver, IntPtr selector);
        // NSRunningApplication.processIdentifier returns pid_t (signed 32-bit),
        // not an object, NSInteger, BOOL, or an architecture-sized integer.
        [DllImport(ObjC, EntryPoint = "objc_msgSend")]
        private static extern int SendProcessIdentifier(IntPtr receiver, IntPtr selector);
        [DllImport(ObjC)]
        private static extern IntPtr objc_autoreleasePoolPush();
        [DllImport(ObjC)]
        private static extern void objc_autoreleasePoolPop(IntPtr pool);

        internal static int FrontmostProcessId()
        {
            if (appKit == IntPtr.Zero) return 0;
            IntPtr pool = objc_autoreleasePoolPush();
            try
            {
                IntPtr workspaceClass = objc_getClass("NSWorkspace");
                IntPtr shared = sel_registerName("sharedWorkspace");
                IntPtr frontmost = sel_registerName("frontmostApplication");
                IntPtr identifier = sel_registerName("processIdentifier");
                if (workspaceClass == IntPtr.Zero || shared == IntPtr.Zero || frontmost == IntPtr.Zero ||
                    identifier == IntPtr.Zero) return 0;
                IntPtr workspace = SendObject(workspaceClass, shared);
                if (workspace == IntPtr.Zero) return 0;
                IntPtr application = SendObject(workspace, frontmost);
                return application == IntPtr.Zero ? 0 : SendProcessIdentifier(application, identifier);
            }
            finally { objc_autoreleasePoolPop(pool); }
        }
    }

    public int Port { get; private set; }
    public WezboxConnection(int port)
    {
        SetTarget(port, false);
        listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        Port = ((IPEndPoint)listener.LocalEndpoint).Port;
        _ = AcceptConnections();
    }

    public void SetTarget(int port, bool disconnect)
    {
        if (port < 0 || port > 65535) throw new ArgumentOutOfRangeException(nameof(port));
        int prior = Interlocked.Exchange(ref targetPort, port);
        if (prior != port) WezboxDiagnostics.Write("forwarder", "target-changed", port);
        if (disconnect) CloseConnections();
    }

    private async Task AcceptConnections()
    {
        try
        {
            while (!cancellation.IsCancellationRequested)
            {
                TcpClient client = await listener.AcceptTcpClientAsync(cancellation.Token);
                _ = Forward(client);
            }
        }
        catch (OperationCanceledException) { }
        catch (ObjectDisposedException) { }
        catch (SocketException) when (cancellation.IsCancellationRequested) { }
    }

    private async Task Forward(TcpClient client)
    {
        long id = Interlocked.Increment(ref connectionId);
        long generation = Volatile.Read(ref closeGeneration);
        string reason = "no-target";
        using (client)
        using (var upstream = new TcpClient())
        {
            lock (clients) { clients.Add(client); clients.Add(upstream); }
            try
            {
                int port = Volatile.Read(ref targetPort);
                if (port == 0) return;
                reason = "connect-failed";
                using (var connect = CancellationTokenSource.CreateLinkedTokenSource(cancellation.Token))
                {
                    connect.CancelAfter(TimeSpan.FromSeconds(3));
                    await upstream.ConnectAsync(IPAddress.Loopback, port, connect.Token);
                }
                WezboxDiagnostics.Write("stream-open", "connected", (int)id);
                // Preserve TLS end-to-end. Only TCP establishment has a timeout.
                Task upload = client.GetStream().CopyToAsync(upstream.GetStream(), cancellation.Token);
                Task download = upstream.GetStream().CopyToAsync(client.GetStream(), cancellation.Token);
                Task first = await Task.WhenAny(upload, download);
                reason = first == upload ? "client-eof" : "upstream-eof";
                if (first.IsFaulted) reason = first == upload ? "client-io-error" : "upstream-io-error";
                WezboxDiagnostics.Write("stream-end", reason, (int)id);
                client.Dispose();
                upstream.Dispose();
                try { await Task.WhenAll(upload, download); }
                catch (Exception error) when (error is IOException || error is SocketException ||
                    error is OperationCanceledException || error is ObjectDisposedException || error is InvalidOperationException) { }
            }
            catch (IOException) { reason = "io-error"; }
            catch (SocketException) { reason = "socket-error"; }
            catch (OperationCanceledException) { reason = "connect-cancelled"; }
            catch (ObjectDisposedException) { reason = "disposed"; }
            catch (InvalidOperationException) { reason = "invalid-stream-state"; }
            finally
            {
                if (generation != Volatile.Read(ref closeGeneration)) reason = "local-close-request";
                if (cancellation.IsCancellationRequested) reason = "shutdown";
                WezboxDiagnostics.Write("stream-close", reason, (int)id);
                lock (clients) { clients.Remove(client); clients.Remove(upstream); }
            }
        }
    }

    private void CloseConnections()
    {
        lock (clients)
        {
            Interlocked.Increment(ref closeGeneration);
            if (clients.Count > 0) WezboxDiagnostics.Write("forwarder", "close-requested", clients.Count / 2);
            foreach (TcpClient client in clients) client.Dispose();
        }
    }
    public void Dispose()
    {
        cancellation.Cancel();
        listener.Stop();
        CloseConnections();
    }
}
