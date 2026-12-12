using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.ExceptionServices;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32.SafeHandles;

namespace CrackCrew.Core;

/// <summary>Failure to launch or drive a child process (`POSIXError` in the Swift build).</summary>
public sealed class SubprocessException(string message, int nativeErrorCode) : Exception(message)
{
    public int NativeErrorCode { get; } = nativeErrorCode;
}

/// <summary>
/// Live handle to a launched child (`Process` in the Swift build). It owns the job object that keeps
/// the whole process tree together: killing or disposing the handle ends the tree, and nothing the
/// CLI spawned outlives the handle.
/// </summary>
public sealed class ChildProcess : IDisposable
{
    private readonly SafeFileHandle _process;
    private readonly SafeFileHandle? _job;
    private readonly object _gate = new();
    private bool _disposed;
    private int _exitCode;
    private bool _exitCodeRead;

    internal ChildProcess(SafeFileHandle process, SafeFileHandle? job, int id)
    {
        _process = process;
        _job = job;
        Id = id;
    }

    public int Id { get; }

    public bool IsRunning
    {
        get
        {
            lock (_gate)
            {
                ObjectDisposedException.ThrowIf(_disposed, this);
                return Native.WaitForSingleObject(_process, 0) == Native.WaitTimeout;
            }
        }
    }

    /// `terminationStatus` — only meaningful once the process has exited.
    public int TerminationStatus
    {
        get
        {
            lock (_gate)
            {
                ObjectDisposedException.ThrowIf(_disposed, this);
                if (!_exitCodeRead)
                {
                    if (!Native.GetExitCodeProcess(_process, out var code))
                    {
                        throw new Win32Exception(Marshal.GetLastWin32Error());
                    }
                    _exitCode = unchecked((int)code);
                    _exitCodeRead = true;
                }
                return _exitCode;
            }
        }
    }

    /// Windows has no SIGTERM for pipe-attached console children, so a graceful stop and a kill
    /// both end the process tree.
    public void Terminate() => Kill();

    public void Kill()
    {
        lock (_gate)
        {
            if (_disposed) return;
            if (_job is { IsInvalid: false, IsClosed: false }) Native.TerminateJobObject(_job, 1);
            else Native.TerminateProcess(_process, 1);
        }
    }

    public void Dispose()
    {
        lock (_gate)
        {
            if (_disposed) return;
            _disposed = true;
            _process.Dispose();
            _job?.Dispose();
        }
    }
}

/// <summary>
/// A write-restricted launch plan produced by <see cref="WorkspaceSandbox.Plan"/>; passing it to
/// <see cref="Subprocess.Run"/> starts the child inside the sandbox.
/// </summary>
public sealed class SandboxPlan
{
    public required string Directory { get; init; }
    public required ExecutionPermissionMode Mode { get; init; }
    public required DriverType Driver { get; init; }
    /// Child environment, used to resolve driver-specific data directories.
    public required IReadOnlyDictionary<string, string> Environment { get; init; }
    /// Human-readable description of the effective rules (the seatbelt profile text on macOS).
    public required string Profile { get; init; }
}

public static class Subprocess
{
    private static readonly string[] HostAgentEnvironmentKeys =
    [
        "ANTIGRAVITY_AGENT", "ANTIGRAVITY_CONVERSATION_ID", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT",
        "CODEX_THREAD_ID", "CODEX_CI", "CODEX_SANDBOX"
    ];

    private static readonly string[] HijackedDirectoryKeys =
    [
        "OLDPWD", "INIT_CWD", "CDPATH", "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_PREFIX"
    ];

    private const int CommandLineLimit = 32_000;
    private const int BufferSize = 32 * 1024;
    private static readonly TimeSpan DrainWindow = TimeSpan.FromMilliseconds(500);
    private static readonly TimeSpan PollInterval = TimeSpan.FromMilliseconds(40);

    public readonly record struct Result(int Status, bool TimedOut, bool OutputTruncated);

