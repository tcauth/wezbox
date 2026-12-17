using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;

public sealed class WezboxConnection : IDisposable
{
    private readonly TcpListener listener;
    private readonly CancellationTokenSource cancellation = new CancellationTokenSource();
    private readonly HashSet<TcpClient> clients = new HashSet<TcpClient>();
    private int targetPort;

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
        Interlocked.Exchange(ref targetPort, port);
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
        using (client)
        using (var upstream = new TcpClient())
        {
            lock (clients)
            {
                clients.Add(client);
                clients.Add(upstream);
            }
            try
            {
                int port = Volatile.Read(ref targetPort);
                if (port == 0) return;
                using (var connect = CancellationTokenSource.CreateLinkedTokenSource(cancellation.Token))
                {
                    connect.CancelAfter(TimeSpan.FromSeconds(3));
                    await upstream.ConnectAsync(IPAddress.Loopback, port, connect.Token);
                }
                // TLS stays end-to-end; only establishing TCP has a timeout.
                NetworkStream incoming = client.GetStream();
                NetworkStream outgoing = upstream.GetStream();
                Task upload = incoming.CopyToAsync(outgoing, cancellation.Token);
                Task download = outgoing.CopyToAsync(incoming, cancellation.Token);
                await Task.WhenAny(upload, download);
                client.Dispose();
                upstream.Dispose();
                await Task.WhenAll(upload, download);
            }
            catch (IOException) { }
            catch (SocketException) { }
            catch (OperationCanceledException) { }
            catch (ObjectDisposedException) { }
            catch (InvalidOperationException) { }
            finally
            {
                lock (clients)
                {
                    clients.Remove(client);
                    clients.Remove(upstream);
                }
            }
        }
    }

    private void CloseConnections()
    {
        lock (clients)
        {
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
