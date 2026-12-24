using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

// Native-only KBW1 primitives. No browser, IPC or diagnostic surface sees credentials.
public static class WezboxKettlebridge
{
    static readonly UTF8Encoding Utf8 = new UTF8Encoding(false, true);
    public static string Encode(byte[] bytes) => Convert.ToBase64String(bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_');
    public static byte[] Decode(string value)
    {
        if (value == null || !Regex.IsMatch(value, "^[A-Za-z0-9_-]+$") || value.Length % 4 == 1)
            throw new InvalidDataException("Invalid base64url.");
        byte[] bytes = Convert.FromBase64String(value.Replace('-', '+').Replace('_', '/') + new string('=', (4 - value.Length % 4) % 4));
        if (Encode(bytes) != value) throw new InvalidDataException("Noncanonical base64url.");
        return bytes;
    }
    public static string Hash(byte[] bytes) => Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();
    public static string TextHash(string text) => Hash(Utf8.GetBytes(text));
    public static string Fingerprint(RSA rsa) => Hash(rsa.ExportSubjectPublicKeyInfo());
    public static string Sign(RSA rsa, string text) => Encode(rsa.SignData(Utf8.GetBytes(text), HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1));
    public static string Csr(RSA rsa) => new CertificateRequest("CN=Kettlebridge client", rsa, HashAlgorithmName.SHA256, RSASignaturePadding.Pkcs1).CreateSigningRequestPem();
    public static string Origin(string text)
    {
        if (!Uri.TryCreate(text, UriKind.Absolute, out Uri uri) || uri.Scheme != "https" ||
            !string.IsNullOrEmpty(uri.UserInfo) || uri.AbsolutePath != "/" || uri.Query != "" || uri.Fragment != "" ||
            uri.HostNameType != UriHostNameType.Dns || text.Any(char.IsControl))
            throw new InvalidDataException("Use a trusted HTTPS broker origin without a path, query or credentials.");
        return uri.GetLeftPart(UriPartial.Authority).TrimEnd('/');
    }
    public static JsonElement Json(string text)
    {
        using (var doc = JsonDocument.Parse(text, new JsonDocumentOptions { MaxDepth = 12 }))
        {
            CheckDuplicates(doc.RootElement);
            return doc.RootElement.Clone();
        }
    }
    static void CheckDuplicates(JsonElement value)
    {
        if (value.ValueKind == JsonValueKind.Object)
        {
            var names = new HashSet<string>(StringComparer.Ordinal);
            foreach (var field in value.EnumerateObject())
            {
                if (!names.Add(field.Name)) throw new InvalidDataException("Duplicate JSON field.");
                CheckDuplicates(field.Value);
            }
        }
        else if (value.ValueKind == JsonValueKind.Array)
            foreach (var item in value.EnumerateArray()) CheckDuplicates(item);
    }
    static void Fields(JsonElement value, string names)
    {
        if (value.ValueKind != JsonValueKind.Object || !new HashSet<string>(value.EnumerateObject().Select(p => p.Name), StringComparer.Ordinal).SetEquals(names.Split(',')))
            throw new InvalidDataException("Unsupported KBW1 schema.");
    }
    static string S(JsonElement value, string name) => value.GetProperty(name).GetString();
    static void Binding(JsonElement value, string name, string expected)
    {
        if (!string.Equals(S(value, name), expected, StringComparison.Ordinal)) throw new InvalidDataException("KBW1 binding mismatch.");
    }
    public static string Proof(string action, string run, string id, string challenge, string digest, string cipherHash)
    {
        if (action != "poll" && action != "cancel" && action != "ack") throw new InvalidDataException("Invalid proof action.");
        return "KBW1\n" + action + "\n" + run + "\n" + id + "\n" + challenge + "\n" + digest + (action == "ack" ? "\n" + cipherHash : "");
    }
    public static DateTimeOffset Deadline(string value) => DateTimeOffset.ParseExact(value,
        new[] { "yyyy-MM-dd'T'HH:mm:ss.FFFFFFFK", "yyyy-MM-dd'T'HH:mm:ssK" }, System.Globalization.CultureInfo.InvariantCulture,
        System.Globalization.DateTimeStyles.AssumeUniversal).ToUniversalTime();
    public static void ValidateReceipt(string text, string origin, string payload, string fingerprint, DateTimeOffset now)
    {
        var r = Json(text);
        Fields(r, "requestId,runId,challenge,digest,fingerprint,code,approvalUrl,expiresAt");
        if (Decode(S(r, "requestId")).Length != 32 || Decode(S(r, "challenge")).Length != 32 ||
            !Guid.TryParseExact(S(r, "runId"), "D", out _)) throw new InvalidDataException("Invalid request identity.");
        Binding(r, "digest", TextHash(payload)); Binding(r, "fingerprint", fingerprint);
        string code = TextHash(S(r, "requestId") + "\n" + S(r, "digest")).Substring(0, 8).ToUpperInvariant();
        Binding(r, "code", code.Substring(0, 4) + "-" + code.Substring(4));
        Binding(r, "approvalUrl", origin + "/wezbox/approve#" + S(r, "requestId"));
        DateTimeOffset expiry = Deadline(S(r, "expiresAt"));
        if (expiry <= now || expiry > now.AddSeconds(185)) throw new InvalidDataException("Invalid approval deadline.");
    }
    public static string Decrypt(RSA rsa, string boxJson, string run, string id, string digest)
    {
        var box = Json(boxJson);
        Fields(box, "version,requestId,runId,digest,key,iv,tag,ciphertext");
        if (box.GetProperty("version").GetInt32() != 1) throw new InvalidDataException("Unsupported grant version.");
        Binding(box, "runId", run); Binding(box, "requestId", id); Binding(box, "digest", digest);
        byte[] wrapped = Decode(S(box, "key")), iv = Decode(S(box, "iv")), tag = Decode(S(box, "tag")), ciphertext = Decode(S(box, "ciphertext"));
        if (wrapped.Length != 384 || iv.Length != 12 || tag.Length != 16 || ciphertext.Length > 49152)
            throw new InvalidDataException("Invalid encrypted grant.");
        byte[] key = rsa.Decrypt(wrapped, RSAEncryptionPadding.OaepSHA256), plain = new byte[ciphertext.Length];
        try
        {
            if (key.Length != 32) throw new InvalidDataException("Invalid AES key.");
            using (var aes = new AesGcm(key, 16)) aes.Decrypt(iv, ciphertext, tag, plain, Utf8.GetBytes("KBW1\ngrant\n" + run + "\n" + id + "\n" + digest));
            return Utf8.GetString(plain);
        }
        finally { CryptographicOperations.ZeroMemory(key); CryptographicOperations.ZeroMemory(plain); }
    }
    public static void ValidateGrant(RSA rsa, string json, string run, string id, string digest, string target, string version, DateTimeOffset now)
    {
        var g = Json(json);
        Fields(g, "version,requestId,runId,digest,target,username,tunnelId,port,weztermVersion,caPem,clientPem,clientKeyFingerprint,token,expiresAt");
        if (g.GetProperty("version").GetInt32() != 1) throw new InvalidDataException("Unsupported grant version.");
        Binding(g, "runId", run); Binding(g, "requestId", id); Binding(g, "digest", digest);
        Binding(g, "target", target); Binding(g, "weztermVersion", version); Binding(g, "clientKeyFingerprint", Fingerprint(rsa));
        string user = S(g, "username"), token = S(g, "token");
        if (string.IsNullOrEmpty(user) || user.Length > 256 || user.Any(char.IsControl) ||
            !Regex.IsMatch(S(g, "tunnelId"), "^[a-zA-Z0-9][a-zA-Z0-9.-]{2,150}$") ||
            g.GetProperty("port").GetInt32() < 1 || g.GetProperty("port").GetInt32() > 65535 ||
            string.IsNullOrEmpty(token) || token.Length > 16384 || token.Any(char.IsWhiteSpace)) throw new InvalidDataException("Invalid grant fields.");
        DateTimeOffset expiry = Deadline(S(g, "expiresAt"));
        if (expiry <= now.AddSeconds(5) || expiry > now.AddHours(24)) throw new InvalidDataException("Grant expired or exceeds lifetime policy.");
        // exp is lifetime metadata, not local validation of a service-token signature.
        if (token.Split('.').Length == 3)
        {
            var claims = Json(Utf8.GetString(Decode(token.Split('.')[1])));
            if (DateTimeOffset.FromUnixTimeSeconds(claims.GetProperty("exp").GetInt64()) < expiry)
                throw new InvalidDataException("Grant exceeds token lifetime.");
        }
        using (var ca = Certificate(S(g, "caPem")))
        using (var leaf = Certificate(S(g, "clientPem")))
        using (var leafKey = leaf.GetRSAPublicKey())
        using (var chain = new X509Chain())
        {
            if (leafKey == null || leafKey.KeySize != 3072 || Fingerprint(leafKey) != Fingerprint(rsa) ||
                !leaf.SubjectName.RawData.SequenceEqual(new X500DistinguishedName("CN=\"" + user.Replace("\"", "\"\"") + "\"").RawData) ||
                new DateTimeOffset(leaf.NotAfter.ToUniversalTime()) < expiry || new DateTimeOffset(ca.NotAfter.ToUniversalTime()) < expiry ||
                new DateTimeOffset(leaf.NotAfter.ToUniversalTime()) > now.AddHours(24) ||
                new DateTimeOffset(leaf.NotAfter.ToUniversalTime()) > expiry.AddSeconds(1))
                throw new InvalidDataException("Unexpected client certificate key, identity or lifetime.");
            var basic = leaf.Extensions.OfType<X509BasicConstraintsExtension>().SingleOrDefault();
            var caBasic = ca.Extensions.OfType<X509BasicConstraintsExtension>().SingleOrDefault();
            var eku = leaf.Extensions.OfType<X509EnhancedKeyUsageExtension>().SingleOrDefault();
            var usage = leaf.Extensions.OfType<X509KeyUsageExtension>().SingleOrDefault();
            if (basic == null || basic.CertificateAuthority || caBasic == null || !caBasic.CertificateAuthority ||
                eku == null || eku.EnhancedKeyUsages.Count != 1 || eku.EnhancedKeyUsages[0].Value != "1.3.6.1.5.5.7.3.2" ||
                usage == null || usage.KeyUsages != (X509KeyUsageFlags.DigitalSignature | X509KeyUsageFlags.KeyEncipherment))
                throw new InvalidDataException("Unexpected client certificate policy.");
            chain.ChainPolicy.TrustMode = X509ChainTrustMode.CustomRootTrust;
            chain.ChainPolicy.CustomTrustStore.Add(ca); chain.ChainPolicy.RevocationMode = X509RevocationMode.NoCheck;
            chain.ChainPolicy.DisableCertificateDownloads = true; chain.ChainPolicy.VerificationTime = now.UtcDateTime;
            chain.ChainPolicy.ApplicationPolicy.Add(new Oid("1.3.6.1.5.5.7.3.2"));
            if (!chain.Build(leaf) || chain.ChainElements.Count != 2 || !chain.ChainElements[1].Certificate.RawData.SequenceEqual(ca.RawData))
                throw new InvalidDataException("Untrusted client certificate chain.");
        }
    }
    static X509Certificate2 Certificate(string pem)
    {
        if (pem == null || pem.Length > 8192 || !Regex.IsMatch(pem, @"\A-----BEGIN CERTIFICATE-----\r?\n[A-Za-z0-9+/=\r\n]+-----END CERTIFICATE-----\s*\z"))
            throw new InvalidDataException("Expected exactly one public certificate.");
        return X509Certificate2.CreateFromPem(pem);
    }
    static IOException RequestFailure(string code)
    {
        var error = new IOException("Kettlebridge request failed."); error.Data["KettlebridgeCode"] = code; return error;
    }
    public static string Post(string origin, string route, string json)
    {
        if (Origin(origin) != origin || !new[] { "requests", "poll", "cancel", "ack" }.Contains(route)) throw new InvalidDataException("Invalid broker destination.");
        using (var handler = new HttpClientHandler { AllowAutoRedirect = false, UseCookies = false })
        using (var client = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(15) })
        using (var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15)))
        using (var request = new HttpRequestMessage(HttpMethod.Post, origin + "/wezbox/" + route))
        {
            // Informational interstitial bypass only; this is not authentication.
            request.Headers.Add("X-Tunnel-Skip-AntiPhishing-Page", "1");
            request.Content = new StringContent(json, Utf8, "application/json");
            string code = "network";
            try
            {
                using (var response = client.Send(request, HttpCompletionOption.ResponseHeadersRead, timeout.Token))
                {
                    if (!response.IsSuccessStatusCode) { code = "http-" + ((int)response.StatusCode).ToString(System.Globalization.CultureInfo.InvariantCulture); throw new IOException(); }
                    if (response.Content.Headers.ContentType?.MediaType != "application/json") { code = "response-type"; throw new IOException(); }
                    using (var stream = response.Content.ReadAsStream())
                    using (var output = new MemoryStream())
                    {
                        byte[] buffer = new byte[4096]; int count;
                        while ((count = stream.ReadAsync(buffer.AsMemory(), timeout.Token).AsTask().GetAwaiter().GetResult()) > 0)
                        {
                            if (output.Length + count > 65536) { code = "response-size"; throw new IOException(); }
                            output.Write(buffer, 0, count);
                        }
                        code = "response-json";
                        string text = Utf8.GetString(output.ToArray()); Json(text); return text;
                    }
                }
            }
            catch (HttpRequestException error)
            {
                for (Exception cause = error; cause != null; cause = cause.InnerException)
                    if (cause is System.Security.Authentication.AuthenticationException) { code = "tls"; break; }
                    else if (cause is OperationCanceledException) code = "timeout";
                throw RequestFailure(code);
            }
            catch (OperationCanceledException) { throw RequestFailure("timeout"); }
            catch { throw RequestFailure(code); }
        }
    }
    public static Process Connect(string executable, string tunnel, string token, string stdout, string stderr)
    {
        var info = new ProcessStartInfo(executable) { UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
            StandardInputEncoding = new UTF8Encoding(false) };
        foreach (string arg in new[] { "connect", tunnel, "--access-token", "-" }) info.ArgumentList.Add(arg);
        File.WriteAllText(stdout, ""); File.WriteAllText(stderr, "");
        Process process = Process.Start(info);
        _ = Pump(process.StandardOutput, stdout); _ = Pump(process.StandardError, stderr);
        try { process.StandardInput.WriteLine(token); process.StandardInput.Close(); return process; }
        catch { try { process.Kill(); } catch { } process.Dispose(); throw new IOException("Credential tunnel start failed."); }
    }
    static async Task Pump(StreamReader reader, string path)
    {
        // Allowlist complete bounded records, not credential-pattern replacement. Redaction precedes disk.
        var line = new StringBuilder(); char[] data = new char[1024]; bool overflow = false; long written = 0;
        try
        {
            int count;
            while ((count = await reader.ReadAsync(data, 0, data.Length).ConfigureAwait(false)) > 0)
                for (int i = 0; i < count; i++)
                {
                    if (data[i] == '\n')
                    {
                        string clean = overflow ? null : Diagnostic(line.ToString().TrimEnd('\r'));
                        if (clean != null && written < 1048576) { File.AppendAllText(path, clean + "\n", Utf8); written += clean.Length + 1; }
                        line.Clear(); overflow = false;
                    }
                    else if (line.Length < 2048) line.Append(data[i]); else overflow = true;
                }
        }
        catch { /* Diagnostics cannot surface raw CLI errors or escape process custody. */ }
    }
    public static string Diagnostic(string line)
    {
        var m = Regex.Match(line, @"^(?:SSH: )?Forwarding from 127\.0\.0\.1:(\d{1,5}) to host port (\d{1,5})\.$");
        if (m.Success) return "Forwarding from 127.0.0.1:" + m.Groups[1].Value + " to host port " + m.Groups[2].Value + ".";
        if (line == "Connection to client tunnel relay lost" || line == "Connection to client tunnel relay restored") return line;
        return null;
    }
}

