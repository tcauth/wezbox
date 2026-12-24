using System;
using System.Collections.Generic;
using System.IO;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

// Opt-in only: this file does not install, launch, or enable the gateway.
internal static class WezboxOwnershipWire
{
    internal static readonly SslApplicationProtocol Protocol = new SslApplicationProtocol("wezbox-owner-v1");
    internal const int TimeoutMilliseconds = 10000;
    internal static void CheckPort(int port, bool zero = false)
    {
        if (port < (zero ? 0 : 1) || port > 65535) throw new ArgumentOutOfRangeException(nameof(port));
    }
    internal static CancellationTokenSource Deadline(CancellationToken token)
    {
        var result = CancellationTokenSource.CreateLinkedTokenSource(token);
        result.CancelAfter(TimeoutMilliseconds);
        return result;
    }
    internal static X509Certificate2 LoadKey(string certificate, string key)
    {
        // SChannel cannot use the PEM private key directly. Match ExecTransport's reload.
#pragma warning disable SYSLIB0057
        using (var loaded = X509Certificate2.CreateFromPemFile(certificate, key))
            return new X509Certificate2(loaded.Export(X509ContentType.Pkcs12), (string)null, X509KeyStorageFlags.UserKeySet);
#pragma warning restore SYSLIB0057
    }
    internal static X509ChainPolicy Policy(X509Certificate2 ca, string purpose)
    {
        var policy = new X509ChainPolicy
        {
            TrustMode = X509ChainTrustMode.CustomRootTrust,
            RevocationMode = X509RevocationMode.NoCheck,
            DisableCertificateDownloads = true,
            VerificationFlags = X509VerificationFlags.NoFlag
        };
        policy.CustomTrustStore.Add(ca);
        policy.ApplicationPolicy.Add(new Oid(purpose));
        return policy;
    }
    internal static void ValidateLocal(X509Certificate2 certificate, X509Certificate2 ca, string purpose)
    {
        using (var chain = new X509Chain())
        {
            chain.ChainPolicy = Policy(ca, purpose);
            if (!certificate.HasPrivateKey || !chain.Build(certificate))
                throw new AuthenticationException("Certificate is not valid for the configured CA and purpose.");
        }
    }
    internal static async Task<SslStream> Connect(int port, X509Certificate2 ca, X509Certificate2 client, CancellationToken token)
    {
        var tcp = new TcpClient(AddressFamily.InterNetwork);
        SslStream tls = null;
        try
        {
            using (var deadline = Deadline(token))
            {
                await tcp.ConnectAsync(IPAddress.Loopback, port, deadline.Token).ConfigureAwait(false);
                tcp.NoDelay = true;
                tls = new SslStream(tcp.GetStream(), false);
                await tls.AuthenticateAsClientAsync(new SslClientAuthenticationOptions
                {
                    TargetHost = "localhost",
                    ClientCertificates = new X509CertificateCollection { client },
                    CertificateChainPolicy = Policy(ca, "1.3.6.1.5.5.7.3.1"),
                    ApplicationProtocols = new List<SslApplicationProtocol> { Protocol },
                    EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13,
                    AllowTlsResume = false
                }, deadline.Token).ConfigureAwait(false);
                return tls; // SslStream owns NetworkStream, which owns the socket.
            }
        }
        catch { tls?.Dispose(); tcp.Dispose(); throw; }
    }
    internal static async Task<JsonDocument> Read(Stream stream, CancellationToken token, bool idle = false)
    {
        var bytes = new byte[4096];
        int count = 0;
        using (var deadline = idle ? CancellationTokenSource.CreateLinkedTokenSource(token) : Deadline(token))
        {
            // No heartbeat/lease: an idle control channel may wait indefinitely for its first byte.
            int read = await stream.ReadAsync(bytes.AsMemory(0, 1), idle ? token : deadline.Token).ConfigureAwait(false);
            if (read == 0) throw new EndOfStreamException();
            if (idle) deadline.CancelAfter(TimeoutMilliseconds);
            while (bytes[count] != (byte)'\n')
            {
                count++;
                if (count == bytes.Length) throw new InvalidDataException("Frame too large.");
                if (await stream.ReadAsync(bytes.AsMemory(count, 1), deadline.Token).ConfigureAwait(false) == 0)
                    throw new EndOfStreamException();
            }
            // Strict UTF-8, strict JSON, and no duplicate fields (including authorization fields).
            string text = new UTF8Encoding(false, true).GetString(bytes, 0, count);
            var document = JsonDocument.Parse(text, new JsonDocumentOptions { MaxDepth = 8 });
            try
            {
                if (document.RootElement.ValueKind != JsonValueKind.Object) throw new InvalidDataException("Invalid frame.");
                var names = new HashSet<string>(StringComparer.Ordinal);
                foreach (var item in document.RootElement.EnumerateObject())
                    if (!names.Add(item.Name)) throw new InvalidDataException("Duplicate frame field.");
                return document;
            }
            catch { document.Dispose(); throw; }
        }
    }
    internal static async Task Write(Stream stream, object message, CancellationToken token)
    {
        var bytes = JsonSerializer.SerializeToUtf8Bytes(message);
        if (bytes.Length >= 4096) throw new InvalidDataException("Frame too large.");
        using (var deadline = Deadline(token))
        {
            await stream.WriteAsync(bytes, deadline.Token).ConfigureAwait(false);
            await stream.WriteAsync(new byte[] { 10 }, deadline.Token).ConfigureAwait(false);
        }
    }
    internal static string Text(JsonElement json, string name)
    {
        if (!json.TryGetProperty(name, out var item) || item.ValueKind != JsonValueKind.String)
            throw new InvalidDataException("Invalid frame field.");
        return item.GetString();
    }
    internal static bool Flag(JsonElement json, string name)
    {
        if (!json.TryGetProperty(name, out var item) || (item.ValueKind != JsonValueKind.True && item.ValueKind != JsonValueKind.False))
            throw new InvalidDataException("Invalid frame field.");
        return item.GetBoolean();
    }
    internal static string ClientId(JsonElement json)
    {
        string id = Text(json, "clientId");
        if (id.Length != 32 || !Guid.TryParseExact(id, "N", out _)) throw new InvalidDataException("Invalid client ID.");
        return id;
    }
    internal static void Response(JsonElement json)
    {
        if (Flag(json, "ok")) return;
        if (json.TryGetProperty("displaced", out var displaced) && displaced.ValueKind == JsonValueKind.True)
            throw new WezboxOwnershipDisplacedException();
        throw new InvalidDataException("Ownership protocol rejected the request.");
    }
    internal static async Task Copy(Stream left, Stream right, CancellationToken token)
    {
        using (var session = CancellationTokenSource.CreateLinkedTokenSource(token))
        {
            var up = left.CopyToAsync(right, session.Token);
            var down = right.CopyToAsync(left, session.Token);
            try { await (await Task.WhenAny(up, down).ConfigureAwait(false)).ConfigureAwait(false); }
            finally
            {
                session.Cancel();
                left.Dispose(); right.Dispose();
                try { await Task.WhenAll(up, down).ConfigureAwait(false); } catch (Exception) when (session.IsCancellationRequested) { }
            }
        }
    }
    internal static void Observe(HashSet<Task> tasks, object gate, Task task)
    {
        tasks.Add(task);
        _ = task.ContinueWith(done => { _ = done.Exception; lock (gate) tasks.Remove(done); }, TaskScheduler.Default);
    }
    internal static void Wait(Task[] tasks)
    {
        try { Task.WaitAll(tasks, TimeSpan.FromSeconds(12)); } catch (AggregateException) { }
    }
}
internal sealed class WezboxOwnershipDisplacedException : IOException { }

