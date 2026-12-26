import Foundation

protocol AgentTurnRunning: Sendable {
    func run(
        agent: AgentConfig, prompt: String, workingDirectory: URL, sessionId: String?,
        readOnly: Bool, permissionMode: ExecutionPermissionMode, handle: ActiveRunHandle,
        onStreamDelta: @escaping @Sendable (String) -> Void,
        onActivity: @escaping @Sendable (String) -> Void,
        onProgress: @escaping @Sendable (ReplyProgressEvent) -> Void,
        onUsageUpdate: @escaping @Sendable (TokenUsageSnapshot) -> Void
    ) async -> RunnerResult
}

extension CLIRunner: AgentTurnRunning {}

extension AgentTurnRunning {
    func run(
        agent: AgentConfig, prompt: String, workingDirectory: URL, sessionId: String?,
        readOnly: Bool, permissionMode: ExecutionPermissionMode = .auto, handle: ActiveRunHandle,
        onStreamDelta: @escaping @Sendable (String) -> Void,
        onActivity: @escaping @Sendable (String) -> Void
    ) async -> RunnerResult {
        await run(agent: agent, prompt: prompt, workingDirectory: workingDirectory, sessionId: sessionId,
                  readOnly: readOnly, permissionMode: permissionMode, handle: handle, onStreamDelta: onStreamDelta,
                  onActivity: onActivity, onProgress: { _ in }, onUsageUpdate: { _ in })
    }
}
