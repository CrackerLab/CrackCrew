using System.Text.Json;
using CrackCrew.Core;

namespace CrackCrew.Checks;

/// <summary>
/// Ports of Tests/GlassCrewTests/CLIAuthenticationChecks.swift and the stream-parsing /
/// usage-normalisation / runner parts of RegressionChecks.swift that belong to the CLI services.
/// The fake CLIs are node scripts wired through npm-style .cmd shims — the same shape npm installs
/// real CLIs with on Windows, so Subprocess resolves them exactly as it would a shipped CLI.
/// </summary>
[Checks("Cli")]
public static class CliChecks
{
    private static string NewFixture()
    {
        var root = Path.Combine(Path.GetTempPath(), "cc-cli-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(root);
        return root;
    }

    /// Writes a fake CLI: an npm-style .cmd shim (resolved to `node.exe cli.js` by Subprocess)
    /// plus the entry script that prints `events` to stdout. Returns the shim path.
    private static string WriteFixtureCli(string root, string name, string events)
    {
        var directory = Path.Combine(root, "node_modules", name);
        Directory.CreateDirectory(directory);
        var entry = Path.Combine(directory, "cli.js");
        File.WriteAllText(entry, "const events = " + JsonSerializer.Serialize(events) + ";\nprocess.stdout.write(events);\n");
        var shim = Path.Combine(root, name + ".cmd");
        File.WriteAllText(shim, "@ECHO off\r\n\"%dp0%\\node_modules\\" + name + "\\cli.js\" %*\r\n");
        return shim;
    }

    private static async Task<RunnerResult> RunFixture(string root, AgentConfig agent, ExecutionPermissionMode permissionMode)
    {
        return await new CLIRunner().Run(agent, "fixture", root, null,
            permissionMode: permissionMode,
            handle: new ActiveRunHandle(agent.Id, Guid.NewGuid()),
            onStreamDelta: static _ => { },
            onActivity: static _ => { }).ConfigureAwait(false);
    }

    private static void RequireNode()
    {
        Check.NotNull(Subprocess.SearchPath("node.exe"), "node.exe is required for the CLI drivers and must be on PATH");
    }

    // MARK: - CLIAuthenticationChecks.swift

    [Check("Cli: native driver authentication hint (agy)")]
    public static void NativeDriverAuthenticationHintAgy() =>
        NativeDriverAuthenticationHint(DriverType.AgyCLI, "`agy`");

    [Check("Cli: native driver authentication hint (codex)")]
    public static void NativeDriverAuthenticationHintCodex() =>
        NativeDriverAuthenticationHint(DriverType.CodexCLI, "`codex login`");

    [Check("Cli: native driver authentication hint (opencode)")]
    public static void NativeDriverAuthenticationHintOpencode() =>
        NativeDriverAuthenticationHint(DriverType.OpencodeCLI, "`opencode auth login`");

    private static void NativeDriverAuthenticationHint(DriverType driver, string command)
    {
        var raw = "Please log in. The access token has expired.";
        var kind = CLIRunner.ClassifyError(raw);
        Check.True(kind == RunnerErrorKind.AuthExpired, "classifyError should report authExpired");
        var message = CLIRunner.HumanReadableError(kind, raw, 1, driver);
        Check.True(message.Contains(command, StringComparison.Ordinal), $"hint should contain {command}: {message}");
        Check.True(message.Contains(raw, StringComparison.Ordinal), $"hint should contain the raw error: {message}");
    }

    [Check("Cli: unrelated command failure does not suggest signing in")]
    public static void UnrelatedCommandFailureDoesNotSuggestSigningIn()
    {
        var raw = "Cannot load tests for login workflow";
        var kind = CLIRunner.ClassifyError(raw);
        Check.True(kind == RunnerErrorKind.Generic, "classifyError should report generic");
        var message = CLIRunner.HumanReadableError(kind, raw, 1, DriverType.CodexCLI);
        Check.False(message.Contains("`codex login`", StringComparison.Ordinal), "an unrelated failure must not suggest `codex login`");
    }

    // MARK: - RegressionChecks.swift (runner + stream parsing + usage normalisation)

    [Check("Cli: partial CLI failure keeps output and reports the error")]
    public static async Task PartialCLIFailure()
    {
        var root = NewFixture();
        try
        {
            var agent = AgentConfig.DefaultRoster()[0];
            agent.Driver = DriverType.CustomCLI;
            // WIN: the fixture template runs under the PowerShell host shell instead of zsh.
            agent.CustomCommandTemplate = "Write-Output 'partial'; exit 42";
            var result = await RunFixture(root, agent, ExecutionPermissionMode.Turbo).ConfigureAwait(false);
            Check.Equal("partial", result.FinalText, "final text keeps streamed output");
            Check.True(result.ErrorKind != RunnerErrorKind.None, "a non-zero exit must be reported");
        }
        finally { TryDelete(root); }
    }

    [Check("Cli: driver event contract (agy)")]
    public static Task DriverEventContractAgy() => DriverEventContract(DriverType.AgyCLI,
        """
        {"event":"step_update","step_update":{"conversation_id":"fixture-session","step_type":"agent_response","text_delta":"hello"}}
        {"event":"result","result":{"status":"OK","usage":{"input_tokens":12,"output_tokens":3}}}
        """);

    [Check("Cli: driver event contract (codex)")]
    public static Task DriverEventContractCodex() => DriverEventContract(DriverType.CodexCLI,
        """
        {"type":"thread.started","thread_id":"fixture-session"}
        {"type":"item.completed","item":{"id":"message","type":"agent_message","text":"hello"}}
        {"type":"turn.completed","usage":{"input_tokens":12,"output_tokens":3}}
        """);

    [Check("Cli: driver event contract (opencode)")]
    public static Task DriverEventContractOpencode() => DriverEventContract(DriverType.OpencodeCLI,
        """
        {"type":"step_start","sessionID":"fixture-session"}
        {"type":"text","part":{"type":"text","text":"hello"}}
        {"type":"step_finish","part":{"reason":"stop","tokens":{"input":10,"output":3,"cache":{"read":2}}}}
        """);

    private static async Task DriverEventContract(DriverType driver, string events)
    {
        RequireNode();
        var root = NewFixture();
        try
        {
            var shim = WriteFixtureCli(root, driver.RawValue(), events);
            var agent = AgentConfig.DefaultRoster()[0];
            agent.Driver = driver;
            agent.BinaryPath = shim;
            var result = await RunFixture(root, agent, ExecutionPermissionMode.Safe).ConfigureAwait(false);
            Check.True(result.ErrorKind == RunnerErrorKind.None,
                $"{driver.RawValue()}: {result.ErrorMessage ?? "fixture failed"}");
            Check.Equal("fixture-session", result.SessionId, $"{driver.RawValue()} session id");
            Check.Equal("hello", result.FinalText, $"{driver.RawValue()} final text");
            Check.Equal(12, result.Usage?.InputTokens ?? -1, $"{driver.RawValue()} input tokens");
            Check.Equal(3, result.Usage?.OutputTokens ?? -1, $"{driver.RawValue()} output tokens");
        }
        finally { TryDelete(root); }
    }

    [Check("Cli: opencode reasoning stream populates thinking text")]
    public static async Task OpencodeReasoningPopulatesThinkingText()
    {
        RequireNode();
        var root = NewFixture();
        try
        {
            var shim = WriteFixtureCli(root, "opencode-thinking",
                """
                {"type":"step_start","sessionID":"think-session"}
                {"type":"reasoning","part":{"id":"r1","type":"reasoning","text":"checking files first"}}
                {"type":"text","part":{"type":"text","text":"all clear"}}
                {"type":"step_finish","part":{"reason":"stop","tokens":{"input":10,"output":2,"reasoning":6,"cache":{"read":0}}}}
                """);
            var agent = AgentConfig.DefaultRoster()[0];
            agent.Driver = DriverType.OpencodeCLI;
            agent.BinaryPath = shim;
            var result = await RunFixture(root, agent, ExecutionPermissionMode.Turbo).ConfigureAwait(false);
            Check.Equal("all clear", result.FinalText, "final text");
            Check.Equal("checking files first", result.ThinkingText, "thinking text");
            Check.Equal(6, result.Usage?.ThinkingTokens ?? -1, "thinking tokens");
        }
        finally { TryDelete(root); }
    }

    [Check("Cli: opencode permission denied tool error is not swallowed as success")]
    public static async Task OpencodeDeniedToolIsNotSwallowed()
    {
        RequireNode();
        var root = NewFixture();
        try
        {
            var shim = WriteFixtureCli(root, "opencode-denied",
                """
                {"type":"step_start","sessionID":"denied-session"}
                {"type":"tool","part":{"type":"tool","tool":"read","state":{"status":"error","error":"The user rejected permission to use this specific tool call."}}}
                {"type":"step_finish","part":{"reason":"tool-calls"}}
                """);
            var agent = AgentConfig.DefaultRoster()[0];
            agent.Driver = DriverType.OpencodeCLI;
            agent.BinaryPath = shim;
            var result = await RunFixture(root, agent, ExecutionPermissionMode.Turbo).ConfigureAwait(false);
            Check.True(result.ErrorKind != RunnerErrorKind.None,
                $"a permission-denied tool with exit code 0 must not resolve to success: {result.ErrorMessage ?? "no error"}");
        }
        finally { TryDelete(root); }
    }

    private static void TryDelete(string root)
    {
        try { Directory.Delete(root, true); } catch { }
    }
}
