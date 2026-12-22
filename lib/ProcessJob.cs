using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

public static class WezboxProcessJob
{
    // Children inherit the job before they can spawn their own processes.
    private static IntPtr handle;

    [StructLayout(LayoutKind.Sequential)]
    private struct BasicLimits
    {
        public long ProcessTime, JobTime;
        public uint Flags;
        public UIntPtr MinimumWorkingSet, MaximumWorkingSet;
        public uint ActiveProcesses;
        public UIntPtr Affinity;
        public uint Priority, SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct IoCounters
    {
        public ulong ReadOperations, WriteOperations, OtherOperations;
        public ulong ReadBytes, WriteBytes, OtherBytes;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ExtendedLimits
    {
        public BasicLimits Basic;
        public IoCounters Io;
        public UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool SetInformationJobObject(IntPtr job, int type, ref ExtendedLimits limits, uint size);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool member);
    [DllImport("kernel32.dll")]
    private static extern bool CloseHandle(IntPtr value);

    public static void Attach()
    {
        if (handle != IntPtr.Zero) return;
        IntPtr job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
        var limits = new ExtendedLimits();
        limits.Basic.Flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        if (!SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf<ExtendedLimits>()) ||
            !AssignProcessToJobObject(job, Process.GetCurrentProcess().Handle))
        {
            int error = Marshal.GetLastWin32Error();
            CloseHandle(job);
            throw new Win32Exception(error);
        }
        handle = job;
    }

    public static void Include(Process process)
    {
        if (RuntimeInformation.IsOSPlatform(OSPlatform.OSX))
        {
            IncludeMac(process);
            return;
        }
        if (handle == IntPtr.Zero) throw new InvalidOperationException("Attach the wrapper first.");
        bool member;
        if (!IsProcessInJob(process.Handle, handle, out member))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        if (!member && !AssignProcessToJobObject(handle, process.Handle))
            throw new Win32Exception(Marshal.GetLastWin32Error());
    }

    private const int MacPollMilliseconds = 250;
    private const int MacStartupMilliseconds = 15000;
    private const int MacStopMilliseconds = 2000;
    private static readonly object macAttachLock = new object();
    private static int macOwnerPid;
    private static long macOwnerStarted;
    private static volatile bool macReady;
    private static string macEndpointRoot;
    private static Process macGuardian;
    private static Task macMonitor;
    private static Task macStopMonitor;

    public static string MacEndpointRoot { get { return macEndpointRoot; } }
    public static Process MacGuardian { get { return macGuardian; } }

    [DllImport("/usr/lib/libSystem.B.dylib", EntryPoint = "getpid")]
    private static extern int MacGetPid();
    [DllImport("/usr/lib/libSystem.B.dylib", EntryPoint = "getppid")]
    private static extern int MacGetParentPid();
    [DllImport("/usr/lib/libSystem.B.dylib", EntryPoint = "setsid", SetLastError = true)]
    private static extern int MacSetSid();
    [DllImport("/usr/lib/libSystem.B.dylib", EntryPoint = "getpgrp")]
    private static extern int MacGetProcessGroup();
    [DllImport("/usr/lib/libSystem.B.dylib", EntryPoint = "getpgid", SetLastError = true)]
    private static extern int MacGetProcessGroupOf(int pid);
    [DllImport("/usr/lib/libSystem.B.dylib", EntryPoint = "getsid", SetLastError = true)]
    private static extern int MacGetSession(int pid);
    [DllImport("/usr/lib/libSystem.B.dylib", EntryPoint = "kill", SetLastError = true)]
    private static extern int MacKill(int pid, int signal);
    [DllImport("/usr/lib/libSystem.B.dylib", EntryPoint = "mkdir", SetLastError = true)]
    private static extern int MacMakeDirectory([MarshalAs(UnmanagedType.LPUTF8Str)] string path, uint mode);

    private static void RequireMac()
    {
        if (!RuntimeInformation.IsOSPlatform(OSPlatform.OSX))
            throw new PlatformNotSupportedException("Guarded process groups require native macOS.");
    }

    // Every call opens a fresh Process observation; never reuse cached StartTime data
    // to decide whether a PID still belongs to the expected lifetime.
    public static bool IsSameProcess(int pid, long started)
    {
        if (pid <= 0 || started <= 0) return false;
        try
        {
            using (var process = Process.GetProcessById(pid))
            {
                if (process.HasExited || process.StartTime.ToUniversalTime().Ticks != started) return false;
                process.Refresh();
                return !process.HasExited && process.StartTime.ToUniversalTime().Ticks == started;
            }
        }
        catch (ArgumentException) { return false; }
        catch (InvalidOperationException) { return false; }
        catch (Win32Exception) { return false; }
        catch (NotSupportedException) { return false; }
    }