public sealed class WezboxOwnershipServer : IDisposable
{
    private readonly object gate = new object();
    private readonly X509Certificate2 ca;
    private readonly X509Certificate2 certificate;
    private readonly string username;
    private readonly string statePath;
    private readonly int backendPort;
    private readonly TcpListener listener;
    private readonly FileStream ledgerLock;
    private readonly CancellationTokenSource stop = new CancellationTokenSource();
    private readonly HashSet<TcpClient> connections = new HashSet<TcpClient>();
    private readonly HashSet<TcpClient> interactive = new HashSet<TcpClient>();
    private readonly HashSet<Task> tasks = new HashSet<Task>();
    private readonly Task accepting;
    private string owner;
    private long generation;
    private Control control;
    private bool disposed;
    public int Port { get; private set; }

    private sealed class Control
    {
        internal readonly TcpClient Tcp;
        private readonly SslStream tls;
        private readonly SemaphoreSlim writer = new SemaphoreSlim(1, 1);
        internal Control(TcpClient tcp, SslStream stream) { Tcp = tcp; tls = stream; }
        internal async Task Send(object message, CancellationToken token)
        {
            await writer.WaitAsync(token).ConfigureAwait(false);
            try { await WezboxOwnershipWire.Write(tls, message, token).ConfigureAwait(false); }
            finally { writer.Release(); }
        }
        internal async Task Displace(CancellationToken token)
        {
            try { await Send(new { displaced = true }, token).ConfigureAwait(false); }
            catch (Exception) { }
            finally { Tcp.Dispose(); }
        }
    }