public sealed class WezboxKettlebridgePage : IDisposable
{
    readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
    readonly byte[] html, qr, app;
    readonly string host;
    volatile string status;
    public string Url { get; }
    public WezboxKettlebridgePage(string htmlPath, string qrPath, string appPath, string initialStatus)
    {
        html = File.ReadAllBytes(htmlPath); qr = File.ReadAllBytes(qrPath); app = File.ReadAllBytes(appPath);
        status = initialStatus; listener.Start(8);
        host = "127.0.0.1:" + ((IPEndPoint)listener.LocalEndpoint).Port;
        Url = "http://" + host + "/";
        _ = Serve();
    }
    // Only the native caller passes this closed projection: display status or a
    // short-lived bootstrap QR capability, never broker credentials or private keys.
    public void SetStatus(string json) { status = json; }
    async Task Serve()
    {
        try
        {
            while (true)
            {
                using (var client = await listener.AcceptTcpClientAsync().ConfigureAwait(false))
                {
                    client.ReceiveTimeout = 1500; client.SendTimeout = 1500;
                    try { Respond(client); } catch { }
                }
            }
        }
        catch (SocketException) { }
        catch (ObjectDisposedException) { }
    }
    void Respond(TcpClient client)
    {
        using (var stream = client.GetStream())
        {
            var bytes = new List<byte>(); int b;
            while (bytes.Count < 8192 && (b = stream.ReadByte()) != -1)
            {
                bytes.Add((byte)b); int n = bytes.Count;
                if (n >= 4 && bytes[n-4] == 13 && bytes[n-3] == 10 && bytes[n-2] == 13 && bytes[n-1] == 10) break;
            }
            string[] lines = Encoding.ASCII.GetString(bytes.ToArray()).Split(new[] { "\r\n" }, StringSplitOptions.None);
            var hosts = lines.Skip(1).Where(l => l.StartsWith("Host:", StringComparison.OrdinalIgnoreCase)).ToArray();
            if (bytes.Count >= 8192 || hosts.Length != 1 || hosts[0].Substring(5).Trim() != host ||
                lines.Any(l => l.StartsWith("Origin:", StringComparison.OrdinalIgnoreCase)) ||
                lines.Any(l => l.StartsWith("Transfer-Encoding:", StringComparison.OrdinalIgnoreCase)) ||
                lines.Any(l => l.StartsWith("Content-Length:", StringComparison.OrdinalIgnoreCase) && l.Substring(15).Trim() != "0"))
            { Send(stream, 403, "text/plain", Encoding.ASCII.GetBytes("Rejected")); return; }
            string path = lines[0];
            if (path == "GET / HTTP/1.1") Send(stream, 200, "text/html; charset=utf-8", html);
            else if (path == "GET /qr.js HTTP/1.1") Send(stream, 200, "text/javascript", qr);
            else if (path == "GET /app.js HTTP/1.1") Send(stream, 200, "text/javascript", app);
            else if (path == "GET /status HTTP/1.1") Send(stream, 200, "application/json", Encoding.UTF8.GetBytes(status));
            else Send(stream, 404, "text/plain", Encoding.ASCII.GetBytes("Not found"));
        }
    }
    static void Send(NetworkStream stream, int code, string type, byte[] body)
    {
        string headers = "HTTP/1.1 " + code + " Result\r\nConnection: close\r\nContent-Type: " + type +
            "\r\nContent-Length: " + body.Length + "\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n" +
            "Content-Security-Policy: default-src 'none'; script-src 'self'; connect-src 'self'; img-src 'none'; style-src 'none'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'\r\n\r\n";
        byte[] prefix = Encoding.ASCII.GetBytes(headers); stream.Write(prefix, 0, prefix.Length); stream.Write(body, 0, body.Length);
    }
    public void Dispose() { listener.Stop(); }
}