    private static long CurrentStarted()
    {
        using (var process = Process.GetCurrentProcess())
            return process.StartTime.ToUniversalTime().Ticks;
    }

    private static string Number(long value)
    {
        return value.ToString(CultureInfo.InvariantCulture);
    }

    private static void ValidateMacRoot(string root)
    {
        // Absolute pipe names bypass .NET's TMPDIR-dependent CoreFxPipe_ path.
        if (root == null || !Regex.IsMatch(root, @"\A/tmp/wezbox-[0-9a-f]{32}\z", RegexOptions.CultureInvariant))
            throw new ArgumentException("Expected /tmp/wezbox- followed by 32 lowercase hex digits.", nameof(root));
    }

    private static void ValidateMacIdentity(int pid, long started, string name)
    {
        if (pid <= 1 || started <= 0 || !IsSameProcess(pid, started))
            throw new InvalidOperationException(name + " process identity is not live.");
    }

    private static bool IsMacMember(int pid, long started, int group)
    {
        return IsSameProcess(pid, started) && MacGetProcessGroupOf(pid) == group &&
            MacGetSession(pid) == group && IsSameProcess(pid, started);
    }

    public static void AttachMac(string shell, string watchdogScript, int launcherPid,
        long launcherStarted, string endpointRoot)
    {
        RequireMac();
        ValidateMacRoot(endpointRoot);
        if (string.IsNullOrEmpty(shell) || !Path.IsPathFullyQualified(shell) || !File.Exists(shell))
            throw new ArgumentException("The guardian requires an absolute pwsh executable path.", nameof(shell));
        if (string.IsNullOrEmpty(watchdogScript) || !Path.IsPathFullyQualified(watchdogScript) || !File.Exists(watchdogScript))
            throw new ArgumentException("The guardian requires an absolute watchdog script path.", nameof(watchdogScript));

        lock (macAttachLock)
        {
            if (macOwnerPid != 0) throw new InvalidOperationException("The Mac worker is already attached.");
            int ownerPid = MacGetPid();
            long ownerStarted = CurrentStarted();
            ValidateMacIdentity(launcherPid, launcherStarted, "Launcher");
            if (MacGetParentPid() != launcherPid || ownerPid == launcherPid)
                throw new InvalidOperationException("AttachMac requires a fresh direct child of the launcher.");
            int session = MacSetSid();
            if (session != ownerPid)
                throw new Win32Exception(Marshal.GetLastWin32Error(), "setsid did not create the worker's own session.");

            // From here failure must terminate this newly owned group before tools
            // can launch. This worker itself anchors the numeric group identity.
            macOwnerPid = ownerPid;
            macOwnerStarted = ownerStarted;
            macEndpointRoot = endpointRoot;
            try
            {
                if (MacGetProcessGroup() != ownerPid || MacGetSession(0) != ownerPid ||
                    MacGetParentPid() != launcherPid || !IsSameProcess(launcherPid, launcherStarted))
                    throw new InvalidOperationException("Worker session or launcher identity changed during attach.");

                var info = new ProcessStartInfo(shell);
                info.UseShellExecute = false;
                info.RedirectStandardOutput = true;
                info.RedirectStandardError = true;
                foreach (string argument in new[] { "-NoLogo", "-NoProfile", "-NonInteractive", "-File", watchdogScript,
                    "-OwnerPid", Number(ownerPid), "-OwnerStarted", Number(ownerStarted),
                    "-LauncherPid", Number(launcherPid), "-LauncherStarted", Number(launcherStarted),
                    "-EndpointRoot", endpointRoot })
                    info.ArgumentList.Add(argument);
                macGuardian = Process.Start(info);
                if (macGuardian == null) throw new InvalidOperationException("The guardian did not start.");
                int guardianPid = macGuardian.Id;
                long guardianStarted = macGuardian.StartTime.ToUniversalTime().Ticks;
                // Drain errors without retaining unbounded text or depending on
                // a runspace callback on the blocked PowerShell thread.
                _ = macGuardian.StandardError.BaseStream.CopyToAsync(Stream.Null);
                macMonitor = Task.Factory.StartNew(() => MonitorMacWorker(ownerPid, ownerStarted,
                    guardianPid, guardianStarted, launcherPid, launcherStarted, endpointRoot),
                    CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);

                string ready;
                using (var timeout = new CancellationTokenSource(MacStartupMilliseconds))
                    ready = ReadMacFrame(macGuardian.StandardOutput.BaseStream, 512, timeout.Token)
                        .WaitAsync(timeout.Token).GetAwaiter().GetResult();
                string expected = "READY " + Number(ownerPid) + " " + Number(ownerStarted) + " " +
                    Number(launcherPid) + " " + Number(launcherStarted) + " " +
                    Number(guardianPid) + " " + Number(guardianStarted);
                if (ready != expected || !IsMacMember(guardianPid, guardianStarted, ownerPid) ||
                    !IsSameProcess(launcherPid, launcherStarted))
                    throw new InvalidOperationException("Guardian READY handshake or process identity was invalid.");
                ValidatePrivateMacRoot(endpointRoot);
                macReady = true;
                // Recheck after publishing readiness to the independent monitor.
                if (!IsMacMember(guardianPid, guardianStarted, ownerPid))
                    throw new InvalidOperationException("The guardian exited during startup.");
                // READY has exactly one reader. A stop arriving before this
                // independent reader starts remains buffered on the same pipe.
                macStopMonitor = Task.Factory.StartNew(() => MonitorMacStop(macGuardian.StandardOutput.BaseStream,
                    ownerPid, ownerStarted, guardianPid, guardianStarted, launcherPid, launcherStarted, endpointRoot),
                    CancellationToken.None, TaskCreationOptions.LongRunning, TaskScheduler.Default);
            }
            catch
            {
                TerminateMacGroup(ownerPid, ownerPid, ownerStarted, macReady ? endpointRoot : null);
                throw; // Only reachable if native SIGKILL failed.
            }
        }
    }