    public sealed class OutputBoundary(TimeSpan budget, Func<bool> isComplete)
    {
        public TimeSpan Budget { get; } = budget;
        public Func<bool> IsComplete { get; } = isComplete;
    }

    public static Dictionary<string, string> RemovingHostAgentEnvironment(IReadOnlyDictionary<string, string> environment)
    {
        var sanitized = new Dictionary<string, string>(environment, StringComparer.OrdinalIgnoreCase);
        foreach (var key in HostAgentEnvironmentKeys) sanitized.Remove(key);
        return sanitized;
    }

    /// True when a launch failed because the command line exceeded the platform limit (`E2BIG` on macOS).
    public static bool IsArgumentTooLong(Exception error) => error is SubprocessException
    {
        NativeErrorCode: Native.ErrorFilenameExcedRange,
    };

    /// `Subprocess.signal` — ends the process tree. Windows has no SIGTERM for pipe-attached console
    /// children, so the graceful and the forced step in the CLI runner both resolve to a kill.
    public static void Signal(ChildProcess process)
    {
        try
        {
            if (process.IsRunning) process.Kill();
        }
        catch (ObjectDisposedException)
        {
        }
    }

    /// <summary>
    /// Runs `executable` with `arguments`, streaming raw stdout/stderr bytes to the callbacks, and
    /// returns the exit status together with timeout / truncation flags — `Subprocess.run` in Swift.
    /// </summary>
    public static async Task<Result> Run(
        string executable,
        IReadOnlyList<string> arguments,
        Action<byte[]> stdout,
        Action<byte[]>? stderr = null,
        string? directory = null,
        IReadOnlyDictionary<string, string>? environment = null,
        string? trustedGitIndex = null,
        byte[]? input = null,
        TimeSpan? timeout = null,
        OutputBoundary? outputBoundary = null,
        Action<ChildProcess>? onLaunch = null,
        SandboxPlan? sandbox = null)
    {
        var plan = PrepareLaunch(executable, arguments, directory, environment, trustedGitIndex, sandbox);
        var stderrSink = stderr ?? (static _ => { });

        using var pipes = new PipeSet(input is not null);
        var child = Launch(plan, pipes);
        onLaunch?.Invoke(child);

        try
        {
            return await PumpAsync(child, pipes, stdout, stderrSink, input, timeout, outputBoundary).ConfigureAwait(false);
        }
        finally
        {
            // A run that returns early (output boundary hit, timeout, failure) must not leave the tree running.
            child.Kill();
        }
    }

    // MARK: - Output pump

    /// Carries an exception thrown by an output callback back to the caller's context.
    private sealed class PumpState
    {
        public ExceptionDispatchInfo? Failure;

        public void Capture(Exception error) => Volatile.Write(ref Failure, ExceptionDispatchInfo.Capture(error));

        public void Rethrow() => Volatile.Read(ref Failure)?.Throw();
    }

    private static async Task<Result> PumpAsync(
        ChildProcess child, PipeSet pipes, Action<byte[]> stdout, Action<byte[]> stderr,
        byte[]? input, TimeSpan? timeout, OutputBoundary? outputBoundary)
    {
        var state = new PumpState();
        var boundaryHit = 0;
        Action<byte[]> stdoutSink = outputBoundary is null
            ? stdout
            : data =>
            {
                stdout(data);
                if (Volatile.Read(ref boundaryHit) == 0 && outputBoundary.IsComplete()) Volatile.Write(ref boundaryHit, 1);
            };

        var outputTask = PumpAsync(pipes.StdoutReader, stdoutSink, state);
        var errorTask = PumpAsync(pipes.StderrReader, stderr, state);
        var inputTask = WriteInputAsync(pipes, input, state);
        var pumps = Task.WhenAll(outputTask, errorTask, inputTask);

        var clock = Stopwatch.StartNew();
        var timedOut = false;
        bool? boundaryResult = null;
        while (child.IsRunning)
        {
            var complete = Volatile.Read(ref boundaryHit) == 1;
            if (outputBoundary is not null && (complete || clock.Elapsed >= outputBoundary.Budget))
            {
                // An early output return can occur before the process has an exit status.
                boundaryResult = complete;
                child.Kill();
                break;
            }

            if (timeout is not null && !timedOut && clock.Elapsed >= timeout)
            {
                timedOut = true;
                child.Kill();
            }

            await Task.Delay(PollInterval).ConfigureAwait(false);
        }

        if (boundaryResult is { } completeResult)
        {
            state.Rethrow();
            return new Result(child.IsRunning ? -1 : child.TerminationStatus, TimedOut: !completeResult, OutputTruncated: !completeResult);
        }

        // The process is gone. Give pipes still held open by stray grandchildren a short drain window.
        pipes.CloseInput();
        var finished = await Task.WhenAny(pumps, Task.Delay(DrainWindow)).ConfigureAwait(false);
        var truncated = !ReferenceEquals(finished, pumps);
        state.Rethrow();
        return new Result(child.TerminationStatus, timedOut, truncated);
    }

