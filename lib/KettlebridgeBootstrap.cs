using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Net.NetworkInformation;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

// A bootstrap relay carries only public discovery metadata. KBW1 credentials stay on the broker path.
public static class WezboxBootstrap
{
    public static string Origin(string value)
    {
        if (value == null || !Regex.IsMatch(value, @"\Ahttps://(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*\z") ||
            !Uri.TryCreate(value, UriKind.Absolute, out var uri) || uri.HostNameType != UriHostNameType.Dns ||
            uri.GetLeftPart(UriPartial.Authority) != value)
            throw new InvalidDataException("Configure a canonical HTTPS pairing-relay origin.");
        return value;
    }
    public static string Broker(string value)
    {
        Origin(value);
        if (!new Uri(value).Host.EndsWith(".devtunnels.ms", StringComparison.Ordinal))
            throw new InvalidDataException("Phone selection must use a Kettlebridge Dev Tunnel origin.");
        return value;
    }
    public static string Id(string value)
    {
        if (value == null || !Regex.IsMatch(value, @"\A[A-Za-z0-9_-]{43}\z"))
            throw new InvalidDataException("Invalid pairing identity.");
        return value;
    }
    public static string Name(string value)
    {
        if (value == null || !Regex.IsMatch(value, @"\A(?!(?:list|stop|CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])\z)[A-Za-z][A-Za-z0-9_-]{0,31}\z", RegexOptions.IgnoreCase))
            throw new InvalidDataException("Invalid selected target.");
        return value;
    }
    public static string Request(string origin, string id, string capability, string operation, string json)
    {
        Origin(origin); Id(id);
        if (operation != "create" && operation != "poll" && operation != "request") throw new InvalidDataException("Invalid pairing operation.");
        if (operation != "create") Id(capability);
        string path = "/v1/wezbox/pairings" + (operation == "create" ? "" : "/" + id + (operation == "request" ? "/request" : ""));
        using (var handler = new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false })
        using (var client = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(15) })
        using (var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15)))
        using (var request = new HttpRequestMessage(operation == "poll" ? HttpMethod.Get : HttpMethod.Post, origin + path))
        {
            if (operation != "create") request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", capability);
            request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
            if (operation != "poll") request.Content = new StringContent(json, Encoding.UTF8, "application/json");
            try
            {
                using (var response = client.Send(request, HttpCompletionOption.ResponseHeadersRead, timeout.Token))
                {
                    if (!response.IsSuccessStatusCode || response.Content.Headers.ContentType?.MediaType != "application/json")
                        throw new IOException();
                    using (var stream = response.Content.ReadAsStream())
                    using (var output = new MemoryStream())
                    {
                        byte[] bytes = new byte[2048]; int count;
                        while ((count = stream.ReadAsync(bytes.AsMemory(), timeout.Token).AsTask().GetAwaiter().GetResult()) != 0)
                        {
                            if (output.Length + count > 8192) throw new IOException();
                            output.Write(bytes, 0, count);
                        }
                        string text = new UTF8Encoding(false, true).GetString(output.ToArray());
                        using (var document = JsonDocument.Parse(text, new JsonDocumentOptions { MaxDepth = 8 })) { }
                        return text;
                    }
                }
            }
            catch { throw new IOException("Pairing relay request unavailable. No broker credentials were sent to the relay."); }
        }
    }
}

// Relay-free local pairing. The desktop itself answers the relay's two phone routes (projection
// read and write-once selection) for exactly one short-lived pairing, on one private IPv4
// address, over TLS with an ephemeral self-signed certificate whose SHA-256 is pinned by the QR.
// It carries the same public discovery metadata as a relay; KBW1 credentials stay on the broker path.
// Pairing diagnostics: one local append-only file shared by the desktop flow and the LAN
// listener's threads. Callers pass only public metadata, never ids, capabilities or grants.
public static class WezboxPairingLog
{
    static readonly object gate = new object();
    public static void Append(string path, string line)
    {
        if (string.IsNullOrEmpty(path)) return;
        try
        {
            lock (gate)
                File.AppendAllText(path, DateTimeOffset.UtcNow.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture) +
                    " " + line.Replace('\r', ' ').Replace('\n', ' ') + "\n");
        }
        catch { }
    }
}