    private static void IncludeMac(Process process)
    {
        RequireMac();
        if (!macReady || macOwnerPid == 0) throw new InvalidOperationException("Attach the Mac worker first.");
        if (process == null) throw new ArgumentNullException(nameof(process));
        int pid = process.Id;
        long started = process.StartTime.ToUniversalTime().Ticks;
        if (MacGetPid() != macOwnerPid || !IsMacMember(macOwnerPid, macOwnerStarted, macOwnerPid) ||
            !IsMacMember(pid, started, macOwnerPid))
            throw new InvalidOperationException("The process is not already in this worker's guarded session and group.");
        // No reassignment: a child that calls setsid/setpgid escapes this contract.
    }

    private static void MonitorMacWorker(int ownerPid, long ownerStarted, int guardianPid,
        long guardianStarted, int launcherPid, long launcherStarted, string root)
    {
        try
        {
            while (IsMacMember(guardianPid, guardianStarted, ownerPid) &&
                IsSameProcess(launcherPid, launcherStarted))
                Thread.Sleep(MacPollMilliseconds);
        }
        finally
        {
            TerminateMacGroup(ownerPid, ownerPid, ownerStarted, macReady ? root : null);
        }
    }

    private static void MonitorMacStop(Stream stream, int ownerPid, long ownerStarted, int guardianPid,
        long guardianStarted, int launcherPid, long launcherStarted, string root)
    {
        try
        {
            string frame = ReadMacFrame(stream, 512, CancellationToken.None).GetAwaiter().GetResult();
            string expected = "STOP " + Number(ownerPid) + " " + Number(ownerStarted) + " " +
                Number(launcherPid) + " " + Number(launcherStarted) + " " +
                Number(guardianPid) + " " + Number(guardianStarted);
            if (frame != expected || !macReady || MacGetPid() != ownerPid ||
                !IsMacMember(ownerPid, ownerStarted, ownerPid) ||
                !IsMacMember(guardianPid, guardianStarted, ownerPid) ||
                !IsSameProcess(launcherPid, launcherStarted))
                throw new InvalidDataException("Guardian STOP frame or process identity was invalid.");
            // Only the live, identity-bound guardian can authorize success. This
            // thread must work even when PowerShell is blocked in approval/input.
            Environment.Exit(0);
        }
        finally
        {
            // Exit does not unwind finally. EOF, malformed frames and every
            // other return/failure instead take the nonzero forced-cleanup path.
            TerminateMacGroup(ownerPid, ownerPid, ownerStarted, root);
        }
    }