    private static async Task PumpAsync(FileStream reader, Action<byte[]> sink, PumpState state)
    {
        var buffer = new byte[BufferSize];
        try
        {
            int count;
            while ((count = await reader.ReadAsync(buffer).ConfigureAwait(false)) > 0)
            {
                sink(buffer[..count]); // always a fresh array — sinks may outlive this read (Swift copied too)
            }
        }
        catch (Exception error) when (error is IOException or ObjectDisposedException)
        {
            // The write end closed, or the pipe was torn down on purpose.
        }
        catch (Exception error)
        {
            state.Capture(error);
        }
    }

    private static async Task WriteInputAsync(PipeSet pipes, byte[]? input, PumpState state)
    {
        var writer = pipes.StdinWriter;
        if (writer is null) return;
        try
        {
            if (input is { Length: > 0 }) await writer.WriteAsync(input).ConfigureAwait(false);
            await writer.FlushAsync().ConfigureAwait(false);
        }
        catch (Exception error) when (error is IOException or ObjectDisposedException)
        {
            // The child exited before reading everything.
        }
        catch (Exception error)
        {
            state.Capture(error);
        }
        finally
        {
            pipes.CloseInput();
        }
    }

    // MARK: - Launch preparation

    private sealed class LaunchPlan
    {
        public required string ApplicationName { get; init; }
        public required string CommandLine { get; init; }
        public required string? Directory { get; init; }
        public required Dictionary<string, string> Environment { get; init; }
        public SandboxPlan? Sandbox { get; init; }
    }

    private static LaunchPlan PrepareLaunch(
        string executable, IReadOnlyList<string> arguments, string? directory,
        IReadOnlyDictionary<string, string>? environment, string? trustedGitIndex, SandboxPlan? sandbox)
    {
        var canonicalDirectory = directory is null ? null : Canonical(directory);
        var resolvedEnv = RemovingHostAgentEnvironment(environment ?? CurrentEnvironment());

        if (canonicalDirectory is not null)
        {
            resolvedEnv["PWD"] = canonicalDirectory;
            foreach (var key in HijackedDirectoryKeys) resolvedEnv.Remove(key);
            if (trustedGitIndex is not null) resolvedEnv["GIT_INDEX_FILE"] = trustedGitIndex;
        }

        if (sandbox is not null) WorkspaceSandbox.Apply(sandbox, resolvedEnv);

        var command = ResolveCommandLine(executable, arguments);
        if (command.Text.Length > CommandLineLimit)
        {
            throw new SubprocessException("命令参数长度超出 Windows 限制。", Native.ErrorFilenameExcedRange);
        }

        return new LaunchPlan
        {
            ApplicationName = command.Application,
            CommandLine = command.Text,
            Directory = canonicalDirectory,
            Environment = resolvedEnv,
            Sandbox = sandbox
        };
    }

