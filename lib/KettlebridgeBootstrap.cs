using System;
using System.IO;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;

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