public sealed class WezboxLanRelay : IDisposable
{
    const int MaxConnections = 4, MaxRequests = 600, HeadLimit = 8192, BodyLimit = 1024;
    static readonly TimeSpan ConnectionTimeout = TimeSpan.FromSeconds(10);
    readonly object gate = new object();
    readonly ECDsa key;
    readonly X509Certificate2 certificate;
    readonly TcpListener listener;
    readonly SemaphoreSlim slots = new SemaphoreSlim(MaxConnections);
    readonly CancellationTokenSource stop = new CancellationTokenSource();
    readonly byte[] authorization;
    readonly string id;
    readonly DateTimeOffset deadline;
    readonly string logPath;
    readonly ManualResetEventSlim failureSeen = new ManualResetEventSlim(false);
    string origin, target, requestId, code, requestExpiresAt, failure;
    int requests, polls;
    string lastPoll;
    bool disposed;

    public string Relay { get; }
    public string Pin { get; }
    public string ExpiresAt { get; }

    public WezboxLanRelay(string address, string id, string writer, DateTimeOffset deadline, string logPath = null)
    {
        this.logPath = logPath;
        var ip = Address(address);
        this.id = WezboxBootstrap.Id(id);
        authorization = Encoding.ASCII.GetBytes("Bearer " + WezboxBootstrap.Id(writer));
        this.deadline = DateTimeOffset.FromUnixTimeMilliseconds(deadline.ToUnixTimeMilliseconds());
        ExpiresAt = Iso(this.deadline);
        key = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var request = new CertificateRequest("CN=wezbox-pairing", key, HashAlgorithmName.SHA256);
        var created = request.CreateSelfSigned(DateTimeOffset.UtcNow.AddMinutes(-5), this.deadline.AddMinutes(1));
        if (OperatingSystem.IsWindows())
        {
            // SChannel cannot serve TLS with an in-memory (ephemeral) key. Reload it as a
            // non-persisted user key, which Windows deletes when the certificate is disposed.
            byte[] pfx = created.Export(X509ContentType.Pkcs12);
            try
            {
#pragma warning disable SYSLIB0057
                certificate = new X509Certificate2(pfx, (string)null, X509KeyStorageFlags.UserKeySet);
#pragma warning restore SYSLIB0057
            }
            finally { CryptographicOperations.ZeroMemory(pfx); created.Dispose(); }
        }
        else certificate = created;
        Pin = Encode(SHA256.HashData(certificate.RawData));
        listener = new TcpListener(ip, 0);
        listener.Start(MaxConnections);
        Relay = "https://" + ip + ":" + ((IPEndPoint)listener.LocalEndpoint).Port.ToString(CultureInfo.InvariantCulture);
        Log("listening relay=" + Relay + " expires=" + ExpiresAt);
        Task.Run(AcceptLoop);
    }

    // RFC 1918 and CGNAT/Tailscale (100.64.0.0/10) IPv4 only: never a public or loopback address.
    public static IPAddress Address(string value)
    {
        if (value == null || !IPAddress.TryParse(value, out var ip) || ip.AddressFamily != AddressFamily.InterNetwork ||
            ip.ToString() != value || !Private(ip))
            throw new InvalidDataException("Local pairing needs a private IPv4 address on the phone's network.");
        return ip;
    }
    static bool Private(IPAddress ip)
    {
        byte[] b = ip.GetAddressBytes();
        return b[0] == 10 || (b[0] == 172 && b[1] >= 16 && b[1] <= 31) || (b[0] == 192 && b[1] == 168) ||
            (b[0] == 100 && b[1] >= 64 && b[1] <= 127);
    }
    // The default-route source address (no packet is sent), else the first gatewayed private interface.
    public static string PickAddress()
    {
        try
        {
            using (var probe = new Socket(AddressFamily.InterNetwork, SocketType.Dgram, ProtocolType.Udp))
            {
                probe.Connect(IPAddress.Parse("192.0.2.1"), 9);
                var local = ((IPEndPoint)probe.LocalEndPoint).Address;
                if (Private(local)) return local.ToString();
            }
        }
        catch (SocketException) { }
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (nic.OperationalStatus != OperationalStatus.Up || nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            var properties = nic.GetIPProperties();
            bool gateway = false;
            foreach (var g in properties.GatewayAddresses)
                if (g.Address.AddressFamily == AddressFamily.InterNetwork && !g.Address.Equals(IPAddress.Any)) gateway = true;
            if (!gateway) continue;
            foreach (var u in properties.UnicastAddresses)
                if (u.Address.AddressFamily == AddressFamily.InterNetwork && Private(u.Address)) return u.Address.ToString();
        }
        throw new InvalidDataException("No private local network address found. Join the same Wi-Fi as your phone, set WEZBOX_LAN_ADDRESS, or configure a pairing relay.");
    }