    private static Dictionary<string, string> CurrentEnvironment()
    {
        var variables = Environment.GetEnvironmentVariables();
        var result = new Dictionary<string, string>(variables.Count, StringComparer.OrdinalIgnoreCase);
        foreach (var key in variables.Keys)
        {
            // Hidden drive-current-directory variables ("=C:") are per-process and must not be inherited.
            if (key is string name && name.Length > 0 && name[0] != '=')
            {
                result[name] = variables[key] as string ?? "";
            }
        }
        return result;
    }

    internal static string Canonical(string path) => Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));

    private readonly record struct Command(string Application, string Text);

    /// <summary>
    /// Resolves `executable` on PATH and builds the command line.
    ///
    /// npm installs CLIs on Windows as `.cmd` shims. A shim is never run through cmd.exe: cmd would
    /// interpret `&`, `|`, `%` inside a prompt passed as an argument. The shim is resolved to
    /// `node.exe <entry>` instead, which goes through ordinary argv quoting.
    /// </summary>
    private static Command ResolveCommandLine(string executable, IReadOnlyList<string> arguments)
    {
        var path = SearchPath(executable)
            ?? throw new SubprocessException($"找不到程序：{executable}", Native.ErrorFileNotFound);
        var extension = Path.GetExtension(path);

        if (!extension.Equals(".cmd", StringComparison.OrdinalIgnoreCase) && !extension.Equals(".bat", StringComparison.OrdinalIgnoreCase))
        {
            return new Command(path, JoinArguments([path, .. arguments]));
        }

        if (!ScriptShimResolver.TryResolve(path, out var host, out var entry))
        {
            throw new SubprocessException(
                $"无法安全启动脚本型程序 {Path.GetFileName(path)}，请把成员的执行路径指向 .exe 程序。",
                Native.ErrorInvalidParameter);
        }
        return new Command(host, JoinArguments(entry.Length == 0 ? [host, .. arguments] : [host, entry, .. arguments]));
    }

    private static bool IsNativeImage(string path)
    {
        try
        {
            Span<byte> header = stackalloc byte[2];
            using var stream = File.OpenRead(path);
            return stream.Read(header) == 2 && header[0] == (byte)'M' && header[1] == (byte)'Z';
        }
        catch (Exception error) when (error is IOException or UnauthorizedAccessException)
        {
            return false;
        }
    }

    /// <summary>Finds `executable` the way the shell does: as given, or on PATH with PATHEXT extensions.</summary>
    public static string? SearchPath(string executable)
    {
        if (executable.Length == 0) return null;
        var rooted = Path.IsPathRooted(executable);
        var hasDirectory = rooted || executable.IndexOfAny(['\\', '/']) >= 0;
        var extensions = (Environment.GetEnvironmentVariable("PATHEXT") ?? ".COM;.EXE;.BAT;.CMD")
            .Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);

        string? FirstExisting(string directory)
        {
            var name = Path.Combine(directory, executable);
            foreach (var candidate in extensions.Select(extension => name + extension).Append(name))
            {
                try
                {
                    if (File.Exists(candidate)) return Path.GetFullPath(candidate);
                }
                catch (Exception error) when (error is ArgumentException or PathTooLongException or NotSupportedException)
                {
                }
            }
            return null;
        }

        if (hasDirectory)
        {
            if (!rooted)
            {
                // `toolsgy.exe` — resolve against the current directory first; combining the raw
                // path with itself (`directory` = `toolsgy.exe`) never exists.
                var relative = Path.GetFullPath(executable);
                if (File.Exists(relative)) return Path.GetDirectoryName(relative) ?? "";
            }
            var directory = rooted ? Path.GetDirectoryName(Path.GetFullPath(executable)) : executable;
            return FirstExisting(directory ?? "");
        }

        foreach (var entry in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator))
        {
            if (entry.Length == 0) continue;
            var found = FirstExisting(entry.Trim('"'));
            if (found is not null) return found;
        }
        return null;
    }

    /// <summary>Quotes an argument by the CommandLineToArgvW / CRT convention.</summary>
    public static string Quote(string argument)
    {
        if (argument.Length == 0) return "\"\"";
        if (argument.IndexOfAny([' ', '\t', '\n', '\v', '"']) < 0) return argument;

        var builder = new StringBuilder(argument.Length + 2).Append('"');
        var backslashes = 0;
        foreach (var character in argument)
        {
            if (character == '\\')
            {
                backslashes++;
                continue;
            }
            if (character == '"')
            {
                builder.Append('\\', backslashes * 2 + 1).Append('"');
                backslashes = 0;
                continue;
            }
            builder.Append('\\', backslashes).Append(character);
            backslashes = 0;
        }
        builder.Append('\\', backslashes * 2).Append('"');
        return builder.ToString();
    }

    public static string JoinArguments(IReadOnlyList<string> arguments) => string.Join(" ", arguments.Select(Quote));

    /// <summary>
    /// Reads an npm `.cmd` shim and returns the node host plus the package entry it forwards to
    /// (`"%_prog%" "%dp0%\node_modules\<package>\<entry>" %*`; `node_modules\.bin` shims point at
    /// `..\package\…` the same way).
    /// </summary>
    internal static class ScriptShimResolver
    {
        private static readonly Regex EntryPattern = new(
            @"""%dp0%\\(?<entry>[^""\r\n]+)""",
            RegexOptions.Compiled | RegexOptions.CultureInvariant);

        public static bool TryResolve(string shimPath, out string host, out string entry)
        {
            host = "";
            entry = "";
            try
            {
                if (new FileInfo(shimPath).Length > 64 * 1024) return false;
                var directory = Path.GetDirectoryName(Path.GetFullPath(shimPath))!;

                // The shim mentions "%dp0%\node.exe" before the package entry; the entry is the first
                // quoted path that exists and is not the interpreter's own probe.
                string? found = null;
                foreach (Match match in EntryPattern.Matches(File.ReadAllText(shimPath)))
                {
                    var candidate = Path.GetFullPath(Path.Combine(directory, match.Groups["entry"].Value));
                    if (Path.GetFileName(candidate).Equals("node.exe", StringComparison.OrdinalIgnoreCase)) continue;
                    if (File.Exists(candidate))
                    {
                        found = candidate;
                        break;
                    }
                }
                if (found is null) return false;
                entry = found;

                // Some packages put a native program behind the shim (opencode ships bin\opencode.exe):
                // that runs as is, not through node.
                if (Path.GetExtension(entry).Equals(".exe", StringComparison.OrdinalIgnoreCase) || IsNativeImage(entry))
                {
                    host = entry;
                    entry = "";
                    return true;
                }

                var adjacentNode = Path.Combine(directory, "node.exe");
                host = File.Exists(adjacentNode) ? adjacentNode : SearchPath("node.exe") ?? "";
                return host.Length > 0;
            }
            catch (Exception error) when (error is IOException or UnauthorizedAccessException or ArgumentException)
            {
                return false;
            }
        }
    }

    // MARK: - Pipes & process creation

    /// The parent's ends of the child's standard streams. Disposing them ends the pumps.
    private sealed class PipeSet : IDisposable
    {
        private SafeFileHandle? _childStdin;
        private SafeFileHandle? _childStdout;
        private SafeFileHandle? _childStderr;
        private FileStream? _stdinWriter;
        private FileStream? _stdoutReader;
        private FileStream? _stderrReader;

        public PipeSet(bool withInput)
        {
            var inheritable = new Native.SecurityAttributes
            {
                Length = Marshal.SizeOf<Native.SecurityAttributes>(),
                InheritHandle = 1
            };

            if (withInput)
            {
                Check(Native.CreatePipe(out var inputRead, out var inputWrite, ref inheritable, 0), "无法创建标准输入管道。");
                Check(Native.SetHandleInformation(inputWrite, Native.HandleFlagInherit, 0), "无法配置标准输入管道。");
                _childStdin = inputRead;
                _stdinWriter = new FileStream(inputWrite, FileAccess.Write, 0, isAsync: false);
            }
            else
            {
                _childStdin = Native.CreateFile("NUL", Native.GenericRead, Native.FileShareRead | Native.FileShareWrite,
                    ref inheritable, Native.OpenExisting, 0, IntPtr.Zero);
                Check(!_childStdin.IsInvalid, "无法打开空输入设备。");
            }

            Check(Native.CreatePipe(out var outputRead, out var outputWrite, ref inheritable, 0), "无法创建标准输出管道。");
            Check(Native.SetHandleInformation(outputRead, Native.HandleFlagInherit, 0), "无法配置标准输出管道。");
            _childStdout = outputWrite;
            _stdoutReader = new FileStream(outputRead, FileAccess.Read, 0, isAsync: false);

            Check(Native.CreatePipe(out var errorRead, out var errorWrite, ref inheritable, 0), "无法创建标准错误管道。");
            Check(Native.SetHandleInformation(errorRead, Native.HandleFlagInherit, 0), "无法配置标准错误管道。");
            _childStderr = errorWrite;
            _stderrReader = new FileStream(errorRead, FileAccess.Read, 0, isAsync: false);
        }

        public FileStream? StdinWriter => _stdinWriter;
        public FileStream StdoutReader => _stdoutReader ?? throw new ObjectDisposedException(nameof(PipeSet));
        public FileStream StderrReader => _stderrReader ?? throw new ObjectDisposedException(nameof(PipeSet));

        /// The three handles the child inherits, in stdin / stdout / stderr order.
        public IntPtr[] ChildHandles =>
        [
            _childStdin!.DangerousGetHandle(),
            _childStdout!.DangerousGetHandle(),
            _childStderr!.DangerousGetHandle()
        ];

        /// <summary>
        /// Drops this process's copies of the child's ends once the child holds its own. Until they are
        /// closed the pipe still has a writer on this side, so the output pumps would never see EOF and
        /// every run would report its output as truncated.
        /// </summary>
        public void CloseChildEnds()
        {
            _childStdin?.Dispose();
            _childStdout?.Dispose();
            _childStderr?.Dispose();
            _childStdin = null;
            _childStdout = null;
            _childStderr = null;
        }

        public void CloseInput()
        {
            _stdinWriter?.Dispose();
            _stdinWriter = null;
        }

        public void Dispose()
        {
            CloseInput();
            _stdoutReader?.Dispose();
            _stderrReader?.Dispose();
            _stdoutReader = null;
            _stderrReader = null;
            CloseChildEnds();
        }

        private static void Check(bool condition, string message)
        {
            if (!condition) throw new SubprocessException(message, Marshal.GetLastWin32Error());
        }
    }

    private static ChildProcess Launch(LaunchPlan plan, PipeSet pipes)
    {
        var handles = pipes.ChildHandles;
        var attributeList = IntPtr.Zero;
        var handleBuffer = IntPtr.Zero;
        var environmentBlock = IntPtr.Zero;
        SafeFileHandle? process = null;
        SafeFileHandle? thread = null;
        SafeFileHandle? job = null;

        try
        {
            // Only the three standard handles are inherited by the child.
            var attributeSize = IntPtr.Zero;
            Native.InitializeProcThreadAttributeList(IntPtr.Zero, 1, 0, ref attributeSize);
            attributeList = Marshal.AllocHGlobal(attributeSize);
            Check(Native.InitializeProcThreadAttributeList(attributeList, 1, 0, ref attributeSize), "无法初始化进程属性。");
            handleBuffer = Marshal.AllocHGlobal(IntPtr.Size * handles.Length);
            for (var index = 0; index < handles.Length; index++)
            {
                Marshal.WriteIntPtr(handleBuffer, index * IntPtr.Size, handles[index]);
            }
            Check(Native.UpdateProcThreadAttribute(attributeList, 0, (IntPtr)0x00020002 /* PROC_THREAD_ATTRIBUTE_HANDLE_LIST */,
                handleBuffer, (IntPtr)(IntPtr.Size * handles.Length), IntPtr.Zero, IntPtr.Zero), "无法设置继承句柄表。");

            environmentBlock = BuildEnvironmentBlock(plan.Environment);

            var startup = new Native.StartupInfoEx
            {
                StartupInfo = new Native.StartupInfo
                {
                    Size = Marshal.SizeOf<Native.StartupInfoEx>(),
                    Flags = Native.StartfUseStdHandles,
                    StdInput = handles[0],
                    StdOutput = handles[1],
                    StdError = handles[2]
                },
                AttributeList = attributeList
            };

            const uint flags = Native.CreateUnicodeEnvironment | Native.CreateNoWindow | Native.CreateDefaultErrorMode
                | Native.ExtendedStartupInfoPresent | Native.CreateSuspended;
            var commandLine = new StringBuilder(plan.CommandLine);
            var created = false;
            var processId = 0;

            if (plan.Sandbox is null)
            {
                created = Native.CreateProcessW(plan.ApplicationName, commandLine, IntPtr.Zero, IntPtr.Zero,
                    true, flags, environmentBlock, plan.Directory, ref startup, out var information);
                if (created) Bind(information);
            }
            else
            {
                using var token = WorkspaceSandbox.CreateSandboxToken();
                created = Native.CreateProcessAsUserW(token, plan.ApplicationName, commandLine, IntPtr.Zero, IntPtr.Zero,
                    true, flags, environmentBlock, plan.Directory, ref startup, out var information);
                if (created) Bind(information);
            }

            if (!created)
            {
                var code = Marshal.GetLastWin32Error();
                throw new SubprocessException(new Win32Exception(code).Message, code);
            }
            pipes.CloseChildEnds();

            // Start suspended so the tree is inside the job before it can spawn anything.
            job = Native.CreateJobObjectW(IntPtr.Zero, null);
            if (!job.IsInvalid)
            {
                var limits = new Native.JobExtendedLimitInformation();
                limits.BasicLimitInformation.LimitFlags = Native.JobObjectLimitKillOnJobClose;
                Native.SetInformationJobObject(job, Native.JobObjectExtendedLimitInformation, ref limits,
                    Marshal.SizeOf<Native.JobExtendedLimitInformation>());
                if (!Native.AssignProcessToJobObject(job, process!))
                {
                    var code = Marshal.GetLastWin32Error();
                    throw new SubprocessException(new Win32Exception(code).Message, code);
                }
            }

            Native.ResumeThread(thread!.DangerousGetHandle());  // set by Bind above
            thread.Dispose();
            return new ChildProcess(process!, job.IsInvalid ? null : job, processId);

            void Bind(Native.ProcessInformation information)
            {
                process = new SafeFileHandle(information.Process, ownsHandle: true);
                thread = new SafeFileHandle(information.Thread, ownsHandle: true);
                processId = information.ProcessId;
            }
        }
        catch
        {
            // Nothing created on a failed launch may keep running.
            if (process is { IsInvalid: false }) Native.TerminateProcess(process, 1);
            thread?.Dispose();
            process?.Dispose();
            job?.Dispose();
            throw;
        }
        finally
        {
            if (attributeList != IntPtr.Zero)
            {
                Native.DeleteProcThreadAttributeList(attributeList);
                Marshal.FreeHGlobal(attributeList);
            }
            if (handleBuffer != IntPtr.Zero) Marshal.FreeHGlobal(handleBuffer);
            if (environmentBlock != IntPtr.Zero) Marshal.FreeHGlobal(environmentBlock);
        }
    }

    private static IntPtr BuildEnvironmentBlock(Dictionary<string, string> environment)
    {
        var text = string.Join('\0', environment
            .OrderBy(pair => pair.Key, StringComparer.OrdinalIgnoreCase)
            .Select(pair => pair.Key + "=" + pair.Value));
        var bytes = Encoding.Unicode.GetBytes(text + "\0\0");
        var block = Marshal.AllocHGlobal(bytes.Length);
        Marshal.Copy(bytes, 0, block, bytes.Length);
        return block;
    }

    private static void Check(bool condition, string message)
    {
        if (!condition) throw new SubprocessException(message, Marshal.GetLastWin32Error());
    }
}