    private static void ValidatePrivateMacRoot(string root)
    {
        ValidateMacRoot(root);
        var directory = new DirectoryInfo(root);
        directory.Refresh();
        if (!directory.Exists || (directory.Attributes & FileAttributes.ReparsePoint) != 0 ||
            File.GetUnixFileMode(root) != (UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute))
            throw new IOException("The guardian endpoint root must be a private, non-link 0700 directory.");
    }

    private static void CleanupMacEndpoints(string root)
    {
        // Never recurse, follow a replacement root link, or remove unrelated files.
        // Each failure is independent; cleanup must not prevent group termination.
        try { ValidatePrivateMacRoot(root); }
        catch { return; }
        try { File.Delete(root + "/bridge"); } catch { }
        try { File.Delete(root + "/stop"); } catch { }
        try { Directory.Delete(root, false); } catch { }
    }

    private static void TerminateMacGroup(int group, int anchorPid, long anchorStarted, string root)
    {
        RequireMac();
        try
        {
            if (root != null) CleanupMacEndpoints(root);
        }
        finally
        {
            // Only a live member may signal its own anchored group. Never kill a
            // remembered PGID from outside it: that number could have been reused.
            if (group <= 1 || MacGetPid() != anchorPid || !IsSameProcess(anchorPid, anchorStarted) ||
                MacGetProcessGroup() != group || MacGetSession(0) != group)
                throw new InvalidOperationException("Refusing to signal an unanchored Mac process group.");
            if (MacKill(-group, 9) != 0)
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not terminate the owned Mac process group.");
        }
    }

    private static async Task<string> ReadMacFrame(Stream stream, int maximum, CancellationToken token)
    {
        var bytes = new byte[maximum];
        int length = 0;
        while (length < maximum)
        {
            int count = await stream.ReadAsync(bytes, length, 1, token).ConfigureAwait(false);
            if (count == 0) throw new EndOfStreamException("The Mac control channel closed before its frame.");
            if (bytes[length] == 10) return new UTF8Encoding(false, true).GetString(bytes, 0, length);
            if (bytes[length] < 32 || bytes[length] > 126) throw new InvalidDataException("Invalid Mac control frame.");
            length++;
        }
        throw new InvalidDataException("The Mac control frame exceeded its bound.");
    }

    private static async Task WriteMacFrame(Stream stream, string frame, CancellationToken token)
    {
        byte[] bytes = Encoding.ASCII.GetBytes(frame + "\n");
        await stream.WriteAsync(bytes, 0, bytes.Length, token).ConfigureAwait(false);
        await stream.FlushAsync(token).ConfigureAwait(false);
    }

    public static bool RequestMacStop(string endpointRoot, int ownerPid, long ownerStarted)
    {
        RequireMac();
        ValidateMacRoot(endpointRoot);
        if (ownerPid <= 1 || ownerStarted <= 0) return false;
        return RequestMacStopAsync(endpointRoot, ownerPid, ownerStarted).GetAwaiter().GetResult();
    }

    private static async Task<bool> RequestMacStopAsync(string root, int ownerPid, long ownerStarted)
    {
        try
        {
            ValidatePrivateMacRoot(root);
            using (var timeout = new CancellationTokenSource(2000))
            using (var pipe = new NamedPipeClientStream(".", root + "/stop", PipeDirection.InOut,
                PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly))
            {
                await pipe.ConnectAsync(1500, timeout.Token).ConfigureAwait(false);
                string identity = Number(ownerPid) + " " + Number(ownerStarted);
                await WriteMacFrame(pipe, "STOP " + identity, timeout.Token).ConfigureAwait(false);
                return await ReadMacFrame(pipe, 192, timeout.Token).ConfigureAwait(false) == "ACK " + identity;
            }
        }
        catch (IOException) { return false; }
        catch (TimeoutException) { return false; }
        catch (OperationCanceledException) { return false; }
        catch (UnauthorizedAccessException) { return false; }
    }

    private static async Task<bool> HandleMacStop(NamedPipeServerStream pipe, int ownerPid, long ownerStarted)
    {
        try
        {
            using (var timeout = new CancellationTokenSource(1000))
            {
                string request = await ReadMacFrame(pipe, 192, timeout.Token).ConfigureAwait(false);
                string identity = Number(ownerPid) + " " + Number(ownerStarted);
                bool accepted = request == "STOP " + identity;
                // Finish writing ACK before publishing the worker's STOP frame.
                // Keep this connection alive through cooperative exit/cleanup so
                // a fast worker/launcher exit cannot dispose a pending ACK write.
                await WriteMacFrame(pipe, accepted ? "ACK " + identity : "REJECT", timeout.Token).ConfigureAwait(false);
                return accepted;
            }
        }
        catch (IOException) { return false; }
        catch (OperationCanceledException) { return false; }
    }