    public string Projection()
    {
        lock (gate)
        {
            var output = new MemoryStream();
            using (var json = new Utf8JsonWriter(output))
            {
                json.WriteStartObject();
                json.WriteNumber("version", 1);
                json.WriteString("id", id);
                json.WriteString("state", failure != null ? "failed" : requestId != null ? "request" : origin != null ? "selected" : "waiting");
                json.WriteString("expiresAt", ExpiresAt);
                if (failure != null) json.WriteString("error", failure);
                if (origin != null)
                {
                    json.WriteStartObject("selection");
                    json.WriteString("origin", origin); json.WriteString("target", target);
                    json.WriteEndObject();
                }
                if (requestId != null && failure == null)
                {
                    json.WriteStartObject("request");
                    json.WriteString("origin", origin); json.WriteString("target", target);
                    json.WriteString("requestId", requestId); json.WriteString("code", code);
                    json.WriteString("expiresAt", requestExpiresAt);
                    json.WriteEndObject();
                }
                json.WriteEndObject();
            }
            return Encoding.UTF8.GetString(output.ToArray());
        }
    }

    // Desktop-side, in process: publish the broker request reference for the phone. Write-once.
    public string Publish(string body)
    {
        var fields = Fields(body, "origin", "target", "requestId", "code", "expiresAt");
        WezboxBootstrap.Id(fields["requestId"]);
        if (!Regex.IsMatch(fields["code"], @"\A[0-9A-F]{4}-[0-9A-F]{4}\z")) throw new InvalidDataException("Invalid comparison code.");
        DateTimeOffset.ParseExact(fields["expiresAt"], new[] { "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFK", "yyyy-MM-dd'T'HH:mm:ssK" },
            CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal);
        lock (gate)
        {
            if (DateTimeOffset.UtcNow >= deadline) throw new InvalidDataException("Pairing expired.");
            if (failure != null) throw new InvalidDataException("Pairing already failed.");
            if (origin == null || fields["origin"] != origin || fields["target"] != target) throw new InvalidDataException("Pairing selection mismatch.");
            if (requestId == null) { requestId = fields["requestId"]; code = fields["code"]; requestExpiresAt = fields["expiresAt"]; }
            else if (requestId != fields["requestId"] || code != fields["code"] || requestExpiresAt != fields["expiresAt"])
                throw new InvalidDataException("Pairing request already published.");
        }
        Log("request-published code=" + fields["code"]);
        return Projection();
    }

    // True once the phone has the broker request; it then follows the broker, not this listener.
    public bool Published { get { lock (gate) return requestId != null; } }

    // Desktop-side: end the pairing with a short reason code the phone can show. Write-once;
    // the code vocabulary is fixed by the caller and never carries exception text.
    public bool Fail(string reason)
    {
        if (reason == null || !Regex.IsMatch(reason, @"\A[a-z][a-z-]{0,31}\z")) throw new ArgumentException("Invalid failure reason.");
        lock (gate)
        {
            if (disposed || failure != null) return false;
            failure = reason;
        }
        Log("failed reason=" + reason);
        return true;
    }

    // Waits until a phone poll has received the failed projection.
    public bool WaitFailureSeen(int milliseconds)
    {
        try { return failureSeen.Wait(milliseconds); }
        catch (ObjectDisposedException) { return false; }
    }

    void Log(string line) => WezboxPairingLog.Append(logPath, "lan " + line);

    async Task AcceptLoop()
    {
        while (!stop.IsCancellationRequested)
        {
            TcpClient client;
            try { client = await listener.AcceptTcpClientAsync(stop.Token).ConfigureAwait(false); }
            catch { return; }
            string remote = Remote(client);
            if (!slots.Wait(0)) { Log("busy remote=" + remote); client.Dispose(); continue; }
            _ = Task.Run(async () =>
            {
                try { await Serve(client, remote).ConfigureAwait(false); }
                catch (Exception e) { if (!stop.IsCancellationRequested) Log("connection-error remote=" + remote + " type=" + e.GetType().Name); }
                finally { client.Dispose(); slots.Release(); }
            });
        }
    }

    static string Remote(TcpClient client)
    {
        try { return client.Client.RemoteEndPoint?.ToString() ?? "unknown"; }
        catch { return "unknown"; }
    }

