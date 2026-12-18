# Self-contained Windows PowerShell 7 payload; the caller sets $script:WezboxExecRequest.
# maxOutputBytes is a COMBINED stdout/stderr budget. Each stream retains its own raw
# bytes; concurrent reads determine which stream consumes the remaining budget.
# Receipts and permanent CreateNew owner locks are never pruned or replayed. A dead
# owner without result.json is unknown, not permission to retry the command.
# Wire: 8192-byte JSON pages, zero-based sequence, SHA256 of decoded page bytes.
# WBX1 <id> <sequence> <count> / SHA256 <hex> / base64 lines <=64 / WBX1-END
# Exact ACK: WBX1-ACK:<id>:<sequence>. 30 seconds/page, 300 seconds total delivery.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
try {
    $requestJson = $script:WezboxExecRequest | ConvertTo-Json -Depth 16 -Compress
    Add-Type -WarningAction SilentlyContinue -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading.Tasks;

public static class WezboxExecRunner
{
    const int MaxBytes = 16777216, PageBytes = 8192;
    static readonly Encoding Utf8 = new UTF8Encoding(false, true);
    static IntPtr job;
    static bool cleanupConfirmed = true;
    sealed class InputError : Exception { public InputError(string text) : base(text) {} }
    sealed class Result
    {
        public int version { get; set; } = 1;
        public string id { get; set; }
        public string state { get; set; }
        public int? exitCode { get; set; }
        public string stdout { get; set; } = "";
        public string stderr { get; set; } = "";
        public string message { get; set; } = "";
        public string startedAt { get; set; }
        public string finishedAt { get; set; }
        public long durationMs { get; set; }
        public int stdoutBytes { get; set; }
        public int stderrBytes { get; set; }
        public bool outputTruncated { get; set; }
    }
    static readonly JsonSerializerOptions ResultJson = new JsonSerializerOptions {
        Encoder = System.Text.Encodings.Web.JavaScriptEncoder.UnsafeRelaxedJsonEscaping };
    static string Json(Result result) { return JsonSerializer.Serialize(result, ResultJson); }
    static Result NewResult(string id, string state, string message)
    { return new Result { id = id, state = state, message = message }; }
    static string Text(JsonElement value, string name)
    {
        JsonElement found;
        if (!value.TryGetProperty(name, out found) || found.ValueKind != JsonValueKind.String)
            throw new InputError("A required string field is missing or invalid.");
        return found.GetString();
    }
    static int Number(JsonElement value, string name, int min, int max)
    {
        JsonElement found; int number;
        if (!value.TryGetProperty(name, out found) || found.ValueKind != JsonValueKind.Number || !found.TryGetInt32(out number) || number < min || number > max)
            throw new InputError("A required integer field is missing or outside its allowed range.");
        return number;
    }
    static bool IsId(string id)
    {
        Guid parsed;
        if (id == null || id.Length != 32 || !Guid.TryParseExact(id, "N", out parsed)) return false;
        foreach (char value in id)
            if (!(value >= '0' && value <= '9') && !(value >= 'a' && value <= 'f') && !(value >= 'A' && value <= 'F')) return false;
        return true;
    }
    sealed class Command
    {
        public string file { get; set; }
        public string[] args { get; set; }
        public string cwd { get; set; }
        public int timeoutSeconds { get; set; }
        public int maxOutputBytes { get; set; }
    }
    static Command ParseCommand(JsonElement request)
    {
        var command = new Command { file = Text(request, "file"),
            timeoutSeconds = Number(request, "timeoutSeconds", 1, 86400),
            maxOutputBytes = Number(request, "maxOutputBytes", 1024, MaxBytes) };
        if (String.IsNullOrWhiteSpace(command.file) || command.file.IndexOf('\0') >= 0)
            throw new InputError("The executable must be a nonempty string without NUL characters.");
        JsonElement args;
        if (!request.TryGetProperty("args", out args) || args.ValueKind != JsonValueKind.Array)
            throw new InputError("args must be an array of strings.");
        var arguments = new System.Collections.Generic.List<string>();
        foreach (var argument in args.EnumerateArray())
        {
            if (argument.ValueKind != JsonValueKind.String || argument.GetString().IndexOf('\0') >= 0)
                throw new InputError("Each argument must be a string without NUL characters.");
            arguments.Add(argument.GetString());
        }
        command.args = arguments.ToArray();
        JsonElement cwd;
        if (request.TryGetProperty("cwd", out cwd) && cwd.ValueKind != JsonValueKind.Null)
        {
            if (cwd.ValueKind != JsonValueKind.String || cwd.GetString().IndexOf('\0') >= 0 ||
                (cwd.GetString().Length != 0 && !Path.IsPathFullyQualified(cwd.GetString())))
                throw new InputError("cwd must be an absolute Windows directory.");
            if (cwd.GetString().Length != 0) command.cwd = cwd.GetString();
        }
        return command;
    }
    static string CommandHash(Command command)
    {
        using (var sha = SHA256.Create())
            return BitConverter.ToString(sha.ComputeHash(Utf8.GetBytes("1:" + JsonSerializer.Serialize(command)))).Replace("-", "").ToLowerInvariant();
    }
    static string Duplicate(string root, string id, string hash)
    {
        try
        {
            using (var owner = JsonDocument.Parse(ReadFile(Path.Combine(root, "owner.lock"), 4096)))
                if (owner.RootElement.GetProperty("requestHash").GetString() != hash)
                    return Json(NewResult(id, "failed", "This request id already belongs to a different command. No command was executed."));
            return Status(root, id);
        }
        catch (Exception) { return Json(NewResult(id, "unknown", "The existing owner receipt is unreadable. This request id was not replayed.")); }
    }
    static void CheckPath(string path, bool directory)
    {
        FileAttributes attributes;
        try { attributes = File.GetAttributes(path); }
        catch (FileNotFoundException) { return; }
        catch (DirectoryNotFoundException) { return; }
        if ((attributes & FileAttributes.ReparsePoint) != 0 ||
            ((attributes & FileAttributes.Directory) != 0) != directory)
            throw new IOException("Receipt path has an unexpected file type.");
    }
    static void CheckDirectory(string path, bool create)
    {
        string parent = Path.GetDirectoryName(path.TrimEnd('\\', '/'));
        if (!String.IsNullOrEmpty(parent) && parent != path) CheckDirectory(parent, create);
        CheckPath(path, true);
        if (create) { Directory.CreateDirectory(path); CheckPath(path, true); }
    }
    static string Root(string id, bool create)
    {
        string local = Environment.GetEnvironmentVariable("LOCALAPPDATA");
        if (String.IsNullOrEmpty(local) || !Path.IsPathFullyQualified(local))
            throw new IOException("LOCALAPPDATA is not an absolute Windows directory.");
        string root = Path.Combine(Path.GetFullPath(local), "Wezbox", "exec-receipts", id);
        CheckDirectory(root, create);
        return root;
    }
    static string ReadFile(string path, int maximum)
    {
        CheckPath(path, false);
        using (var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
        {
            if (file.Length > maximum) throw new IOException("Receipt is oversized.");
            using (var reader = new StreamReader(file, Utf8, false)) return reader.ReadToEnd();
        }
    }
    static string Status(string root, string id)
    {
        try
        {
            string resultPath = Path.Combine(root, "result.json");
            CheckPath(resultPath, false);
            if (File.Exists(resultPath))
            {
                string json = ReadFile(resultPath, 24 * 1024 * 1024);
                var result = JsonSerializer.Deserialize<Result>(json);
                if (result == null || result.version != 1 || result.id != id ||
                    (result.state != "completed" && result.state != "failed" && result.state != "timedOut" &&
                     result.state != "outputLimit" && result.state != "unknown") || result.stdout == null || result.stderr == null ||
                    Convert.FromBase64String(result.stdout).Length != result.stdoutBytes ||
                    Convert.FromBase64String(result.stderr).Length != result.stderrBytes ||
                    (long)result.stdoutBytes + result.stderrBytes > MaxBytes)
                    throw new IOException("Invalid result receipt.");
                return json;
            }
            string ownerPath = Path.Combine(root, "owner.lock");
            CheckPath(ownerPath, false);
            if (File.Exists(ownerPath))
            {
                using (var owner = JsonDocument.Parse(ReadFile(ownerPath, 4096)))
                using (var process = Process.GetProcessById(owner.RootElement.GetProperty("pid").GetInt32()))
                {
                    if (!process.HasExited && process.StartTime.ToUniversalTime().Ticks == owner.RootElement.GetProperty("started").GetInt64())
                        return Json(NewResult(id, "running", "The receipt owner is still running; no final result is available."));
                }
            }
        }
        catch (Exception) { }
        return Json(NewResult(id, "unknown", "No valid final receipt is available. Do not replay this request id."));
    }
    static void Save(string root, string json)
    {
        string temporary = Path.Combine(root, "result.new"), final = Path.Combine(root, "result.json");
        CheckDirectory(root, false); CheckPath(temporary, false); CheckPath(final, false);
        using (var file = new FileStream(temporary, FileMode.CreateNew, FileAccess.Write, FileShare.Read))
        {
            byte[] data = Utf8.GetBytes(json); file.Write(data, 0, data.Length); file.Flush(true);
        }
        File.Move(temporary, final);
    }
    [StructLayout(LayoutKind.Sequential)] struct BasicLimits
    {
        public long processTime, jobTime; public uint flags;
        public UIntPtr minimum, maximum; public uint active;
        public UIntPtr affinity; public uint priority, scheduling;
    }
    [StructLayout(LayoutKind.Sequential)] struct IoCounters { public ulong a, b, c, d, e, f; }
    [StructLayout(LayoutKind.Sequential)] struct ExtendedLimits
    {
        public BasicLimits basic; public IoCounters io; public UIntPtr a, b, c, d;
    }
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr job, int type, ref ExtendedLimits limits, uint size);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool QueryInformationJobObject(IntPtr job, int type, IntPtr data, uint size, IntPtr returned);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool IsProcessInJob(IntPtr process, IntPtr job, out bool member);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateProcess(IntPtr process, uint code);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    static void AttachJob()
    {
        job = CreateJobObject(IntPtr.Zero, null);
        if (job == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
        var limits = new ExtendedLimits(); limits.basic.flags = 0x2000; // KILL_ON_JOB_CLOSE
        using (var self = Process.GetCurrentProcess())
        {
            if (!SetInformationJobObject(job, 9, ref limits, (uint)Marshal.SizeOf<ExtendedLimits>()) ||
                !AssignProcessToJobObject(job, self.Handle))
            { int error = Marshal.GetLastWin32Error(); CloseHandle(job); job = IntPtr.Zero; throw new Win32Exception(error); }
        }
        // This unnamed, non-inheritable handle lives until the runner exits. Children
        // inherit membership BEFORE their first instruction, including on runner death.
    }
    static bool StopChildren()
    {
        if (job == IntPtr.Zero) return true;
        int self; using (var process = Process.GetCurrentProcess()) self = process.Id;
        var clock = Stopwatch.StartNew(); int size = 8192;
        while (clock.ElapsedMilliseconds < 5000)
        {
            IntPtr data = Marshal.AllocHGlobal(size);
            try
            {
                if (!QueryInformationJobObject(job, 3, data, (uint)size, IntPtr.Zero))
                {
                    if (Marshal.GetLastWin32Error() == 234 && size < 1048576) { size *= 2; continue; }
                    return false;
                }
                int count = Marshal.ReadInt32(data, 4); bool children = false;
                if (count < 0 || count > (size - 8) / IntPtr.Size) return false;
                for (int i = 0; i < count; i++)
                {
                    int pid = checked((int)Marshal.ReadIntPtr(data, 8 + i * IntPtr.Size).ToInt64());
                    if (pid == self) continue;
                    children = true;
                    IntPtr child = OpenProcess(0x1001, false, pid); // QUERY_LIMITED_INFORMATION | TERMINATE
                    if (child == IntPtr.Zero) continue;
                    try { bool member; if (IsProcessInJob(child, job, out member) && member) TerminateProcess(child, 1); }
                    finally { CloseHandle(child); }
                }
                if (!children) return true;
            }
            finally { Marshal.FreeHGlobal(data); }
            System.Threading.Thread.Sleep(20);
        }
        return false;
    }
    sealed class Capture
    {
        public readonly MemoryStream output = new MemoryStream(), error = new MemoryStream();
        public readonly TaskCompletionSource<bool> stopped = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly object gate = new object();
        public int remaining; public bool limited, failed, sealedOutput;
        public Capture(int maximum) { remaining = maximum; }
        public async Task Pump(Stream input, MemoryStream target)
        {
            try
            {
                byte[] buffer = new byte[8192]; int read;
                while ((read = await input.ReadAsync(buffer, 0, buffer.Length).ConfigureAwait(false)) != 0)
                {
                    lock (gate)
                    {
                        if (sealedOutput) return;
                        int take = Math.Min(remaining, read); target.Write(buffer, 0, take); remaining -= take;
                        if (take != read) { limited = true; stopped.TrySetResult(true); return; }
                    }
                }
            }
            catch (Exception) { lock (gate) { failed = true; stopped.TrySetResult(true); } }
        }
    }
    static async Task<Result> Run(Command command, string id)
    {
        var info = new ProcessStartInfo(command.file) { UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true };
        foreach (string argument in command.args) info.ArgumentList.Add(argument);
        if (command.cwd != null) info.WorkingDirectory = command.cwd;
        var result = NewResult(id, "failed", "The executable could not be started or captured.");
        var capture = new Capture(command.maxOutputBytes); var clock = Stopwatch.StartNew();
        Task output = Task.CompletedTask, error = Task.CompletedTask;
        using (var process = new Process { StartInfo = info })
        {
            try
            {
                AttachJob();
                result.startedAt = DateTime.UtcNow.ToString("o");
                Task deadline = Task.Delay(TimeSpan.FromSeconds(command.timeoutSeconds));
                if (!process.Start()) throw new IOException("Process did not start.");
                process.StandardInput.Close();
                output = capture.Pump(process.StandardOutput.BaseStream, capture.output);
                error = capture.Pump(process.StandardError.BaseStream, capture.error);
                Task finished = Task.WhenAll(process.WaitForExitAsync(), output, error);
                Task winner = await Task.WhenAny(finished, capture.stopped.Task, deadline).ConfigureAwait(false);
                if (capture.limited) { result.state = "outputLimit"; result.message = "The combined output byte limit was exceeded."; }
                else if (capture.failed) { result.message = "A redirected output stream could not be captured."; }
                else if (winner == deadline) { result.state = "timedOut"; result.message = "The execution deadline expired."; }
                else { await finished.ConfigureAwait(false); result.state = "completed"; result.exitCode = process.ExitCode; result.message = ""; }
            }
            catch (Win32Exception errorCode) { result.message = "Native process setup failed (Windows error " + errorCode.NativeErrorCode + ")."; }
            catch (Exception) { result.state = "failed"; result.exitCode = null; result.message = "The executable could not be started or captured."; }
            finally
            {
                cleanupConfirmed = StopChildren();
                if (!cleanupConfirmed) { result.state = "unknown"; result.exitCode = null; result.message = "Child process termination could not be confirmed."; }
                Task pumps = Task.WhenAll(output, error);
                await Task.WhenAny(pumps, Task.Delay(2000)).ConfigureAwait(false);
                lock (capture.gate)
                {
                    if (!pumps.IsCompleted && result.state != "unknown")
                    { result.state = "unknown"; result.exitCode = null; result.message = "Redirected output completion could not be confirmed."; }
                    capture.sealedOutput = true;
                    byte[] outBytes = capture.output.ToArray(), errBytes = capture.error.ToArray();
                    result.stdout = Convert.ToBase64String(outBytes); result.stderr = Convert.ToBase64String(errBytes);
                    result.stdoutBytes = outBytes.Length; result.stderrBytes = errBytes.Length; result.outputTruncated = capture.limited;
                }
                result.finishedAt = DateTime.UtcNow.ToString("o"); result.durationMs = clock.ElapsedMilliseconds;
            }
        }
        return result;
    }
    static bool ValidShape(JsonElement value)
    {
        if (value.ValueKind != JsonValueKind.Object) return false;
        var names = new System.Collections.Generic.HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var property in value.EnumerateObject()) if (!names.Add(property.Name)) return false;
        return true;
    }
    static string Execute(string requestJson)
    {
        string id = new string('0', 32), root = null; FileStream owner = null;
        bool executionReturned = false;
        try
        {
            if (!RuntimeInformation.IsOSPlatform(OSPlatform.Windows)) throw new InputError("ExecRunner requires Windows.");
            using (var request = JsonDocument.Parse(requestJson))
            {
                JsonElement value = request.RootElement;
                if (!ValidShape(value)) throw new InputError("The request must be an object with unique field names.");
                string requestedId = Text(value, "id");
                if (!IsId(requestedId)) throw new InputError("id must be a GUID in N format.");
                id = requestedId.ToLowerInvariant();
                Number(value, "version", 1, 1);
                JsonElement nonce; string title = "Wezbox exec " + id;
                if (value.TryGetProperty("transportNonce", out nonce))
                {
                    if (nonce.ValueKind != JsonValueKind.String || !IsId(nonce.GetString()))
                        throw new InputError("transportNonce must be 32 hexadecimal characters.");
                    title += " " + nonce.GetString().ToLowerInvariant();
                }
                using (var titleDeadline = new System.Threading.Timer(_ => Environment.Exit(2), null, 30000, System.Threading.Timeout.Infinite))
                { Console.Out.Write("\u001b]2;" + title + "\u0007"); Console.Out.Flush(); }
                string operation = Text(value, "operation");
                if (operation != "run" && operation != "status") throw new InputError("operation must be run or status.");
                root = Root(id, operation == "run");
                if (operation == "status") return Status(root, id);
                Command command = ParseCommand(value); string hash = CommandHash(command);
                string ownerPath = Path.Combine(root, "owner.lock"); CheckPath(ownerPath, false);
                try { owner = new FileStream(ownerPath, FileMode.CreateNew, FileAccess.Write, FileShare.Read); }
                catch (IOException) { return Duplicate(root, id, hash); }
                using (var self = Process.GetCurrentProcess())
                {
                    byte[] data = Utf8.GetBytes(JsonSerializer.Serialize(new { pid = self.Id, started = self.StartTime.ToUniversalTime().Ticks, requestHash = hash }));
                    owner.Write(data, 0, data.Length); owner.Flush(true);
                }
                Result result = Run(command, id).GetAwaiter().GetResult();
                executionReturned = true;
                string json = Json(result); Save(root, json); return json;
            }
        }
        catch (InputError invalid) { return Json(NewResult(id, "failed", invalid.Message)); }
        catch (Exception)
        {
            string json = Json(NewResult(id, "unknown", "The request could not be completed durably. Inspect the receipt; do not replay this request id."));
            if (owner != null) { try { Save(root, json); } catch (Exception) {} }
            return json;
        }
        finally
        {
            if (owner != null) owner.Dispose();
            // An exceptional cleanup path must not leave children alive during ACK
            // delivery. Normal Run already terminated and verified every job member.
            if (!executionReturned && job != IntPtr.Zero) cleanupConfirmed = StopChildren();
            // Do not retain potentially live job members throughout result delivery.
            // The durable receipt is already attempted; process exit closes the
            // non-inheritable kill-on-close handle even if OpenProcess was denied.
            if (!cleanupConfirmed) Environment.Exit(3);
        }
    }
    static string ReadAck()
    {
        var line = new StringBuilder(80); bool oversized = false; int value;
        while ((value = Console.In.Read()) >= 0)
        {
            if (value == '\r' || value == '\n') return oversized ? "" : line.ToString();
            if (line.Length < 96) line.Append((char)value); else oversized = true;
        }
        return null;
    }
    static bool Send(string json)
    {
        byte[] all = Utf8.GetBytes(json); string id;
        using (var document = JsonDocument.Parse(json)) id = document.RootElement.GetProperty("id").GetString();
        int count = (all.Length + PageBytes - 1) / PageBytes;
        var total = Stopwatch.StartNew();
        for (int sequence = 0; sequence < count; sequence++)
        {
            if (total.ElapsedMilliseconds >= 300000) return false;
            long deadline = Math.Min(300000, total.ElapsedMilliseconds + 30000);
            using (var pageDeadline = new System.Threading.Timer(_ => Environment.Exit(2), null,
                (int)(deadline - total.ElapsedMilliseconds), System.Threading.Timeout.Infinite))
            {
                int length = Math.Min(PageBytes, all.Length - sequence * PageBytes);
                byte[] part = new byte[length]; Buffer.BlockCopy(all, sequence * PageBytes, part, 0, length);
                string digest; using (var sha = SHA256.Create()) digest = BitConverter.ToString(sha.ComputeHash(part)).Replace("-", "").ToLowerInvariant();
                Console.Out.Write("\u001b[2J\u001b[H");
                Console.Out.WriteLine("WBX1 " + id + " " + sequence + " " + count);
                Console.Out.WriteLine("SHA256 " + digest);
                string data = Convert.ToBase64String(part);
                for (int offset = 0; offset < data.Length; offset += 64) Console.Out.WriteLine(data.Substring(offset, Math.Min(64, data.Length - offset)));
                Console.Out.WriteLine("WBX1-END"); Console.Out.Flush();
                string expected = "WBX1-ACK:" + id + ":" + sequence;
                while (true)
                {
                    int remaining = (int)(deadline - total.ElapsedMilliseconds);
                    if (remaining <= 0) return false;
                    // No PowerShell delegate runs on the pool thread. Console reads can
                    // block synchronously; keep both their time and line length bounded.
                    Task<string> input = Task.Run(() => ReadAck());
                    if (!input.Wait(remaining)) return false;
                    string line = input.GetAwaiter().GetResult();
                    if (line == null) return false;
                    if (line == expected) break; // Ignore stale/duplicate or unrelated ACKs.
                }
            }
        }
        return true;
    }
    public static int Main(string requestJson)
    {
        string json = Execute(requestJson);
        try { return Send(json) ? 0 : 2; } catch (Exception) { return 2; }
    }
}
'@ | Out-Null
    exit ([WezboxExecRunner]::Main($requestJson))
}
catch {
    # Initialization never submitted a child. Do not risk unbounded console I/O
    # without the compiled delivery watchdog; the client reports no final receipt.
    exit 1
}