    public static void RunMacWatchdog(int ownerPid, long ownerStarted, int launcherPid,
        long launcherStarted, string endpointRoot)
    {
        RequireMac();
        ValidateMacRoot(endpointRoot);
        int guardianPid = MacGetPid();
        long guardianStarted = CurrentStarted();
        ValidateMacIdentity(ownerPid, ownerStarted, "Worker");
        ValidateMacIdentity(launcherPid, launcherStarted, "Launcher");
        if (MacGetParentPid() != ownerPid || guardianPid == ownerPid ||
            MacGetProcessGroup() != ownerPid || MacGetSession(0) != ownerPid ||
            !IsMacMember(ownerPid, ownerStarted, ownerPid))
            throw new InvalidOperationException("The guardian must be a direct child in its owner's session and group.");

        bool ownsRoot = false;
        NamedPipeServerStream pipe = null;
        try
        {
            // mkdir is atomic and refuses *every* existing entry, including links.
            if (MacMakeDirectory(endpointRoot, 448 /* 0700 */) != 0)
                throw new Win32Exception(Marshal.GetLastWin32Error(), "The guardian endpoint root already exists or could not be created.");
            ownsRoot = true;
            File.SetUnixFileMode(endpointRoot, UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            ValidatePrivateMacRoot(endpointRoot);
            pipe = new NamedPipeServerStream(endpointRoot + "/stop", PipeDirection.InOut, 1,
                PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly | PipeOptions.FirstPipeInstance);
            Task accept = pipe.WaitForConnectionAsync();
            if (!IsMacMember(ownerPid, ownerStarted, ownerPid) || !IsSameProcess(launcherPid, launcherStarted))
                throw new InvalidOperationException("The worker or launcher exited before guardian readiness.");
            Console.Out.WriteLine("READY " + Number(ownerPid) + " " + Number(ownerStarted) + " " +
                Number(launcherPid) + " " + Number(launcherStarted) + " " +
                Number(guardianPid) + " " + Number(guardianStarted));
            Console.Out.Flush();

            Task<bool> request = null;
            while (IsMacMember(ownerPid, ownerStarted, ownerPid) && IsSameProcess(launcherPid, launcherStarted))
            {
                if (MacGetProcessGroup() != ownerPid || MacGetSession(0) != ownerPid)
                    throw new InvalidOperationException("The guardian left its owned session or group.");
                if (request != null && request.IsCompleted)
                {
                    if (request.GetAwaiter().GetResult())
                    {
                        if (!IsMacMember(ownerPid, ownerStarted, ownerPid) ||
                            !IsSameProcess(launcherPid, launcherStarted)) return;
                        var grace = Stopwatch.StartNew();
                        using (var timeout = new CancellationTokenSource(MacStopMilliseconds))
                            WriteMacFrame(Console.OpenStandardOutput(),
                                "STOP " + Number(ownerPid) + " " + Number(ownerStarted) + " " +
                                Number(launcherPid) + " " + Number(launcherStarted) + " " +
                                Number(guardianPid) + " " + Number(guardianStarted), timeout.Token)
                                .WaitAsync(timeout.Token).GetAwaiter().GetResult();
                        // The guardian remains a live group anchor while the
                        // worker exits zero. A stopped/stuck worker cannot delay
                        // forced cleanup indefinitely, nor can a lost launcher.
                        while (grace.ElapsedMilliseconds < MacStopMilliseconds &&
                            IsMacMember(ownerPid, ownerStarted, ownerPid) &&
                            IsSameProcess(launcherPid, launcherStarted))
                            Thread.Sleep(MacPollMilliseconds);
                        return;
                    }
                    pipe.Disconnect();
                    request = null;
                    accept = pipe.WaitForConnectionAsync();
                }
                if (request == null && accept.IsCompleted)
                {
                    accept.GetAwaiter().GetResult();
                    request = HandleMacStop(pipe, ownerPid, ownerStarted);
                }
                Thread.Sleep(MacPollMilliseconds);
            }
        }
        finally
        {
            try { if (pipe != null) pipe.Dispose(); }
            finally { TerminateMacGroup(ownerPid, guardianPid, guardianStarted, ownsRoot ? endpointRoot : null); }
        }
    }
}
