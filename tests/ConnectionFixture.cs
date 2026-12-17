using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Threading;

public sealed class WezboxTestEcho : IDisposable
{
    private readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
    public int Port { get; private set; }

    public WezboxTestEcho()
    {
        listener.Start();
        Port = ((IPEndPoint)listener.LocalEndpoint).Port;
        new Thread(() =>
        {
            try
            {
                while (true)
                {
                    TcpClient client = listener.AcceptTcpClient();
                    new Thread(() =>
                    {
                        using (client)
                        {
                            try
                            {
                                NetworkStream stream = client.GetStream();
                                byte[] data = new byte[4096];
                                int count;
                                while ((count = stream.Read(data, 0, data.Length)) > 0)
                                    stream.Write(data, 0, count);
                            }
                            catch (IOException) { }
                            catch (ObjectDisposedException) { }
                        }
                    }) { IsBackground = true }.Start();
                }
            }
            catch (SocketException) { }
            catch (ObjectDisposedException) { }
        }) { IsBackground = true }.Start();
    }

    public void Dispose() { listener.Stop(); }
}

public sealed class WezboxTestReadLock : IDisposable
{
    private readonly FileStream stream;

    public WezboxTestReadLock(string path, int milliseconds)
    {
        stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read);
        new Thread(() =>
        {
            Thread.Sleep(milliseconds);
            Dispose();
        }) { IsBackground = true }.Start();
    }

    public void Dispose() { stream.Dispose(); }
}

public static class WezboxFakeTunnel
{
    public static int Main(string[] args)
    {
        if (Array.IndexOf(args, "start") >= 0)
        {
            Thread.Sleep(Timeout.Infinite);
            return 0;
        }
        if (args.Length > 0 && args[0] == "user")
        {
            if (Environment.GetEnvironmentVariable("WEZBOX_TEST_LOGGED_OUT") == "1")
            {
                Console.Error.WriteLine("Fixture is logged out");
                return 42;
            }
            Console.WriteLine("{\"status\":\"Logged in\"}");
            return 0;
        }
        if (args.Length == 4 && args[0] == "connect" && args[2] == "--access-token" && args[3] == "-")
        {
            Console.InputEncoding = new System.Text.UTF8Encoding(false, true);
            string credential = Console.ReadLine();
            if (credential != "test-only-credential-☃" || Console.Read() != -1) return 43;
            // Deliberately hostile diagnostics: the native connector must discard these before disk.
            Console.WriteLine(credential);
            Console.Error.WriteLine("access-token=" + credential);
            Console.WriteLine("Forwarding from 127.0.0.1:1234 to host port 9879. " + credential);
        }
        else if (args.Length != 2 || args[0] != "connect" ||
            Environment.GetEnvironmentVariable("WEZBOX_TEST_LOGGED_OUT") == "1") return 2;
        var listener = new TcpListener(IPAddress.Loopback, 0);
        listener.Start();
        Console.WriteLine("Forwarding from 127.0.0.1:{0} to host port 9879.",
            ((IPEndPoint)listener.LocalEndpoint).Port);
        while (true)
        {
            TcpClient client = listener.AcceptTcpClient();
            new Thread(() =>
            {
                using (client)
                using (var upstream = new TcpClient())
                {
                    try
                    {
                        upstream.Connect(IPAddress.Loopback,
                            int.Parse(Environment.GetEnvironmentVariable("WEZBOX_TEST_TARGET")));
                        NetworkStream incoming = client.GetStream();
                        NetworkStream outgoing = upstream.GetStream();
                        new Thread(() =>
                        {
                            try { outgoing.CopyTo(incoming); }
                            catch (IOException) { }
                            catch (ObjectDisposedException) { }
                            catch (InvalidOperationException) { }
                            client.Close();
                        }) { IsBackground = true }.Start();
                        incoming.CopyTo(outgoing);
                    }
                    catch (SocketException) { }
                    catch (IOException) { }
                    catch (ObjectDisposedException) { }
                    catch (InvalidOperationException) { }
                }
            }) { IsBackground = true }.Start();
        }
    }
}
