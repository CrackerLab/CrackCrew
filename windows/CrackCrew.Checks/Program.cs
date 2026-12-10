using CrackCrew.Core;

// Temporary harness: exercises Subprocess + WorkspaceSandbox before the rest of the port lands on top.
static class Program
{
    private static int failures;

    static int Main(string[] args)
    {
        var room = Path.Combine(Path.GetTempPath(), "cc-sandbox-probe-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(room);
        Directory.CreateDirectory(Path.Combine(room, ".git"));
        Console.WriteLine("room: " + room);

        Check("shim launch: opencode --version", () =>
        {
            var output = new System.Text.StringBuilder();
            var result = Subprocess.Run("opencode", ["--version"], data => output.Append(data.LenientUtf8()),
                timeout: TimeSpan.FromSeconds(60)).GetAwaiter().GetResult();
            Console.WriteLine("   exit=" + result.Status + " output=" + output.ToString().Trim());
            return result.Status == 0 && output.Length > 0;
        });

        Check("cmd.exe is found on PATH", () => Subprocess.SearchPath("cmd.exe") is not null);

        Run("safe: write inside room is blocked", ExecutionPermissionMode.Safe, room, Path.Combine(room, "out.txt"), expectWritten: false);
        Run("safe: write to user profile is blocked", ExecutionPermissionMode.Safe, room,
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "cc-sandbox-probe.txt"), expectWritten: false);
        Run("safe: write to temp scratch is allowed", ExecutionPermissionMode.Safe, room,
            Path.Combine(WorkspaceSandbox.ScratchDirectory, "probe.txt"), expectWritten: true);
        Run("auto: write inside room is allowed", ExecutionPermissionMode.Auto, room, Path.Combine(room, "ok.txt"), expectWritten: true);
        Run("auto: write inside room/.git is blocked", ExecutionPermissionMode.Auto, room, Path.Combine(room, ".git", "x"), expectWritten: false);
        Run("auto after safe: write to user profile is blocked", ExecutionPermissionMode.Auto, room,
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "cc-sandbox-probe.txt"), expectWritten: false);

        Run("safe again after auto: write inside room is blocked again", ExecutionPermissionMode.Safe, room, Path.Combine(room, "again.txt"), expectWritten: false);
        Run("auto: deleting an existing room file is allowed", ExecutionPermissionMode.Auto, room, Path.Combine(room, "victim.txt"), expectWritten: false, delete: true);
        Run("safe: deleting an existing room file is blocked", ExecutionPermissionMode.Safe, room, Path.Combine(room, "keeper.txt"), expectWritten: true, delete: true);
        Run("auto: a nested folder inside the room is writable", ExecutionPermissionMode.Auto, room, Path.Combine(room, "notes", "nested.txt"), expectWritten: true);
        Run("auto: renaming an existing room file is allowed", ExecutionPermissionMode.Auto, room, Path.Combine(room, "renamed.txt"), expectWritten: true, renameFrom: Path.Combine(room, "ok.txt"));
        Run("safe: renaming an existing room file is blocked", ExecutionPermissionMode.Safe, room, Path.Combine(room, "moved.txt"), expectWritten: false, renameFrom: Path.Combine(room, "renamed.txt"));

        Check("shim launch sandboxed: opencode --version", () =>
        {
            var plan = WorkspaceSandbox.Plan(ExecutionPermissionMode.Safe, room, DriverType.OpencodeCLI, Environment.GetEnvironmentVariables()
                .Cast<System.Collections.DictionaryEntry>().ToDictionary(p => (string)p.Key, p => (string?)p.Value ?? ""));
            var output = new System.Text.StringBuilder();
            var errors = new System.Text.StringBuilder();
            var result = Subprocess.Run("opencode", ["--version"], data => output.Append(data.LenientUtf8()),
                stderr: data => errors.Append(data.LenientUtf8()), directory: room, sandbox: plan,
                timeout: TimeSpan.FromSeconds(90)).GetAwaiter().GetResult();
            Console.WriteLine("   exit=" + result.Status + " out=" + output.ToString().Trim() + " err=" + errors.ToString().Trim()[..Math.Min(200, errors.ToString().Trim().Length)]);
            return result.Status == 0 && output.Length > 0;
        });

        try { Directory.Delete(room, true); } catch { }
        Console.WriteLine(failures == 0 ? "ALL PASSED" : failures + " FAILED");
        return failures == 0 ? 0 : 1;
    }

    private static void Run(string name, ExecutionPermissionMode mode, string room, string target, bool expectWritten,
        bool delete = false, string? renameFrom = null)
    {
        Check(name, () =>
        {
            var plan = WorkspaceSandbox.Plan(mode, room, DriverType.CustomCLI, new Dictionary<string, string>());
            if (renameFrom is not null) { Directory.CreateDirectory(Path.GetDirectoryName(target)!); File.WriteAllText(renameFrom, "existing"); }
            else Directory.CreateDirectory(Path.GetDirectoryName(target)!);
            if (delete) File.WriteAllText(target, "existing");
            else File.Delete(target);

            string[] command = delete ? ["del", target] : renameFrom is not null ? ["move", "/Y", renameFrom, target] : ["echo", "probe>", target];
            var result = Subprocess.Run("cmd.exe", ["/d", "/c", .. command], _ => { }, directory: room, sandbox: plan,
                timeout: TimeSpan.FromSeconds(30)).GetAwaiter().GetResult();

            bool outcome = delete ? File.Exists(target) : renameFrom is not null ? File.Exists(target) && !File.Exists(renameFrom) : File.Exists(target);
            var label = delete ? "stillExists" : renameFrom is not null ? "renamed" : "written";
            Console.WriteLine($"   exit={result.Status} {label}={outcome}");
            return outcome == expectWritten;
        });
    }

    private static void Check(string name, Func<bool> body)
    {
        try
        {
            var ok = body();
            Console.WriteLine((ok ? "PASS  " : "FAIL  ") + name);
            if (!ok) failures++;
        }
        catch (Exception error)
        {
            failures++;
            Console.WriteLine("FAIL  " + name + "  -> " + error.GetType().Name + ": " + error.Message);
        }
    }
}
