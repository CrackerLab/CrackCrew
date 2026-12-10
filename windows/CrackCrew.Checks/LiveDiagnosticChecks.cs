using CrackCrew.Core;

namespace CrackCrew.Checks;

/// <summary>
/// Diagnostic for the live OpenCode run: launches the CLI exactly as the runner does and prints
/// both streams. Only runs with <c>--live</c>.
/// </summary>
[Checks("LiveDiag")]
public static class LiveDiagnosticChecks
{
    [Check("LiveDiag: opencode raw launch inside the sandbox")]
    public static async Task RawLaunch()
    {
        var room = Path.Combine(Path.GetTempPath(), "cc-diag-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(room);
        try
        {
            foreach (var mode in new[] { ExecutionPermissionMode.Turbo, ExecutionPermissionMode.Safe, ExecutionPermissionMode.Auto })
            {
                var environment = EnvironmentResolver.Shared.ResolvedEnvironment();
                SandboxPlan? plan = mode == ExecutionPermissionMode.Turbo
                    ? null
                    : WorkspaceSandbox.Plan(mode, room, DriverType.OpencodeCLI, environment);
                var output = new System.Text.StringBuilder();
                var errors = new System.Text.StringBuilder();
                var clock = System.Diagnostics.Stopwatch.StartNew();
                var binary = Environment.GetEnvironmentVariable("CRACKCREW_LIVE_OPENCODE") is { Length: > 0 } overridePath
                    ? overridePath
                    : "opencode";
                var result = await Subprocess.Run(binary,
                    ["run", "--format", "json", "--pure", "--thinking", "--dir", room, "--model", "opencode/deepseek-v4.1-flash-free"],
                    data => { lock (output) output.Append(data.LenientUtf8()); },
                    stderr: data => { lock (errors) errors.Append(data.LenientUtf8()); },
                    directory: room, environment: environment, sandbox: plan,
                    input: System.Text.Encoding.UTF8.GetBytes("只回复两个字：收到。不要读取或修改任何文件。"),
                    timeout: TimeSpan.FromSeconds(120));
                Console.WriteLine($"--- {mode}: exit={result.Status} timedOut={result.TimedOut} truncated={result.OutputTruncated} in {clock.Elapsed.TotalSeconds:0.0}s");
                Console.WriteLine("    stdout: " + Trim(output));
                Console.WriteLine("    stderr: " + Trim(errors));
                if (mode != ExecutionPermissionMode.Turbo && result.Status != 0) continue;
                if (result.Status == 0) break;
            }
        }
        finally { try { Directory.Delete(room, true); } catch { } }
    }

    [Check("LiveDiag: opencode models as the catalog invokes it")]
    public static async Task RawModels()
    {
        var binary = EnvironmentResolver.Shared.ResolveBinary(DriverType.OpencodeCLI, "");
        Console.WriteLine("      resolved binary: " + binary);
        foreach (var arguments in new[] { new[] { "models" }, new[] { "--version" } })
        {
            var output = new System.Text.StringBuilder();
            var errors = new System.Text.StringBuilder();
            var clock = System.Diagnostics.Stopwatch.StartNew();
            var result = await Subprocess.Run(binary ?? "opencode", arguments,
                data => { lock (output) output.Append(data.LenientUtf8()); },
                stderr: data => { lock (errors) errors.Append(data.LenientUtf8()); },
                timeout: TimeSpan.FromSeconds(30));
            Console.WriteLine($"--- [{string.Join(' ', arguments)}] exit={result.Status} in {clock.Elapsed.TotalSeconds:0.0}s");
            Console.WriteLine("    stdout: " + Trim(output));
            Console.WriteLine("    stderr: " + Trim(errors));
        }
    }

    private static string Trim(System.Text.StringBuilder builder)
    {
        var text = builder.ToString().Trim();
        return text.Length > 900 ? text[..900] + "…" : text;
    }
}
