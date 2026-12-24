using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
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

// Real, isolated loopback TLS peers. No installed runtime or live service is used.
public static class WezboxOwnershipTests
{
    private static readonly List<string> results = new List<string>();
    private static string directory;
    private static X509Certificate2 ca, serverCert, clientCert;
    private static int callbacks;
    private static void Check(bool condition, string message)
    {
        if (!condition) throw new Exception("FAIL: " + message);
        results.Add("PASS: " + message);
    }
    private static async Task Until(Func<bool> condition, string message)
    {
        using (var deadline = new CancellationTokenSource(6000))
            while (!condition()) await Task.Delay(10, deadline.Token).ConfigureAwait(false);
        Check(true, message);
    }
    private static void Certificates(string root)
    {
        directory = Path.Combine(root, "certs"); Directory.CreateDirectory(directory);
        using (var key = RSA.Create(2048))
        {
            var req = new CertificateRequest("CN=Ownership isolated test CA", key, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
            req.CertificateExtensions.Add(new X509BasicConstraintsExtension(true, false, 0, true));
            req.CertificateExtensions.Add(new X509KeyUsageExtension(X509KeyUsageFlags.KeyCertSign | X509KeyUsageFlags.CrlSign, true));
            using (var created = req.CreateSelfSigned(DateTimeOffset.UtcNow.AddDays(-1), DateTimeOffset.UtcNow.AddDays(2)))
                ca = Reload(created);
        }
        File.WriteAllText(Path.Combine(directory, "ca.pem"), ca.ExportCertificatePem());
        serverCert = Leaf("localhost", "1.3.6.1.5.5.7.3.1", true);
        clientCert = Leaf("tester", "1.3.6.1.5.5.7.3.2", false);
        Save(serverCert, "server"); Save(clientCert, "client");
    }
    private static X509Certificate2 Reload(X509Certificate2 cert)
    {
#pragma warning disable SYSLIB0057
        return new X509Certificate2(cert.Export(X509ContentType.Pkcs12), (string)null, X509KeyStorageFlags.UserKeySet | X509KeyStorageFlags.Exportable);
#pragma warning restore SYSLIB0057
    }
    private static X509Certificate2 Leaf(string name, string eku, bool san)
    {
        using (var key = RSA.Create(2048))
        {
            var subject = new X500DistinguishedNameBuilder(); subject.AddCommonName(name);
            var req = new CertificateRequest(subject.Build(), key, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1);
            req.CertificateExtensions.Add(new X509BasicConstraintsExtension(false, false, 0, true));
            req.CertificateExtensions.Add(new X509KeyUsageExtension(X509KeyUsageFlags.DigitalSignature | X509KeyUsageFlags.KeyEncipherment, true));
            if (eku != null) req.CertificateExtensions.Add(new X509EnhancedKeyUsageExtension(new OidCollection { new Oid(eku) }, true));
            if (san) { var names = new SubjectAlternativeNameBuilder(); names.AddDnsName(name); req.CertificateExtensions.Add(names.Build()); }
            var serial = new byte[16]; RandomNumberGenerator.Fill(serial);
            using (var cert = req.Create(ca, DateTimeOffset.UtcNow.AddHours(-1), DateTimeOffset.UtcNow.AddDays(1), serial))
            using (var withKey = cert.CopyWithPrivateKey(key)) return Reload(withKey);
        }
    }
    private static void Save(X509Certificate2 cert, string prefix)
    {
        File.WriteAllText(Path.Combine(directory, prefix + ".pem"), cert.ExportCertificatePem());
        using (var key = cert.GetRSAPrivateKey()) File.WriteAllText(Path.Combine(directory, prefix + "-key.pem"), key.ExportPkcs8PrivateKeyPem());
    }
    private static WezboxOwnershipServer Gateway(int backend, string ledger, int port = 0)
    {
        return new WezboxOwnershipServer(port, backend, Path.Combine(directory, "ca.pem"), Path.Combine(directory, "server.pem"),
            Path.Combine(directory, "server-key.pem"), "tester", ledger);
    }
    private sealed class Echo : IDisposable
    {
        private readonly TcpListener listener;
        private readonly CancellationTokenSource stop = new CancellationTokenSource();
        private readonly HashSet<TcpClient> peers = new HashSet<TcpClient>();
        private readonly List<Task> workers = new List<Task>();
        private readonly Task accepting;
        private readonly bool badProtocol;
        private readonly X509Certificate2 certificate;
        internal int DataSessions;
        internal int Port { get; private set; }
        internal Echo(bool legacy = false, bool badProtocol = false, X509Certificate2 certificate = null)
        {
            this.badProtocol = badProtocol; this.certificate = certificate ?? serverCert;
            listener = new TcpListener(IPAddress.Loopback, 0); listener.Start(); Port = ((IPEndPoint)listener.LocalEndpoint).Port;
            accepting = Accept();
        }
        private async Task Accept()
        {
            try
            {
                while (!stop.IsCancellationRequested)
                {
                    var tcp = await listener.AcceptTcpClientAsync(stop.Token).ConfigureAwait(false);
                    lock (peers) { peers.Add(tcp); workers.Add(Handle(tcp)); }
                }
            }
            catch (Exception) when (stop.IsCancellationRequested) { }
        }
        private async Task Handle(TcpClient tcp)
        {
            try
            {
                using (tcp)
                using (var tls = new SslStream(tcp.GetStream(), false, (s, cert, chain, errors) =>
                {
                    if (cert == null) return false;
                    using (var remote = new X509Certificate2(cert))
                    using (var verify = new X509Chain())
                    { verify.ChainPolicy = WezboxOwnershipWire.Policy(ca, "1.3.6.1.5.5.7.3.2"); return verify.Build(remote); }
                }))
                {
                    var options = new SslServerAuthenticationOptions
                    {
                        ServerCertificate = certificate, ClientCertificateRequired = true,
                        EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13, AllowTlsResume = false
                    };
                    if (badProtocol) options.ApplicationProtocols = new List<SslApplicationProtocol> { WezboxOwnershipWire.Protocol };
                    using (var deadline = WezboxOwnershipWire.Deadline(stop.Token))
                        await tls.AuthenticateAsServerAsync(options, deadline.Token).ConfigureAwait(false);
                    if (badProtocol)
                    {
                        await WezboxOwnershipWire.Read(tls, stop.Token).ConfigureAwait(false);
                        await tls.WriteAsync(Encoding.UTF8.GetBytes("not json\n"), stop.Token).ConfigureAwait(false);
                        return;
                    }
                    var bytes = new byte[8192]; bool first = true;
                    while (true)
                    {
                        int n = await tls.ReadAsync(bytes, stop.Token).ConfigureAwait(false);
                        if (n == 0) break;
                        if (first) { Interlocked.Increment(ref DataSessions); first = false; }
                        await tls.WriteAsync(bytes.AsMemory(0, n), stop.Token).ConfigureAwait(false);
                    }
                }
            }
            catch (Exception) { }
            finally { lock (peers) peers.Remove(tcp); }
        }
        internal void RefuseNewConnections() { listener.Stop(); }
        public void Dispose()
        {
            stop.Cancel(); listener.Stop(); Task[] snapshot;
            lock (peers) { foreach (var peer in peers) peer.Dispose(); snapshot = workers.ToArray(); }
            try { accepting.Wait(5000); Task.WaitAll(snapshot, 5000); } catch (Exception) { }
            stop.Dispose();
        }
    }
    private sealed class Nested : IDisposable
    {
        private readonly TcpClient tcp;
        internal readonly SslStream Tls;
        private Nested(TcpClient tcp, SslStream tls) { this.tcp = tcp; Tls = tls; }
        internal static async Task<Nested> Connect(int port)
        {
            var tcp = new TcpClient(); SslStream tls = null;
            try
            {
                using (var timeout = new CancellationTokenSource(5000))
                {
                    await tcp.ConnectAsync(IPAddress.Loopback, port, timeout.Token).ConfigureAwait(false);
                    tls = new SslStream(tcp.GetStream(), false);
                    await tls.AuthenticateAsClientAsync(new SslClientAuthenticationOptions
                    {
                        TargetHost = "localhost", ClientCertificates = new X509CertificateCollection { clientCert },
                        CertificateChainPolicy = WezboxOwnershipWire.Policy(ca, "1.3.6.1.5.5.7.3.1"),
                        EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13, AllowTlsResume = false
                    }, timeout.Token).ConfigureAwait(false);
                    return new Nested(tcp, tls);
                }
            }
            catch { tls?.Dispose(); tcp.Dispose(); throw; }
        }
        internal async Task Ping(string text = "opaque nested TLS shell traffic")
        {
            using (var timeout = new CancellationTokenSource(5000))
            {
                byte[] send = Encoding.UTF8.GetBytes(text), receive = new byte[send.Length];
                await Tls.WriteAsync(send, timeout.Token).ConfigureAwait(false);
                await Tls.ReadExactlyAsync(receive, timeout.Token).ConfigureAwait(false);
                if (!send.SequenceEqual(receive)) throw new Exception("Nested bytes changed.");
            }
        }
        internal async Task<bool> Closed()
        {
            using (var timeout = new CancellationTokenSource(5000))
            {
                try { return await Tls.ReadAsync(new byte[1], timeout.Token).ConfigureAwait(false) == 0; }
                catch (Exception ex) when (!(ex is OperationCanceledException)) { return true; }
            }
        }
        public void Dispose() { Tls.Dispose(); tcp.Dispose(); }
    }
    private static async Task<SslStream> Raw(int port, object request)
    {
        var tls = await WezboxOwnershipWire.Connect(port, ca, clientCert, CancellationToken.None).ConfigureAwait(false);
        try
        {
            await WezboxOwnershipWire.Write(tls, request, CancellationToken.None).ConfigureAwait(false);
            using (var reply = await WezboxOwnershipWire.Read(tls, CancellationToken.None).ConfigureAwait(false))
                WezboxOwnershipWire.Response(reply.RootElement);
            return tls;
        }
        catch { tls.Dispose(); throw; }
    }
    private static object Claim(string id, bool takeover) { return new { version = 1, op = "control", clientId = id, takeover = takeover }; }
    private static object Data(string id, string role = "interactive") { return new { version = 1, op = "data", clientId = id, role = role }; }
    private static string Owner(string ledger) { using (var d = JsonDocument.Parse(File.ReadAllText(ledger))) return d.RootElement.GetProperty("owner").GetString(); }
    private static long Generation(string ledger) { using (var d = JsonDocument.Parse(File.ReadAllText(ledger))) return d.RootElement.GetProperty("generation").GetInt64(); }
    private static async Task<bool> IsClosed(Stream stream)
    {
        using (var timeout = new CancellationTokenSource(5000))
        {
            try { return await stream.ReadAsync(new byte[1], timeout.Token).ConfigureAwait(false) == 0; }
            catch (Exception ex) when (!(ex is OperationCanceledException)) { return true; }
        }
    }
    private static bool Throws(Action action) { try { action(); return false; } catch { return true; } }
    public static string[] Run(string root)
    {
        results.Clear(); callbacks = 0; Certificates(root);
        try { RunAsync(root).GetAwaiter().GetResult(); return results.ToArray(); }
        finally { ca.Dispose(); serverCert.Dispose(); clientCert.Dispose(); }
    }
    private static async Task RunAsync(string root)
    {
        string ledger = Path.Combine(root, "owner.json");
        using (var backend = new Echo())
        {
            var server = Gateway(backend.Port, ledger);
            try
            {
                int port = server.Port;
                using (var a = new WezboxOwnershipClient(port, directory, () => Interlocked.Increment(ref callbacks)))
                using (var b = new WezboxOwnershipClient(port, directory, () => Interlocked.Increment(ref callbacks)))
                using (var exec = new WezboxOwnershipClient(port, directory, null, true))
                {
                    Check(a.Supported && b.Supported && a.State == "Offline", "ALPN probe detects protocol without claiming");
                    Check(Owner(ledger) == null && backend.DataSessions == 0, "Probes create no ownership or application session");
                    Check(exec.EnsureConnected(false), "Exec can connect without interactive ownership");
                    using (var execution = await Nested.Connect(exec.Port).ConfigureAwait(false))
                    {
                        await execution.Ping().ConfigureAwait(false);
                        Check(Owner(ledger) == null, "Exec does not acquire interactive ownership");
                        Check(a.EnsureConnected(false), "First control may claim an empty ledger without takeover");
                        string aId = Owner(ledger);
                        using (var a1 = await Nested.Connect(a.Port).ConfigureAwait(false))
                        using (var a2 = await Nested.Connect(a.Port).ConfigureAwait(false))
                        {
                            await a1.Ping().ConfigureAwait(false); await a2.Ping().ConfigureAwait(false);
                            Check(true, "Multiple interactive nested TLS streams preserve independent byte traffic");
                            Check(!b.EnsureConnected(false) && b.State == "Displaced" && Owner(ledger) == aId,
                                "Another client cannot steal through resume");
                            Check(b.EnsureConnected(true), "Explicit takeover succeeds after denied resume");
                            await Until(() => a.State == "Displaced", "Old control receives unsolicited displacement").ConfigureAwait(false);
                            Check(await a1.Closed().ConfigureAwait(false) && await a2.Closed().ConfigureAwait(false), "Takeover closes every old interactive stream");
                            await execution.Ping("exec survives takeover").ConfigureAwait(false);
                            Check(true, "Exec stream and backend shells survive interactive takeover");
                            Check(!a.EnsureConnected(false), "Displaced client auto-resume is latched off");
                            a.SetTarget(0); a.SetTarget(port);
                            Check(!a.EnsureConnected(false) && a.State == "Displaced", "Tunnel replacement does not clear displacement latch");
                        }
                        string bId = Owner(ledger); long generation = Generation(ledger);
                        b.SetTarget(0);
                        Check(b.State == "Offline" && Owner(ledger) == bId, "Control disconnect is Offline and retains durable owner");
                        b.SetTarget(port);
                        Check(b.EnsureConnected(false) && Generation(ledger) == generation, "Control reconnect resumes without a new generation");
                        using (var resumed = await Nested.Connect(b.Port).ConfigureAwait(false)) await resumed.Ping().ConfigureAwait(false);
                        Check(a.EnsureConnected(true), "Confirmed recovery may explicitly reclaim");
                        a.SetTarget(0); // Offline old owner cannot receive the next push.
                        Check(b.EnsureConnected(true), "Second explicit client can displace an offline owner");
                        a.SetTarget(port);
                        Check(!a.EnsureConnected(false) && a.State == "Displaced", "Offline old owner learns displacement on resume, never steals");
                        await execution.Ping().ConfigureAwait(false);
                    }
                    b.SetTarget(0); b.SetTarget(port); Check(b.EnsureConnected(false), "Current owner can replace its own control");
                    string savedOwner = Owner(ledger); long savedGeneration = Generation(ledger);
                    server.Dispose();
                    await Until(() => b.State == "Offline", "Unexpected control EOF marks current client Offline").ConfigureAwait(false);
                    server = Gateway(backend.Port, ledger, port);
                    b.SetTarget(port);
                    Check(b.EnsureConnected(false) && Owner(ledger) == savedOwner && Generation(ledger) == savedGeneration,
                        "Gateway restart durably preserves ownership and generation");
                    a.SetTarget(port);
                    Check(!a.EnsureConnected(false), "Restart never lets displaced old owner resume");
                    await Until(() => Volatile.Read(ref callbacks) > 0, "State changes call a managed C# Action").ConfigureAwait(false);
                }
                string profileId = Guid.NewGuid().ToString("N");
                using (var profile = new WezboxOwnershipClient(port, directory, null, false, profileId))
                    Check(profile.EnsureConnected(true) && profile.ClientId == profileId, "Explicit profile identity can be supplied without changing default constructor");
                using (var superseded = new WezboxOwnershipClient(port, directory, null, false, profileId))
                using (var replacing = new WezboxOwnershipClient(port, directory, null, false, profileId))
                {
                    Check(superseded.EnsureConnected(false) && replacing.EnsureConnected(false), "Same logical profile can replace a live control channel");
                    await Until(() => superseded.State == "Displaced", "Superseded same-profile launcher latches Displaced").ConfigureAwait(false);
                    Check(!superseded.EnsureConnected(false), "Superseded same-profile launcher cannot auto-resume over replacement");
                    Check(replacing.EnsureConnected(true) && replacing.State == "Ready", "Replacing own control does not self-displace on stale events");
                }
                long profileGeneration = Generation(ledger);
                using (var reopened = new WezboxOwnershipClient(port, directory, null, false, profileId))
                    Check(reopened.EnsureConnected(false) && Generation(ledger) == profileGeneration, "Same persisted profile reopens with ownership-preserving resume");
                using (var different = new WezboxOwnershipClient(port, directory, null, false, Guid.NewGuid().ToString("N")))
                    Check(!different.EnsureConnected(false) && different.State == "Displaced", "Different persisted profile still needs explicit takeover");
                Check(Throws(() => { using (new WezboxOwnershipClient(port, directory, null, false, "not-a-guid")) { } }), "Persisted client identity requires GUID N format");
                // Raw peers exercise same-ID replacement and lock linearization independently of client latches.
                string firstId = Guid.NewGuid().ToString("N"), secondId = Guid.NewGuid().ToString("N");
                using (var firstControl = await Raw(port, Claim(firstId, true)).ConfigureAwait(false))
                using (var firstData = await Raw(port, Data(firstId)).ConfigureAwait(false))
                using (var replacement = await Raw(port, Claim(firstId, false)).ConfigureAwait(false))
                {
                    using (var message = await WezboxOwnershipWire.Read(firstControl, CancellationToken.None).ConfigureAwait(false))
                        Check(message.RootElement.GetProperty("displaced").GetBoolean(), "Same-ID replacement notifies superseded control");
                    Check(await IsClosed(firstControl).ConfigureAwait(false), "Same-ID replacement closes old control channel");
                    // A nested TLS handshake over raw authorized data verifies replacement preserved the stream.
                    using (var nested = new SslStream(firstData, true))
                    {
                        await nested.AuthenticateAsClientAsync(new SslClientAuthenticationOptions
                        {
                            TargetHost = "localhost", ClientCertificates = new X509CertificateCollection { clientCert },
                            CertificateChainPolicy = WezboxOwnershipWire.Policy(ca, "1.3.6.1.5.5.7.3.1"), AllowTlsResume = false
                        }).ConfigureAwait(false);
                        await nested.WriteAsync(new byte[] { 42 }).ConfigureAwait(false);
                        var one = new byte[1]; await nested.ReadExactlyAsync(one).ConfigureAwait(false);
                        Check(one[0] == 42, "Same-ID control replacement does not revoke data");
                    }
                }
                for (int i = 0; i < 12; i++)
                {
                    using (var firstControl = await Raw(port, Claim(firstId, true)).ConfigureAwait(false))
                    {
                        Task<SslStream> pendingData = Raw(port, Data(firstId));
                        using (var secondControl = await Raw(port, Claim(secondId, true)).ConfigureAwait(false))
                        {
                            try
                            {
                                using (var raced = await pendingData.ConfigureAwait(false))
                                    Check(await IsClosed(raced).ConfigureAwait(false), "Concurrent old data cannot survive committed takeover " + i);
                            }
                            catch (WezboxOwnershipDisplacedException) { Check(true, "Concurrent old data denied after takeover " + i); }
                            catch (IOException) { Check(true, "Concurrent old data closed during takeover " + i); }
                            using (var currentData = await Raw(port, Data(secondId)).ConfigureAwait(false)) { }
                            Check(Owner(ledger) == secondId, "Concurrent claim/data leaves exactly one durable owner " + i);
                        }
                    }
                }
                // Malformed/authenticated protocol is never mux traffic.
                using (var tls = await WezboxOwnershipWire.Connect(port, ca, clientCert, CancellationToken.None).ConfigureAwait(false))
                {
                    await tls.WriteAsync(Encoding.UTF8.GetBytes("{\"version\":1,\"op\":\"probe\",\"op\":\"control\"}\n")).ConfigureAwait(false);
                    using (var response = await WezboxOwnershipWire.Read(tls, CancellationToken.None).ConfigureAwait(false))
                        Check(!response.RootElement.GetProperty("ok").GetBoolean() && response.RootElement.GetProperty("error").GetString() == "protocol",
                            "Duplicate authorization fields receive controlled protocol error");
                }
                using (var tls = await WezboxOwnershipWire.Connect(port, ca, clientCert, CancellationToken.None).ConfigureAwait(false))
                {
                    await tls.WriteAsync(Encoding.UTF8.GetBytes(new string('x', 4096))).ConfigureAwait(false);
                    using (var response = await WezboxOwnershipWire.Read(tls, CancellationToken.None).ConfigureAwait(false))
                        Check(!response.RootElement.GetProperty("ok").GetBoolean(), "Oversized frame is rejected without unbounded buffering");
                }
                using (var raw = new TcpClient("127.0.0.1", port))
                using (var tls = new SslStream(raw.GetStream(), false))
                {
                    await tls.AuthenticateAsClientAsync(new SslClientAuthenticationOptions
                    {
                        TargetHost = "localhost", ClientCertificates = new X509CertificateCollection { clientCert },
                        CertificateChainPolicy = WezboxOwnershipWire.Policy(ca, "1.3.6.1.5.5.7.3.1"), AllowTlsResume = false
                    }).ConfigureAwait(false);
                    Check(await IsClosed(tls).ConfigureAwait(false), "Enabled gateway rejects native TLS without ownership ALPN");
                }
                foreach (string purpose in new string[] { "wrong-name", "missing-eku", "wrong-eku" })
                {
                    using (var bad = Leaf(purpose == "wrong-name" ? "someone-else" : "tester",
                        purpose == "missing-eku" ? null : purpose == "wrong-eku" ? "1.3.6.1.5.5.7.3.1" : "1.3.6.1.5.5.7.3.2", false))
                    {
                        bool rejected = false;
                        try
                        {
                            using (var tls = await WezboxOwnershipWire.Connect(port, ca, bad, CancellationToken.None).ConfigureAwait(false))
                            {
                                await WezboxOwnershipWire.Write(tls, new { version = 1, op = "probe" }, CancellationToken.None).ConfigureAwait(false);
                                using (var response = await WezboxOwnershipWire.Read(tls, CancellationToken.None).ConfigureAwait(false)) { }
                            }
                        }
                        catch { rejected = true; }
                        Check(rejected, "mTLS rejects " + purpose + " client certificate");
                    }
                }
                // Ledger replacement failure must precede and prevent all destructive effects.
                string durableId = Guid.NewGuid().ToString("N");
                using (var durableControl = await Raw(port, Claim(durableId, true)).ConfigureAwait(false))
                using (var durableData = await Raw(port, Data(durableId)).ConfigureAwait(false))
                using (var heldLedger = new FileStream(ledger, FileMode.Open, FileAccess.Read, FileShare.Read))
                {
                    if (OperatingSystem.IsWindows())
                    {
                        bool failedCommit = false;
                        try { using (await Raw(port, Claim(Guid.NewGuid().ToString("N"), true)).ConfigureAwait(false)) { } }
                        catch { failedCommit = true; }
                        Check(failedCommit && Owner(ledger) == durableId, "Failed atomic ledger replacement cannot change owner or evict");
                        using (var nested = new SslStream(durableData, true))
                        using (var timeout = new CancellationTokenSource(5000))
                        {
                            await nested.AuthenticateAsClientAsync(new SslClientAuthenticationOptions
                            {
                                TargetHost = "localhost", ClientCertificates = new X509CertificateCollection { clientCert },
                                CertificateChainPolicy = WezboxOwnershipWire.Policy(ca, "1.3.6.1.5.5.7.3.1"), AllowTlsResume = false
                            }, timeout.Token).ConfigureAwait(false);
                            await nested.WriteAsync(new byte[] { 99 }, timeout.Token).ConfigureAwait(false);
                            var one = new byte[1]; await nested.ReadExactlyAsync(one, timeout.Token).ConfigureAwait(false);
                            Check(one[0] == 99, "Failed durable commit preserves the previous live interactive stream");
                        }
                    }
                }
                // Backend preflight must not disturb any currently authorized data or the ledger.
                string ownerBefore = Owner(ledger); long generationBefore = Generation(ledger);
                backend.RefuseNewConnections();
                bool unavailable = false;
                try { using (await Raw(port, Claim(Guid.NewGuid().ToString("N"), true)).ConfigureAwait(false)) { } }
                catch { unavailable = true; }
                Check(unavailable && Owner(ledger) == ownerBefore && Generation(ledger) == generationBefore,
                    "Backend reachability failure cannot commit ownership or evict old owner");
            }
            finally { server.Dispose(); }
        }
        // Missing and corrupt persisted ledgers never become fresh ownership.
        using (var backend = new Echo())
        {
            File.WriteAllText(ledger, "{corrupt");
            Check(Throws(() => { using (Gateway(backend.Port, ledger)) { } }), "Corrupt ledger fails closed on restart");
            File.Delete(ledger);
            Check(Throws(() => { using (Gateway(backend.Port, ledger)) { } }), "Missing previously initialized ledger fails closed on restart");
            string lockLedger = Path.Combine(root, "locked-owner.json");
            using (var one = Gateway(backend.Port, lockLedger))
                Check(Throws(() => { using (Gateway(backend.Port, lockLedger)) { } }), "Only one gateway may open a durable ledger");
        }
        using (var legacy = new Echo(true))
        using (var client = new WezboxOwnershipClient(legacy.Port, directory, null))
        {
            Check(!client.Supported && legacy.DataSessions == 0, "Legacy ALPN probe sends no native application traffic");
            Check(client.EnsureConnected(false), "Legacy mode supports ordinary launch without claim");
            using (var nested = await Nested.Connect(client.Port).ConfigureAwait(false)) await nested.Ping().ConfigureAwait(false);
            Check(legacy.DataSessions == 1, "Legacy mode forwards original native TLS unchanged");
            using (var backend = new Echo())
            using (var gateway = Gateway(backend.Port, Path.Combine(root, "upgrade.json")))
            {
                int stablePort = client.Port;
                client.SetTarget(gateway.Port); Check(client.Supported && client.Port == stablePort, "Tunnel replacement re-probes and keeps stable local listener");
                Check(client.EnsureConnected(true), "Upgraded target can explicitly claim ownership");
                Check(Throws(() => client.SetTarget(legacy.Port)) && client.State == "Offline", "Previously negotiated ownership can never downgrade on target replacement");
            }
        }
        using (var bad = new Echo(false, true))
        {
            Check(Throws(() => { using (new WezboxOwnershipClient(bad.Port, directory, null)) { } }), "Negotiated malformed probe never downgrades to legacy");
            using (var legacy = new Echo(true))
            using (var client = new WezboxOwnershipClient(legacy.Port, directory, null))
            {
                Check(Throws(() => client.SetTarget(bad.Port)), "Malformed negotiated target fails closed during upgrade");
                Check(Throws(() => client.SetTarget(legacy.Port)), "Even failed protocol negotiation latches no-downgrade permanently");
            }
        }
        using (var wrongHost = Leaf("not-localhost", "1.3.6.1.5.5.7.3.1", true))
        using (var bad = new Echo(false, false, wrongHost))
            Check(Throws(() => { using (new WezboxOwnershipClient(bad.Port, directory, null)) { } }), "Client validates localhost hostname, not just configured CA");
        // Partial request deadline and idle control semantics are distinct.
        using (var backend = new Echo())
        using (var gateway = Gateway(backend.Port, Path.Combine(root, "bounded.json")))
        {
            using (var control = await Raw(gateway.Port, Claim(Guid.NewGuid().ToString("N"), false)).ConfigureAwait(false))
            {
                var watch = System.Diagnostics.Stopwatch.StartNew();
                using (var partial = await WezboxOwnershipWire.Connect(gateway.Port, ca, clientCert, CancellationToken.None).ConfigureAwait(false))
                {
                    await partial.WriteAsync(new byte[] { (byte)'{' }).ConfigureAwait(false);
                    using (var timeout = new CancellationTokenSource(14000))
                    using (var response = await WezboxOwnershipWire.Read(partial, timeout.Token, true).ConfigureAwait(false))
                        Check(response.RootElement.GetProperty("error").GetString() == "timeout" && watch.Elapsed < TimeSpan.FromSeconds(14),
                            "Partial frame is bounded by the request deadline");
                }
                using (var idle = new CancellationTokenSource(100))
                {
                    bool stillOpen = false;
                    try { await control.ReadAsync(new byte[1], idle.Token).ConfigureAwait(false); }
                    catch (OperationCanceledException) { stillOpen = true; }
                    Check(stillOpen, "Idle ownership control survives request timeout without heartbeat or lease");
                }
            }
        }
        // Dispose while a peer is stalled in TLS handshake; cancellation owns all listeners/sockets.
        int closedPort;
        using (var backend = new Echo())
        {
            var gateway = Gateway(backend.Port, Path.Combine(root, "cancel.json")); closedPort = gateway.Port;
            using (var stalled = new TcpClient("127.0.0.1", closedPort))
            {
                var watch = System.Diagnostics.Stopwatch.StartNew(); gateway.Dispose();
                Check(watch.Elapsed < TimeSpan.FromSeconds(5), "Cancellation cleans up pending server TLS handshakes promptly");
            }
        }
        using (var check = new TcpClient())
            Check(Throws(() => check.Connect(IPAddress.Loopback, closedPort)), "Disposed gateway leaves no listening socket");
    }
}
