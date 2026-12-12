using CrackCrew.Core;

namespace CrackCrew.Checks;

/// <summary>
/// Exercises the process runner and the sandbox against real child processes. These have no Swift
/// counterpart — the macOS sandbox is a seatbelt profile string — so they pin down the Windows
/// behaviour the rest of the port stands on.
/// </summary>
[Checks("Sandbox")]
public static class SandboxChecks
{
    private const string Cmd = "cmd.exe";
    private static readonly string Profile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);

    private static string NewRoom()
    {
        var room = Path.Combine(Path.GetTempPath(), "cc-sandbox-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(room);
        Directory.CreateDirectory(Path.Combine(room, ".git"));
        return room;
    }

    private static IReadOnlyDictionary<string, string> EmptyEnvironment => new Dictionary<string, string>();

    /// Runs `echo probe > <target>` inside the sandbox and reports whether the file appeared.
    private static async Task<bool> ChildWrites(ExecutionPermissionMode mode, string room, string target, DriverType driver = DriverType.CustomCLI)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(target)!);
        File.Delete(target);
        var plan = WorkspaceSandbox.Plan(mode, room, driver, EmptyEnvironment);
        if (plan is null) return false;
        await Subprocess.Run(Cmd, ["/d", "/c", "echo", "probe>", target], static _ => { },
            directory: room, sandbox: plan, timeout: TimeSpan.FromSeconds(30));
        return File.Exists(target);
    }

    [Check("Sandbox: sandbox is available on this machine")]
    public static Task Available()
    {
        // Runs with a real profile in CI; a machine without NTFS simply has no sandbox and the app says so.
        Check.True(WorkspaceSandbox.IsAvailable, "WorkspaceSandbox.IsAvailable");
        return Task.CompletedTask;
    }

    [Check("Sandbox: Safe mode blocks writing inside the room")]
    public static async Task SafeBlocksRoom()
    {
        var room = NewRoom();
        try
        {
            Check.False(await ChildWrites(ExecutionPermissionMode.Safe, room, Paths.Append(room, "out.txt")), "room/out.txt was written in Safe mode");
        }
        finally { TryDelete(room); }
    }

    [Check("Sandbox: Safe mode blocks writing outside the room")]
    public static async Task SafeBlocksOutside()
    {
        var room = NewRoom();
        var target = Paths.Append(Profile, "cc-sandbox-probe-" + Guid.NewGuid().ToString("N")[..6] + ".txt");
        try
        {
            Check.False(await ChildWrites(ExecutionPermissionMode.Safe, room, target), "user profile was written in Safe mode");
        }
        finally { TryDelete(room); File.Delete(target); }
    }

    [Check("Sandbox: the scratch directory is writable in every mode")]
    public static async Task ScratchIsWritable()
    {
        var room = NewRoom();
        var target = Paths.Append(WorkspaceSandbox.ScratchDirectory, "probe-" + Guid.NewGuid().ToString("N")[..6] + ".txt");
        try
        {
            Check.True(await ChildWrites(ExecutionPermissionMode.Safe, room, target), "scratch file was not written");
            Check.Equal("probe", (await File.ReadAllTextAsync(target)).Trim(), "scratch file content");
        }
        finally { TryDelete(room); File.Delete(target); }
    }

    [Check("Sandbox: Auto mode allows writing inside the room")]
    public static async Task AutoAllowsRoom()
    {
        var room = NewRoom();
        try
        {
            Check.True(await ChildWrites(ExecutionPermissionMode.Auto, room, Paths.Append(room, "ok.txt")), "room/ok.txt was not written in Auto mode");
            Check.True(await ChildWrites(ExecutionPermissionMode.Auto, room, Paths.Append(room, "notes", "nested.txt")), "a nested folder was not written");
        }
        finally { TryDelete(room); }
    }

    [Check("Sandbox: Auto mode still blocks writing outside the room")]
    public static async Task AutoBlocksOutside()
    {
        var room = NewRoom();
        var target = Paths.Append(Profile, "cc-sandbox-probe-" + Guid.NewGuid().ToString("N")[..6] + ".txt");
        try
        {
            Check.True(await ChildWrites(ExecutionPermissionMode.Auto, room, Paths.Append(room, "ok.txt")), "room should be writable first");
            Check.False(await ChildWrites(ExecutionPermissionMode.Auto, room, target), "user profile was written in Auto mode");
        }
        finally { TryDelete(room); File.Delete(target); }
    }

    [Check("Sandbox: Auto mode protects the room's .git directory")]
    public static async Task AutoProtectsGit()
    {
        var room = NewRoom();
        try
        {
            Check.True(await ChildWrites(ExecutionPermissionMode.Auto, room, Paths.Append(room, "ok.txt")), "room should be writable first");
            Check.False(await ChildWrites(ExecutionPermissionMode.Auto, room, Paths.Append(room, ".git", "x")), ".git/x was written");
            Check.False(await ChildWrites(ExecutionPermissionMode.Auto, room, Paths.Append(room, ".git", "objects", "y")), ".git/objects/y was written");
        }
        finally { TryDelete(room); }
    }

    [Check("Sandbox: switching back to Safe mode locks the room again")]
    public static async Task SafeAfterAuto()
    {
        var room = NewRoom();
        try
        {
            Check.True(await ChildWrites(ExecutionPermissionMode.Auto, room, Paths.Append(room, "first.txt")), "Auto mode did not allow a write");
            Check.False(await ChildWrites(ExecutionPermissionMode.Safe, room, Paths.Append(room, "again.txt")), "Safe mode after Auto allowed a write");
        }
        finally { TryDelete(room); }
    }

    [Check("Sandbox: Safe mode blocks deleting and renaming existing room files")]
    public static async Task SafeBlocksDeleteAndRename()
    {
        var room = NewRoom();
        try
        {
            var keeper = Paths.Append(room, "keeper.txt");
            var moved = Paths.Append(room, "moved.txt");
            File.WriteAllText(keeper, "existing");
            var plan = WorkspaceSandbox.Plan(ExecutionPermissionMode.Safe, room, DriverType.CustomCLI, EmptyEnvironment);
            Check.NotNull(plan, "plan");
            await Subprocess.Run(Cmd, ["/d", "/c", "del", keeper], static _ => { }, directory: room, sandbox: plan, timeout: TimeSpan.FromSeconds(30));
            Check.True(File.Exists(keeper), "keeper.txt was deleted in Safe mode");
            await Subprocess.Run(Cmd, ["/d", "/c", "move", "/Y", keeper, moved], static _ => { }, directory: room, sandbox: plan, timeout: TimeSpan.FromSeconds(30));
            Check.True(File.Exists(keeper) && !File.Exists(moved), "keeper.txt was renamed in Safe mode");
        }
        finally { TryDelete(room); }
    }

    [Check("Subprocess: streams stdout and reports the exit code")]
    public static async Task StreamsStdout()
    {
        var output = new System.Text.StringBuilder();
        var result = await Subprocess.Run(Cmd, ["/d", "/c", "echo", "hello", "&&", "exit", "/b", "7"],
            data => { lock (output) output.Append(data.LenientUtf8()); }, timeout: TimeSpan.FromSeconds(30));
        Check.Equal(7, result.Status, "exit code");
        Check.True(output.ToString().Contains("hello"), "stdout did not contain hello: " + output);
        Check.False(result.OutputTruncated, "a clean run must not report truncated output");
        Check.False(result.TimedOut, "a clean run must not report a timeout");
    }

    [Check("Subprocess: passes a prompt with quotes, ampersands and newlines through stdin intact")]
    public static async Task StdinRoundTrip()
    {
        const string prompt = "line one\n\"quoted\" & pipe | percent %PATH% ^ caret\r\n中文 与 emoji 😀 end";
        // node echoes raw bytes; cmd's `more` would re-encode them to the OEM code page.
        var node = Subprocess.SearchPath("node.exe");
        Check.NotNull(node, "node.exe is required for the CLI drivers and must be on PATH");
        var output = new System.Text.StringBuilder();
        await Subprocess.Run(node!, ["-e", "process.stdin.pipe(process.stdout)"],
            data => { lock (output) output.Append(data.LenientUtf8()); },
            input: System.Text.Encoding.UTF8.GetBytes(prompt), timeout: TimeSpan.FromSeconds(30));
        Check.Equal(prompt, output.ToString(), "stdin did not arrive intact");
    }

    [Check("Subprocess: argv quoting round-trips every tricky character")]
    public static void ArgumentQuoting()
    {
        // CommandLineToArgvW convention: the child sees exactly the strings it was given.
        Check.Equal("\"\"", Subprocess.Quote(""), "empty argument");
        Check.Equal("plain", Subprocess.Quote("plain"), "plain argument");
        Check.Equal("\"with space\"", Subprocess.Quote("with space"), "space");
        Check.Equal("\"embedded\\\"quote\"", Subprocess.Quote("embedded\"quote"), "quote");
        Check.Equal("back\\slash", Subprocess.Quote("back\\slash"), "an argument without separators needs no quoting");
        var trailing = new string('\\', 2);
        Check.Equal("trailing" + trailing, Subprocess.Quote("trailing" + trailing), "backslashes without separators are literal");
        Check.Equal("\"trailing " + trailing + trailing + "\"", Subprocess.Quote("trailing " + trailing), "backslashes before the closing quote double");
        Check.Equal("\"中文 参数\"", Subprocess.Quote("中文 参数"), "CJK with a space");
        Check.Equal("a&b|c>d<e", Subprocess.Quote("a&b|c>d<e"), "cmd metacharacters need no quoting in argv");
    }

    [Check("Subprocess: a timeout kills the process tree and is reported")]
    public static async Task TimeoutKillsTree()
    {
        var clock = System.Diagnostics.Stopwatch.StartNew();
        var result = await Subprocess.Run(Cmd, ["/d", "/c", "ping", "-n", "60", "127.0.0.1"], static _ => { },
            timeout: TimeSpan.FromSeconds(1));
        Check.True(result.TimedOut, "TimedOut flag");
        Check.True(clock.Elapsed < TimeSpan.FromSeconds(15), "the run took " + clock.Elapsed);
    }

    [Check("Subprocess: drains output and input before returning")]
    public static async Task DrainsOutputAndInput()
    {
        // RegressionChecks.testSubprocessDrainsOutputAndInputBeforeReturning. Large volumes on all
        // three streams at once: a runner that reads one stream at a time deadlocks on a full pipe,
        // and one that holds the child's write ends reports truncated output for a clean run.
        var node = Subprocess.SearchPath("node.exe");
        Check.NotNull(node, "node.exe on PATH");
        var script = Path.Combine(Path.GetTempPath(), "cc-drain-" + Guid.NewGuid().ToString("N")[..6] + ".js");
        await File.WriteAllTextAsync(script,
            "const done = (stream, n) => new Promise(resolve => stream.end(Buffer.alloc(n), resolve));\n" +
            "(async () => { await done(process.stdout, 850000); await done(process.stderr, 600000); process.stdin.pipe(process.stdout); })();\n");
        var input = Enumerable.Repeat((byte)'A', 700_000).ToArray();
        var stdout = new List<byte>();
        var stderr = new List<byte>();
        try
        {
            var result = await Subprocess.Run(node!, [script],
                data => { lock (stdout) stdout.AddRange(data); },
                stderr: data => { lock (stderr) stderr.AddRange(data); },
                input: input, timeout: TimeSpan.FromSeconds(8));
            Check.Equal(0, result.Status, "exit code");
            Check.False(result.TimedOut, "TimedOut flag");
            Check.False(result.OutputTruncated, "OutputTruncated flag");
            Check.Equal(1_550_000, stdout.Count, "stdout bytes");
            Check.True(stdout.Skip(stdout.Count - input.Length).SequenceEqual(input), "the echoed input should follow the 850000 bytes");
            Check.Equal(600_000, stderr.Count, "stderr bytes");
        }
        finally { File.Delete(script); }
    }

    [Check("Subprocess: SearchPath resolves cmd.exe and rejects an unknown name")]
    public static void SearchPath()
    {
        Check.NotNull(Subprocess.SearchPath("cmd.exe"), "cmd.exe on PATH");
        Check.Null(Subprocess.SearchPath("definitely-not-a-real-program-xyz.exe"), "unknown program");
    }

    [Check("LocalSQLite: opens and queries a database under a non-ASCII path")]
    public static void SqliteNonAsciiPath()
    {
        // Profile paths live under the user profile; user names are often Chinese on Windows.
        var directory = Paths.Append(Path.GetTempPath(), " CrackCrew 中文目录 😀 " + Guid.NewGuid().ToString("N")[..6]);
        Directory.CreateDirectory(directory);
        var path = Paths.Append(directory, "galaxy.db");
        try
        {
            using var database = new LocalSQLite(path);
            // The engine pre-tokenizes CJK into the `tokens` column (GalaxySearchText); unicode61 alone
            // treats an unspaced CJK run as one token, so the FTS probe uses space-separated terms.
            database.Run("CREATE VIRTUAL TABLE notes USING fts5(body, tokenize='unicode61')");
            database.Run("INSERT INTO notes(body) VALUES(@body)", SqlValue.Text("任务 目录 与 检查点"));
            var found = new List<string>();
            database.Rows("SELECT body FROM notes WHERE notes MATCH @query", row => found.Add(LocalSQLite.Text(row, 0)),
                SqlValue.Text("检查点"));
            Check.Equal(1, found.Count, "FTS5 match on a pre-tokenized term (got " + found.Count + ")");
            Check.Equal("任务 目录 与 检查点", found.FirstOrDefault(""), "text round-trips as UTF-8");

            var readBack = new List<string>();
            database.Rows("SELECT body FROM notes", row => readBack.Add(LocalSQLite.OptionalText(row, 0) ?? ""));
            Check.Equal("任务 目录 与 检查点", readBack.SingleOrDefault(""), "plain read");
            Check.True(File.Exists(path), "database file was created at the non-ASCII path");
        }
        finally { TryDelete(directory); }
    }

    private static void TryDelete(string room)
    {
        try { Directory.Delete(room, true); } catch { }
    }
}

/// <summary>Labels a checks class so the runner and readers can group it.</summary>
[AttributeUsage(AttributeTargets.Class)]
public sealed class ChecksAttribute(string group) : Attribute
{
    public string Group { get; } = group;
}