    public WezboxOwnershipServer(int listenPort, int backendPort, string caPath, string certPath, string keyPath, string username, string statePath)
    {
        WezboxOwnershipWire.CheckPort(listenPort, true);
        WezboxOwnershipWire.CheckPort(backendPort);
        if (string.IsNullOrWhiteSpace(username)) throw new ArgumentException("Username is required.");
        if (!Path.IsPathFullyQualified(statePath)) throw new ArgumentException("Ledger path must be absolute.");
        this.backendPort = backendPort; this.username = username; this.statePath = statePath;
        try
        {
            ca = X509Certificate2.CreateFromPem(File.ReadAllText(caPath));
            certificate = WezboxOwnershipWire.LoadKey(certPath, keyPath);
            WezboxOwnershipWire.ValidateLocal(certificate, ca, "1.3.6.1.5.5.7.3.1");
            // The caller supplies a private persistent directory. A sidecar detects ledger deletion.
            ledgerLock = new FileStream(statePath + ".lock", FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
            LoadLedger();
            listener = new TcpListener(IPAddress.Loopback, listenPort);
            listener.Start(); Port = ((IPEndPoint)listener.LocalEndpoint).Port;
            accepting = Accept();
        }
        catch { listener?.Stop(); ledgerLock?.Dispose(); certificate?.Dispose(); ca?.Dispose(); stop.Dispose(); throw; }
    }
    private void LoadLedger()
    {
        bool marked = File.Exists(statePath + ".initialized");
        if (!File.Exists(statePath))
        {
            if (marked) throw new InvalidDataException("Ownership ledger is missing.");
            MarkLedger(); // Crash between marker and ledger must fail closed.
            SaveLedger(null, 0);
            return;
        }
        try
        {
            if (new FileInfo(statePath).Length > 4096) throw new InvalidDataException();
            using (var document = JsonDocument.Parse(File.ReadAllText(statePath), new JsonDocumentOptions { MaxDepth = 8 }))
            {
                var root = document.RootElement;
                var fields = new HashSet<string>(StringComparer.Ordinal);
                foreach (var field in root.EnumerateObject()) if (!fields.Add(field.Name)) throw new InvalidDataException();
                if (root.GetProperty("version").GetInt32() != 1) throw new InvalidDataException();
                generation = root.GetProperty("generation").GetInt64();
                var id = root.GetProperty("owner");
                owner = id.ValueKind == JsonValueKind.Null ? null : id.GetString();
                if (generation < 0 || (owner == null ? generation != 0 :
                    generation == 0 || owner.Length != 32 || !Guid.TryParseExact(owner, "N", out _))) throw new InvalidDataException();
            }
        }
        catch (Exception ex) { throw new InvalidDataException("Ownership ledger is invalid.", ex); }
        if (!marked) MarkLedger();
    }
    private void MarkLedger()
    {
        using (var marker = new FileStream(statePath + ".initialized", FileMode.CreateNew, FileAccess.Write, FileShare.Read))
        { marker.WriteByte(1); marker.Flush(true); }
    }
    private void SaveLedger(string id, long value)
    {
        string temp = statePath + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            using (var file = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                var bytes = JsonSerializer.SerializeToUtf8Bytes(new { version = 1, owner = id, generation = value });
                file.Write(bytes); file.Flush(true);
            }
            if (File.Exists(statePath)) File.Replace(temp, statePath, null);
            else File.Move(temp, statePath);
        }
        finally { if (File.Exists(temp)) File.Delete(temp); }
    }
    private bool ValidateClient(object sender, X509Certificate certificateValue, X509Chain unused, SslPolicyErrors errors)
    {
        if (certificateValue == null || (errors & SslPolicyErrors.RemoteCertificateNotAvailable) != 0) return false;
        using (var remote = new X509Certificate2(certificateValue))
        using (var chain = new X509Chain())
        {
            // GetNameInfo(SimpleName) can fall back to another attribute: inspect the CN explicitly.
            if (!HasUsernameCn(remote, username)) return false;
            bool clientAuth = false;
            foreach (var extension in remote.Extensions)
                if (extension is X509EnhancedKeyUsageExtension eku)
                    foreach (var usage in eku.EnhancedKeyUsages)
                        if (usage.Value == "1.3.6.1.5.5.7.3.2") clientAuth = true;
            if (!clientAuth) return false;
            chain.ChainPolicy = WezboxOwnershipWire.Policy(ca, "1.3.6.1.5.5.7.3.2");
            return chain.Build(remote);
        }
    }
    private static bool HasUsernameCn(X509Certificate2 certificateValue, string expected)
    {
        int count = 0;
        foreach (var rdn in certificateValue.SubjectName.EnumerateRelativeDistinguishedNames())
        {
            // Fail closed on ambiguous multi-valued RDNs; never parse formatted DN strings.
            if (rdn.HasMultipleElements) return false;
            if (rdn.GetSingleElementType().Value != "2.5.4.3") continue;
            if (!string.Equals(rdn.GetSingleElementValue(), expected, StringComparison.Ordinal)) return false;
            count++;
        }
        return count == 1;
    }
    private async Task<TcpClient> Backend()
    {
        var tcp = new TcpClient(AddressFamily.InterNetwork);
        try
        {
            using (var deadline = WezboxOwnershipWire.Deadline(stop.Token))
                await tcp.ConnectAsync(IPAddress.Loopback, backendPort, deadline.Token).ConfigureAwait(false);
            tcp.NoDelay = true; return tcp;
        }
        catch { tcp.Dispose(); throw; }
    }
    private async Task Accept()
    {
        try
        {
            while (!stop.IsCancellationRequested)
            {
                var tcp = await listener.AcceptTcpClientAsync(stop.Token).ConfigureAwait(false);
                lock (gate)
                {
                    if (disposed) { tcp.Dispose(); break; }
                    connections.Add(tcp);
                    WezboxOwnershipWire.Observe(tasks, gate, Handle(tcp));
                }
            }
        }
        catch (Exception) when (stop.IsCancellationRequested) { }
    }
    private async Task Handle(TcpClient tcp)
    {
        Control channel = null;
        SslStream tls = null;
        bool negotiated = false;
        bool replied = false;
        try
        {
            tls = new SslStream(tcp.GetStream(), false, ValidateClient);
            {
                tcp.NoDelay = true;
                using (var deadline = WezboxOwnershipWire.Deadline(stop.Token))
                    await tls.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
                    {
                        ServerCertificate = certificate, ClientCertificateRequired = true,
                        ApplicationProtocols = new List<SslApplicationProtocol> { WezboxOwnershipWire.Protocol },
                        EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13, AllowTlsResume = false
                    }, deadline.Token).ConfigureAwait(false);
                if (tls.NegotiatedApplicationProtocol != WezboxOwnershipWire.Protocol) return;
                negotiated = true;
                using (var request = await WezboxOwnershipWire.Read(tls, stop.Token).ConfigureAwait(false))
                {
                    var root = request.RootElement;
                    if (!root.TryGetProperty("version", out var version) || !version.TryGetInt32(out int value) || value != 1)
                        throw new InvalidDataException();
                    string op = WezboxOwnershipWire.Text(root, "op");
                    if (op == "probe") { replied = true; await WezboxOwnershipWire.Write(tls, new { ok = true }, stop.Token).ConfigureAwait(false); return; }
                    string id = WezboxOwnershipWire.ClientId(root);
                    if (op == "control")
                    {
                        bool takeover = WezboxOwnershipWire.Flag(root, "takeover");
                        // Reachability first, even for an empty ledger; a failed launch cannot evict anyone.
                        using (await Backend().ConfigureAwait(false)) { }
                        Task initial;
                        lock (gate)
                        {
                            if (disposed) return;
                            if (owner != null && owner != id && !takeover) initial = WezboxOwnershipWire.Write(tls, new { ok = false, displaced = true }, stop.Token);
                            else
                            {
                                if (owner != id)
                                {
                                    long next = checked(generation + 1);
                                    SaveLedger(id, next); // No destructive/in-memory effects until durable commit succeeds.
                                    owner = id; generation = next;
                                    foreach (var old in new List<TcpClient>(interactive)) old.Dispose();
                                    interactive.Clear();
                                    if (control != null) WezboxOwnershipWire.Observe(tasks, gate, control.Displace(stop.Token));
                                }
                                else if (control != null)
                                    // Supersede an older launcher, but preserve this logical client's data.
                                    WezboxOwnershipWire.Observe(tasks, gate, control.Displace(stop.Token));
                                channel = new Control(tcp, tls); control = channel;
                                initial = channel.Send(new { ok = true, generation = generation }, stop.Token);
                            }
                        }
                        replied = true;
                        await initial.ConfigureAwait(false);
                        if (channel == null) return;
                        // No client control frames are defined. EOF immediately releases this channel, not ownership.
                        var one = new byte[1];
                        if (await tls.ReadAsync(one, stop.Token).ConfigureAwait(false) != 0) throw new InvalidDataException();
                        return;
                    }
                    if (op != "data") throw new InvalidDataException();
                    string role = WezboxOwnershipWire.Text(root, "role");
                    if (role != "interactive" && role != "exec") throw new InvalidDataException();
                    using (var backend = await Backend().ConfigureAwait(false))
                    {
                        bool allowed;
                        lock (gate)
                        {
                            allowed = !disposed && (role == "exec" || owner == id);
                            if (allowed && role == "interactive") interactive.Add(tcp);
                        }
                        replied = true;
                        await WezboxOwnershipWire.Write(tls, allowed ? (object)new { ok = true } : new { ok = false, displaced = true }, stop.Token).ConfigureAwait(false);
                        if (allowed) await WezboxOwnershipWire.Copy(tls, backend.GetStream(), stop.Token).ConfigureAwait(false);
                    }
                }
            }
        }
        catch (Exception ex)
        {
            // Controlled categories only. No peer input, filesystem details or credentials on wire.
            if (negotiated && !replied && !stop.IsCancellationRequested)
            {
                try
                {
                    string category = ex is InvalidDataException || ex is JsonException || ex is ArgumentException || ex is DecoderFallbackException
                        ? "protocol" : ex is OperationCanceledException ? "timeout" : "unavailable";
                    await WezboxOwnershipWire.Write(tls, new { ok = false, error = category }, stop.Token).ConfigureAwait(false);
                }
                catch (Exception) { }
            }
        }
        finally
        {
            // Protocol failures close, never turn into legacy passthrough.
            tls?.Dispose(); tcp.Dispose();
            lock (gate) { connections.Remove(tcp); interactive.Remove(tcp); if (control == channel && channel != null) control = null; }
        }
    }
    public void Dispose()
    {
        Task[] pending;
        lock (gate)
        {
            if (disposed) return; disposed = true; stop.Cancel(); listener.Stop();
            foreach (var tcp in new List<TcpClient>(connections)) tcp.Dispose();
            var all = new List<Task>(tasks); all.Add(accepting); pending = all.ToArray();
        }
        WezboxOwnershipWire.Wait(pending);
        ledgerLock.Dispose(); certificate.Dispose(); ca.Dispose(); stop.Dispose();
    }
}