    async Task Serve(TcpClient client, string remote)
    {
        using (var timeout = CancellationTokenSource.CreateLinkedTokenSource(stop.Token))
        using (var tls = new SslStream(client.GetStream(), false))
        {
            timeout.CancelAfter(ConnectionTimeout);
            await tls.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
            {
                ServerCertificate = certificate,
                ClientCertificateRequired = false,
                EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13,
            }, timeout.Token).ConfigureAwait(false);
            var head = new MemoryStream();
            var one = new byte[1];
            while (true)
            {
                if (await tls.ReadAsync(one, timeout.Token).ConfigureAwait(false) != 1) return;
                head.WriteByte(one[0]);
                if (head.Length > HeadLimit) { await Reply(tls, 431, null, timeout.Token); return; }
                var h = head.GetBuffer();
                long n = head.Length;
                if (n >= 4 && h[n - 4] == '\r' && h[n - 3] == '\n' && h[n - 2] == '\r' && h[n - 1] == '\n') break;
            }
            string[] lines = Encoding.ASCII.GetString(head.ToArray()).Split("\r\n");
            string[] start = lines[0].Split(' ');
            if (start.Length != 3 || start[2] != "HTTP/1.1") { await Reply(tls, 400, null, timeout.Token); return; }
            var headers = new Dictionary<string, List<string>>(StringComparer.OrdinalIgnoreCase);
            for (int i = 1; i < lines.Length && lines[i].Length > 0; i++)
            {
                int colon = lines[i].IndexOf(':');
                if (colon <= 0) { await Reply(tls, 400, null, timeout.Token); return; }
                string name = lines[i].Substring(0, colon).Trim();
                if (!headers.TryGetValue(name, out var values)) headers[name] = values = new List<string>();
                values.Add(lines[i].Substring(colon + 1).Trim());
            }
            byte[] body = Array.Empty<byte>();
            if (headers.TryGetValue("Content-Length", out var lengths))
            {
                if (lengths.Count != 1 || !int.TryParse(lengths[0], NumberStyles.None, CultureInfo.InvariantCulture, out int length) || length > BodyLimit)
                { await Reply(tls, 413, null, timeout.Token); return; }
                body = new byte[length];
                await tls.ReadExactlyAsync(body, timeout.Token).ConfigureAwait(false);
            }
            if (headers.ContainsKey("Transfer-Encoding")) { await Reply(tls, 400, null, timeout.Token); return; }
            var (status, json) = Handle(start[0], start[1], headers, body, remote);
            await Reply(tls, status, json, timeout.Token).ConfigureAwait(false);
            if (status == 200 && json != null && json.Contains("\"state\":\"failed\"", StringComparison.Ordinal))
            {
                if (!failureSeen.IsSet) Log("failure-delivered remote=" + remote);
                failureSeen.Set();
            }
        }
    }

    (int, string) Handle(string method, string path, Dictionary<string, List<string>> headers, byte[] body, string remote)
    {
        // Never log the path (it carries the pairing id), headers or the raw body.
        string kind = method == "GET" ? "poll" : method == "POST" ? "selection" : "other";
        var (status, json, note) = Route(method, path, headers, body);
        if (kind == "poll" && status == 200)
        {
            string state = json != null && json.Contains("\"state\":\"", StringComparison.Ordinal)
                ? json.Substring(json.IndexOf("\"state\":\"", StringComparison.Ordinal) + 9).Split('"')[0] : "?";
            bool changed;
            lock (gate) { polls++; changed = lastPoll != state; lastPoll = state; }
            if (changed) Log("poll remote=" + remote + " status=200 state=" + state);
        }
        else Log(kind + " remote=" + remote + " status=" + status.ToString(CultureInfo.InvariantCulture) + (note == null ? "" : " " + note));
        return (status, json);
    }

    (int, string, string) Route(string method, string path, Dictionary<string, List<string>> headers, byte[] body)
    {
        lock (gate) { if (++requests > MaxRequests) return (429, null, "reason=too-many-requests"); }
        string root = "/v1/wezbox/pairings/" + id;
        bool read = path == root, select = path == root + "/selection";
        if (!read && !select) return (404, null, "reason=unknown-path");
        if (headers.ContainsKey("Origin") || headers.ContainsKey("Cookie")) return (403, null, "reason=browser-headers");
        if (!headers.TryGetValue("Authorization", out var auth) || auth.Count != 1 ||
            !CryptographicOperations.FixedTimeEquals(Encoding.ASCII.GetBytes(auth[0]), authorization)) return (401, null, "reason=bad-capability");
        if (DateTimeOffset.UtcNow >= deadline) return (410, null, "reason=expired");
        if (read) return method == "GET" && body.Length == 0 ? (200, Projection(), null) : (404, null, "reason=bad-method");
        if (method != "POST") return (404, null, "reason=bad-method");
        if (!headers.TryGetValue("Content-Type", out var type) || type.Count != 1 ||
            !Regex.IsMatch(type[0], @"\Aapplication/json(?:\s*;\s*charset=utf-8)?\z", RegexOptions.IgnoreCase)) return (415, null, "reason=content-type");
        Dictionary<string, string> fields;
        try
        {
            fields = Fields(new UTF8Encoding(false, true).GetString(body), "origin", "target");
        }
        catch { return (400, null, "reason=schema"); }
        // origin and target are the public broker address and target name the phone chose.
        string chosen = "origin=" + Safe(fields["origin"]) + " target=" + Safe(fields["target"]);
        try { WezboxBootstrap.Broker(fields["origin"]); }
        catch { return (400, null, "reason=origin-not-devtunnel " + chosen); }
        try { WezboxBootstrap.Name(fields["target"]); }
        catch { return (400, null, "reason=invalid-target " + chosen); }
        lock (gate)
        {
            if (origin == null) { origin = fields["origin"]; target = fields["target"]; }
            else if (origin != fields["origin"] || target != fields["target"]) return (409, null, "reason=different-selection " + chosen);
        }
        return (200, Projection(), chosen);
    }

    // Log-safe rendering of phone-supplied text: printable ASCII, bounded.
    static string Safe(string value)
    {
        if (value == null) return "-";
        var text = new StringBuilder();
        foreach (char c in value.Length > 80 ? value.Substring(0, 80) : value)
            text.Append(c > ' ' && c < 127 ? c : '?');
        return text.ToString();
    }

    static async Task Reply(SslStream tls, int status, string json, CancellationToken token)
    {
        string reason = status switch
        {
            200 => "OK", 400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden", 404 => "Not Found", 409 => "Conflict",
            410 => "Gone", 413 => "Payload Too Large", 415 => "Unsupported Media Type", 429 => "Too Many Requests", _ => "Error",
        };
        byte[] payload = Encoding.UTF8.GetBytes(json ?? "{}");
        string head = "HTTP/1.1 " + status.ToString(CultureInfo.InvariantCulture) + " " + reason + "\r\n" +
            "Content-Type: application/json\r\nCache-Control: no-store\r\nConnection: close\r\n" +
            "Content-Length: " + payload.Length.ToString(CultureInfo.InvariantCulture) + "\r\n\r\n";
        await tls.WriteAsync(Encoding.ASCII.GetBytes(head), token).ConfigureAwait(false);
        await tls.WriteAsync(payload, token).ConfigureAwait(false);
        await tls.FlushAsync(token).ConfigureAwait(false);
    }

    // A closed JSON object of exactly these string fields.
    static Dictionary<string, string> Fields(string text, params string[] names)
    {
        using (var document = JsonDocument.Parse(text, new JsonDocumentOptions { MaxDepth = 4 }))
        {
            var root = document.RootElement;
            if (root.ValueKind != JsonValueKind.Object) throw new InvalidDataException("Invalid pairing schema.");
            var result = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (var property in root.EnumerateObject())
            {
                if (Array.IndexOf(names, property.Name) < 0 || property.Value.ValueKind != JsonValueKind.String ||
                    !result.TryAdd(property.Name, property.Value.GetString())) throw new InvalidDataException("Invalid pairing schema.");
            }
            if (result.Count != names.Length) throw new InvalidDataException("Invalid pairing schema.");
            return result;
        }
    }
    static string Iso(DateTimeOffset value) => value.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", CultureInfo.InvariantCulture);
    static string Encode(byte[] bytes) => Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    public void Dispose()
    {
        int seen;
        lock (gate) { if (disposed) return; disposed = true; seen = polls; }
        Log("closed polls=" + seen.ToString(CultureInfo.InvariantCulture));
        stop.Cancel();
        try { listener.Stop(); } catch { }
        certificate.Dispose();
        key.Dispose();
        CryptographicOperations.ZeroMemory(authorization);
    }
}
