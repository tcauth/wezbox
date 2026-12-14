using System;
using System.Diagnostics;
using System.IO;
using System.Threading;

// Native event wait for the PowerShell bootstrap. No periodic JSON reads or
// wakeups are needed while connected; the timeout is only a pending-write retry.
public sealed class WezboxClientEvents : IDisposable
{
    private readonly AutoResetEvent changed = new AutoResetEvent(false);
    private readonly FileSystemWatcher watcher;
    private Process gui;
    private Process tunnel;
    private int disposed;

    public WezboxClientEvents(string directory)
    {
        watcher = new FileSystemWatcher(directory, "*.json");
        watcher.NotifyFilter = NotifyFilters.FileName | NotifyFilters.LastWrite;
        watcher.Changed += OnFile;
        watcher.Created += OnFile;
        watcher.Renamed += OnRename;
        watcher.Error += OnError;
        watcher.EnableRaisingEvents = true;
    }

    private void Signal()
    {
        if (Volatile.Read(ref disposed) != 0) return;
        try { changed.Set(); } catch (ObjectDisposedException) { }
    }

    private void OnFile(object sender, FileSystemEventArgs e)
    {
        if (IsInput(e.Name)) Signal();
    }

    private void OnRename(object sender, RenamedEventArgs e)
    {
        if (IsInput(e.Name)) Signal();
    }

    private static bool IsInput(string name)
    {
        return name == "reconnect.json" || name == "presence.json";
    }

    private void OnError(object sender, ErrorEventArgs e) { Signal(); }
    private void OnExit(object sender, EventArgs e) { Signal(); }

    public void ObserveGui(Process value) { Observe(ref gui, value); }
    public void ObserveTunnel(Process value) { Observe(ref tunnel, value); }

    private void Observe(ref Process current, Process value)
    {
        if (current != null) current.Exited -= OnExit;
        current = value;
        if (value == null) return;
        value.EnableRaisingEvents = true;
        value.Exited += OnExit;
        if (value.HasExited) Signal();
    }

    public void Wait(int retryMilliseconds)
    {
        changed.WaitOne(retryMilliseconds);
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0) return;
        watcher.Dispose();
        if (gui != null) gui.Exited -= OnExit;
        if (tunnel != null) tunnel.Exited -= OnExit;
        changed.Dispose();
    }
}