public sealed class WezboxOwnershipClient : IDisposable
{
    private readonly object gate = new object();
    private readonly SemaphoreSlim operation = new SemaphoreSlim(1, 1);
    private readonly X509Certificate2 ca;
    private readonly X509Certificate2 certificate;
    private readonly Action changed;
    private readonly bool execOnly;
    private readonly string clientId;
    private readonly TcpListener listener;
    private readonly CancellationTokenSource stop = new CancellationTokenSource();
    private readonly HashSet<TcpClient> connections = new HashSet<TcpClient>();
    private readonly HashSet<Task> tasks = new HashSet<Task>();
    private readonly Task accepting;
    private SslStream control;
    private int target;
    private long epoch;
    private bool supported;
    private bool ownershipSeen;
    private bool displaced;
    private bool disposed;
    private string state = "Offline";
    public int Port { get; private set; }
    public bool Supported { get { lock (gate) return supported; } }
    public string State { get { lock (gate) return state; } }
    public string ClientId { get { return clientId; } }

    public WezboxOwnershipClient(int tunnelPort, string certDirectory, Action changed, bool execOnly = false)
        : this(tunnelPort, certDirectory, changed, execOnly, Guid.NewGuid().ToString("N")) { }

    public WezboxOwnershipClient(int tunnelPort, string certDirectory, Action changed, bool execOnly, string clientId)
    {
        WezboxOwnershipWire.CheckPort(tunnelPort);
        if (clientId == null || clientId.Length != 32 || !Guid.TryParseExact(clientId, "N", out _))
            throw new ArgumentException("Client ID must be a GUID in N format.", nameof(clientId));
        this.clientId = clientId;
        this.changed = changed; this.execOnly = execOnly;
        try
        {
            ca = X509Certificate2.CreateFromPem(File.ReadAllText(Path.Combine(certDirectory, "ca.pem")));
            certificate = WezboxOwnershipWire.LoadKey(Path.Combine(certDirectory, "client.pem"), Path.Combine(certDirectory, "client-key.pem"));
            WezboxOwnershipWire.ValidateLocal(certificate, ca, "1.3.6.1.5.5.7.3.2");
            target = tunnelPort;
            supported = Probe(tunnelPort).GetAwaiter().GetResult(); ownershipSeen = supported;
            listener = new TcpListener(IPAddress.Loopback, 0); listener.Start();
            Port = ((IPEndPoint)listener.LocalEndpoint).Port;
            accepting = Accept();
        }
        catch { listener?.Stop(); certificate?.Dispose(); ca?.Dispose(); stop.Dispose(); throw; }
    }
    private void Notify()
    {
        if (changed != null) ThreadPool.QueueUserWorkItem(_ => { try { changed(); } catch (Exception) { } });
    }
    private void SetState(string value)
    {
        if (state == value) return;
        state = value; Notify();
    }
    private void CloseStreams()
    {
        foreach (var tcp in new List<TcpClient>(connections)) tcp.Dispose();
        control?.Dispose(); control = null;
    }
    private async Task<bool> Probe(int port)
    {
        using (var tls = await WezboxOwnershipWire.Connect(port, ca, certificate, stop.Token).ConfigureAwait(false))
        {
            if (tls.NegotiatedApplicationProtocol != WezboxOwnershipWire.Protocol) return false;
            // Negotiation alone latches the protocol, even if its first response is malformed.
            lock (gate) ownershipSeen = true;
            await WezboxOwnershipWire.Write(tls, new { version = 1, op = "probe" }, stop.Token).ConfigureAwait(false);
            using (var response = await WezboxOwnershipWire.Read(tls, stop.Token).ConfigureAwait(false))
                WezboxOwnershipWire.Response(response.RootElement);
            return true;
        }
    }
    public bool EnsureConnected(bool takeover)
    {
        operation.Wait(stop.Token);
        try { return Ensure(takeover).GetAwaiter().GetResult(); }
        finally { operation.Release(); }
    }
    private async Task<bool> Ensure(bool takeover)
    {
        int port; long current;
        lock (gate)
        {
            if (disposed || target == 0 || (displaced && !takeover && !execOnly)) return false;
            if (!takeover && state == "Ready" && (!supported || execOnly || control != null)) return true;
            port = target;
            if (!supported || execOnly) { SetState("Ready"); return true; }
            // Fence stale denied data/control completions from a previous connection attempt.
            // Existing data is not revoked merely because our own control is being replaced.
            current = ++epoch;
            control?.Dispose(); control = null;
            SetState("Offline");
        }
        SslStream tls = null;
        try
        {
            tls = await WezboxOwnershipWire.Connect(port, ca, certificate, stop.Token).ConfigureAwait(false);
            if (tls.NegotiatedApplicationProtocol != WezboxOwnershipWire.Protocol) throw new InvalidDataException("Ownership ALPN is required.");
            await WezboxOwnershipWire.Write(tls, new { version = 1, op = "control", clientId = clientId, takeover = takeover }, stop.Token).ConfigureAwait(false);
            using (var response = await WezboxOwnershipWire.Read(tls, stop.Token).ConfigureAwait(false))
            {
                WezboxOwnershipWire.Response(response.RootElement);
                if (!response.RootElement.TryGetProperty("generation", out var generation) || !generation.TryGetInt64(out long value) || value < 1)
                    throw new InvalidDataException("Invalid generation.");
            }
            lock (gate)
            {
                if (disposed || current != epoch) return false;
                control?.Dispose(); control = tls; tls = null; displaced = false; SetState("Ready");
                WezboxOwnershipWire.Observe(tasks, gate, Watch(control, current));
            }
            return true;
        }
        catch (WezboxOwnershipDisplacedException) { Failed(current, true); return false; }
        catch (Exception) { Failed(current, false); return false; }
        finally { tls?.Dispose(); }
    }
    private void Failed(long current, bool denied)
    {
        lock (gate)
        {
            if (disposed || current != epoch) return;
            if (denied) displaced = true;
            CloseStreams(); SetState(displaced ? "Displaced" : "Offline");
        }
    }
    private async Task Watch(SslStream tls, long current)
    {
        bool denied = false;
        try
        {
            using (var message = await WezboxOwnershipWire.Read(tls, stop.Token, true).ConfigureAwait(false))
            {
                if (!WezboxOwnershipWire.Flag(message.RootElement, "displaced")) throw new InvalidDataException();
                denied = true;
            }
        }
        catch (Exception) { }
        finally
        {
            lock (gate)
            {
                if (!disposed && epoch == current && control == tls)
                {
                    if (denied) displaced = true;
                    CloseStreams(); SetState(denied || displaced ? "Displaced" : "Offline");
                }
            }
            tls.Dispose();
        }
    }
    public void SetTarget(int tunnelPort)
    {
        WezboxOwnershipWire.CheckPort(tunnelPort, true);
        operation.Wait(stop.Token);
        try
        {
            lock (gate)
            {
                if (disposed) throw new ObjectDisposedException(nameof(WezboxOwnershipClient));
                epoch++; target = 0; CloseStreams(); SetState(displaced ? "Displaced" : "Offline");
            }
            if (tunnelPort == 0) return;
            bool discovered = Probe(tunnelPort).GetAwaiter().GetResult();
            lock (gate)
            {
                if (ownershipSeen && !discovered) throw new InvalidDataException("Ownership ALPN disappeared; refusing downgrade.");
                supported = discovered; ownershipSeen |= discovered; target = tunnelPort;
            }
        }
        finally { operation.Release(); }
    }
    private async Task Accept()
    {
        try
        {
            while (!stop.IsCancellationRequested)
            {
                var tcp = await listener.AcceptTcpClientAsync(stop.Token).ConfigureAwait(false);
                lock (gate)
                {
                    if (disposed) { tcp.Dispose(); break; }
                    connections.Add(tcp);
                    WezboxOwnershipWire.Observe(tasks, gate, Forward(tcp));
                }
            }
        }
        catch (Exception) when (stop.IsCancellationRequested) { }
    }
    private async Task Forward(TcpClient local)
    {
        long current = -1;
        bool denied = false;
        try
        {
            int port; bool wrapper;
            lock (gate)
            {
                if (disposed || state != "Ready" || target == 0 || (displaced && !execOnly)) return;
                port = target; wrapper = supported; current = epoch;
            }
            using (local)
            {
                local.NoDelay = true;
                if (!wrapper)
                {
                    using (var remote = new TcpClient(AddressFamily.InterNetwork))
                    {
                        using (var deadline = WezboxOwnershipWire.Deadline(stop.Token))
                            await remote.ConnectAsync(IPAddress.Loopback, port, deadline.Token).ConfigureAwait(false);
                        await WezboxOwnershipWire.Copy(local.GetStream(), remote.GetStream(), stop.Token).ConfigureAwait(false);
                    }
                    return;
                }
                using (var tls = await WezboxOwnershipWire.Connect(port, ca, certificate, stop.Token).ConfigureAwait(false))
                {
                    if (tls.NegotiatedApplicationProtocol != WezboxOwnershipWire.Protocol) throw new InvalidDataException("Ownership ALPN is required.");
                    await WezboxOwnershipWire.Write(tls, new { version = 1, op = "data", clientId = clientId, role = execOnly ? "exec" : "interactive" }, stop.Token).ConfigureAwait(false);
                    using (var response = await WezboxOwnershipWire.Read(tls, stop.Token).ConfigureAwait(false))
                        WezboxOwnershipWire.Response(response.RootElement);
                    lock (gate)
                        if (disposed || current != epoch || state != "Ready") return;
                    await WezboxOwnershipWire.Copy(local.GetStream(), tls, stop.Token).ConfigureAwait(false);
                }
            }
        }
        catch (WezboxOwnershipDisplacedException) { denied = true; }
        catch (Exception) { }
        finally
        {
            local.Dispose();
            lock (gate) connections.Remove(local);
            if (denied) Failed(current, true);
        }
    }
    public void Dispose()
    {
        Task[] pending;
        lock (gate)
        {
            if (disposed) return; disposed = true; epoch++; stop.Cancel(); listener.Stop(); CloseStreams();
            SetState("Offline");
            var all = new List<Task>(tasks); all.Add(accepting); pending = all.ToArray();
        }
        WezboxOwnershipWire.Wait(pending);
        // A synchronous EnsureConnected/SetTarget may still be unwinding cancellation.
        operation.Wait();
        try { certificate.Dispose(); ca.Dispose(); stop.Dispose(); }
        finally { operation.Release(); }
    }
}
