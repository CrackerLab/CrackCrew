namespace CrackCrew.Core;

/// Swift `protocol AgentTurnRunning` — anything able to execute one agent turn (CLIRunner today).
public interface AgentTurnRunning
{
    Task<RunnerResult> Run(
        AgentConfig agent, string prompt, string workingDirectory, string? sessionId,
        bool readOnly, ExecutionPermissionMode permissionMode, ActiveRunHandle handle,
        Action<string> onStreamDelta, Action<string> onActivity,
        Action<string> onThinkingDelta, Action<TokenUsageSnapshot> onUsageUpdate);
}

/// `extension AgentTurnRunning` — the convenience entry point with the no-op thinking/usage sinks.
public static class AgentTurnRunningExtensions
{
    public static Task<RunnerResult> Run(
        this AgentTurnRunning runner, AgentConfig agent, string prompt, string workingDirectory, string? sessionId,
        bool readOnly, ExecutionPermissionMode permissionMode = ExecutionPermissionMode.Auto, ActiveRunHandle? handle = null,
        Action<string>? onStreamDelta = null, Action<string>? onActivity = null)
    {
        ArgumentNullException.ThrowIfNull(handle);
        return runner.Run(agent, prompt, workingDirectory, sessionId,
            readOnly, permissionMode, handle, onStreamDelta!, onActivity!, static _ => { }, static _ => { });
    }
}
