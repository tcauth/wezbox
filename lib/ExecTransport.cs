using System;
using System.Collections.Generic;
using System.IO;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Threading;
using System.Threading.Tasks;

public sealed class WezboxExecTransport : IDisposable
{
    private readonly string path;
    private readonly int port;
    private readonly X509Certificate2 ca;
    private readonly X509Certificate2 client;
    private readonly Socket listener;
    private readonly CancellationTokenSource stop = new CancellationTokenSource();
    private readonly HashSet<Socket> sockets = new HashSet<Socket>();
    private readonly HashSet<Task> tasks = new HashSet<Task>();
    private readonly object gate = new object();
    private readonly Task accepting;
    private string error;
    private bool disposed;
    public string Error { get { lock (gate) return error; } }
    public string SocketPath { get { return path; } }

    public WezboxExecTransport(string socketPath, int tunnelPort, string caPath, string clientPath, string keyPath)
    {
        if (string.IsNullOrWhiteSpace(socketPath) || !Path.IsPathFullyQualified(socketPath) ||
            System.Text.Encoding.UTF8.GetByteCount(socketPath) > 103)
            throw new ArgumentException("Socket path must be absolute and at most 103 UTF-8 bytes.");
        if (tunnelPort < 1 || tunnelPort > 65535) throw new ArgumentOutOfRangeException(nameof(tunnelPort));
        path = socketPath;
        port = tunnelPort;
        // The caller must supply a private task-owned directory; never replace an existing socket.
        if (!Directory.Exists(Path.GetDirectoryName(path))) throw new DirectoryNotFoundException();
        if (File.Exists(path) || Directory.Exists(path)) throw new IOException("Socket path already exists.");
        try
        {
            ca = X509Certificate2.CreateFromPem(File.ReadAllText(caPath));
            // SChannel needs a PKCS#12 reload for the PEM private key. Keep .NET 8
            // (PowerShell 7.4) compatibility; newer runtimes obsolete this constructor.
#pragma warning disable SYSLIB0057
            using (var loaded = X509Certificate2.CreateFromPemFile(clientPath, keyPath))
                client = new X509Certificate2(loaded.Export(X509ContentType.Pkcs12), (string)null, X509KeyStorageFlags.UserKeySet);
#pragma warning restore SYSLIB0057
            if (!client.HasPrivateKey) throw new AuthenticationException("Client certificate has no private key.");
            using (var chain = new X509Chain())
            {
                ConfigurePolicy(chain.ChainPolicy, "1.3.6.1.5.5.7.3.2");
                if (!chain.Build(client)) throw new AuthenticationException("Client certificate is not valid for the configured CA and client authentication.");
            }
            listener = new Socket(AddressFamily.Unix, SocketType.Stream, ProtocolType.Unspecified);
            listener.Bind(new UnixDomainSocketEndPoint(path));
            listener.Listen(16);
            accepting = AcceptAsync();
        }
        catch
        {
            listener?.Dispose();
            client?.Dispose();
            ca?.Dispose();
            throw;
        }
    }

    private void ConfigurePolicy(X509ChainPolicy policy, string purpose)
    {
        policy.TrustMode = X509ChainTrustMode.CustomRootTrust;
        policy.CustomTrustStore.Add(ca);
        policy.RevocationMode = X509RevocationMode.NoCheck;
        policy.DisableCertificateDownloads = true;
        policy.VerificationFlags = X509VerificationFlags.NoFlag;
        policy.ApplicationPolicy.Add(new Oid(purpose));
    }

    private async Task<SslStream> ConnectAsync(CancellationToken token)
    {
        var tcp = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp);
        SslStream tls = null;
        try
        {
            using (var timeout = CancellationTokenSource.CreateLinkedTokenSource(token))
            {
                timeout.CancelAfter(TimeSpan.FromSeconds(10));
                await tcp.ConnectAsync(System.Net.IPAddress.Loopback, port, timeout.Token).ConfigureAwait(false);
                tcp.NoDelay = true;
                tls = new SslStream(new NetworkStream(tcp, true), false);
                var policy = new X509ChainPolicy();
                ConfigurePolicy(policy, "1.3.6.1.5.5.7.3.1");
                var options = new SslClientAuthenticationOptions
                {
                    TargetHost = "localhost",
                    ClientCertificates = new X509CertificateCollection { client },
                    CertificateChainPolicy = policy,
                    AllowTlsResume = false,
                    EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13
                };
                await tls.AuthenticateAsClientAsync(options, timeout.Token).ConfigureAwait(false);
                return tls;
            }
        }
        catch
        {
            tls?.Dispose();
            tcp.Dispose();
            throw;
        }
    }

    public void Probe()
    {
        using (var tls = ConnectAsync(stop.Token).GetAwaiter().GetResult()) { }
    }

    private async Task AcceptAsync()
    {
        try
        {
            while (!stop.IsCancellationRequested)
            {
                var socket = await listener.AcceptAsync(stop.Token).ConfigureAwait(false);
                lock (gate)
                {
                    if (disposed) { socket.Dispose(); return; }
                    sockets.Add(socket);
                    var task = ForwardAsync(socket);
                    tasks.Add(task);
                    _ = task.ContinueWith(done => { lock (gate) tasks.Remove(done); }, TaskScheduler.Default);
                }
            }
        }
        catch (Exception ex) when (stop.IsCancellationRequested || ex is ObjectDisposedException) { }
        catch (Exception ex) { lock (gate) error = ex.GetType().Name + ": " + ex.Message; }
    }

    private async Task ForwardAsync(Socket socket)
    {
        try
        {
            using (socket)
            using (var local = new NetworkStream(socket, false))
            using (var tls = await ConnectAsync(stop.Token).ConfigureAwait(false))
            using (var session = CancellationTokenSource.CreateLinkedTokenSource(stop.Token))
            {
                var up = local.CopyToAsync(tls, session.Token);
                var down = tls.CopyToAsync(local, session.Token);
                try
                {
                    var first = await Task.WhenAny(up, down).ConfigureAwait(false);
                    await first.ConfigureAwait(false);
                }
                finally
                {
                    session.Cancel();
                    socket.Dispose();
                    tls.Dispose();
                    try { await Task.WhenAll(up, down).ConfigureAwait(false); }
                    catch (Exception) when (session.IsCancellationRequested) { }
                }
            }
        }
        catch (Exception ex) when (stop.IsCancellationRequested || ex is ObjectDisposedException) { }
        catch (Exception ex) { lock (gate) error = ex.GetType().Name + ": " + ex.Message; }
        finally { lock (gate) sockets.Remove(socket); }
    }

    public void Dispose()
    {
        Task[] pending;
        lock (gate)
        {
            if (disposed) return;
            disposed = true;
            stop.Cancel();
            listener.Dispose();
            foreach (var socket in sockets) socket.Dispose();
            pending = new Task[tasks.Count + 1];
            tasks.CopyTo(pending);
            pending[pending.Length - 1] = accepting;
        }
        try { Task.WaitAll(pending, TimeSpan.FromSeconds(12)); } catch (AggregateException) { }
        client.Dispose();
        ca.Dispose();
        stop.Dispose();
        // No unlink here: caller owns the containing private directory and removes it.
    }
}
