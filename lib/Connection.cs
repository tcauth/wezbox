using System;
using System.Collections.Generic;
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
        uint owner;
        GetWindowThreadProcessId(GetForegroundWindow(), out owner);
        return owner == processId;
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
