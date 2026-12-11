import Dispatch
import Foundation
import SQLite3

enum SessionBindingValidator {
    enum DiscardReason: String, Equatable, Sendable {
        case legacy
        case invalidSessionID
        case inconsistentSessionID
        case driver
        case model
        case directory
        case promptProtocol
        case openCodeDirectory
        case openCodeSessionMissing
    }

    enum Decision: Equatable, Sendable {
        case newSession
        case resume(AgentSessionBinding)
        case discard(DiscardReason)
    }

    static func canonicalDirectory(_ directory: URL) -> URL {
        directory.standardizedFileURL.resolvingSymlinksInPath()
    }

    static func requestedModel(for agent: AgentConfig) -> String {
        // Match the native CLI flag. Empty means the CLI's default, not a catalog suggestion.
        agent.modelId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // workingDirectory is the canonical URL used to launch the turn.
    static func binding(
        sessionID: String, agent: AgentConfig, workingDirectory: URL,
        previous: AgentSessionBinding?
    ) -> AgentSessionBinding? {
        guard isValidSessionID(sessionID) else { return nil }
        if let previous, previous.sessionId == sessionID { return previous }
        return AgentSessionBinding(
            sessionId: sessionID, driver: agent.driver, modelId: requestedModel(for: agent),
            canonicalWorkingDirectory: workingDirectory.path
        )
    }

    static func validate(
        _ binding: AgentSessionBinding?, legacyID: String?, agent: AgentConfig, workingDirectory: URL,
        openCodeDatabase: @escaping @Sendable () -> URL? = defaultOpenCodeDatabase
    ) async -> Decision {
        guard let binding else { return legacyID == nil ? .newSession : .discard(.legacy) }
        guard binding.promptProtocolVersion == AgentSessionBinding.currentProtocolVersion else {
            return .discard(.promptProtocol)
        }
        guard isValidSessionID(binding.sessionId) else { return .discard(.invalidSessionID) }
        if let legacyID, legacyID != binding.sessionId { return .discard(.inconsistentSessionID) }
        guard binding.driver == agent.driver else { return .discard(.driver) }
        guard binding.modelId.utf8.elementsEqual(requestedModel(for: agent).utf8) else { return .discard(.model) }
        let path = canonicalDirectory(workingDirectory).path
        guard binding.canonicalWorkingDirectory.utf8.elementsEqual(path.utf8) else { return .discard(.directory) }
        guard agent.driver == .opencodeCLI else { return .resume(binding) }

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let state = openCodeDatabase().map { readOpenCodeDirectory(sessionID: binding.sessionId, database: $0) }
                switch state {
                case .directory(let storedPath):
                    guard storedPath.hasPrefix("/"), !storedPath.utf8.contains(0),
                          canonicalDirectory(URL(fileURLWithPath: storedPath)).path.utf8.elementsEqual(path.utf8) else {
                        continuation.resume(returning: .discard(.openCodeDirectory))
                        return
                    }
                    continuation.resume(returning: .resume(binding))
                case .missingSession:
                    continuation.resume(returning: .discard(.openCodeSessionMissing))
                case .unavailable, nil:
                    continuation.resume(returning: .resume(binding))
                }
            }
        }
    }

    private enum OpenCodeDirectory {
        case directory(String)
        case missingSession
        case unavailable
    }

    private static func readOpenCodeDirectory(sessionID: String, database: URL) -> OpenCodeDirectory {
        guard let connection = try? LocalSQLite(url: database, readOnly: true) else { return .unavailable }
        // Never make a resumable run wait for another OpenCode instance's database lock.
        sqlite3_busy_timeout(connection.handle, 0)
        do {
            var result: OpenCodeDirectory = .missingSession
            try connection.rows("SELECT directory FROM session WHERE id = ? LIMIT 1", [.text(sessionID)]) { row in
                guard let value = sqlite3_column_text(row, 0) else {
                    result = .directory("")
                    return
                }
                let bytes = UnsafeBufferPointer(start: value, count: Int(sqlite3_column_bytes(row, 0)))
                result = .directory(String(bytes: bytes, encoding: .utf8) ?? "")
            }
            return result
        } catch {
            // Older layouts, unavailable databases, and lock contention fall back to the local binding.
            return .unavailable
        }
    }

    static func openCodeDatabaseURL(environment: [String: String], home: URL) -> URL? {
        let dataHome = environment["XDG_DATA_HOME"].flatMap { path in
            path.hasPrefix("/") ? URL(fileURLWithPath: path, isDirectory: true) : nil
        } ?? home.appendingPathComponent(".local/share", isDirectory: true)
        let directory = dataHome.appendingPathComponent("opencode", isDirectory: true)
        guard let override = environment["OPENCODE_DB"], !override.isEmpty else {
            return directory.appendingPathComponent("opencode.db")
        }
        guard override != ":memory:" else { return nil }
        return override.hasPrefix("/") ? URL(fileURLWithPath: override) : directory.appendingPathComponent(override)
    }

    private static func defaultOpenCodeDatabase() -> URL? {
        // Test runners must not probe the developer's OpenCode data.
        guard WorkspaceManager.testRoot() == nil else { return nil }
        let environment = EnvironmentResolver.shared.resolvedEnvironment()
        return openCodeDatabaseURL(environment: environment, home: FileManager.default.homeDirectoryForCurrentUser)
    }

    private static func isValidSessionID(_ value: String) -> Bool {
        !value.isEmpty && !value.hasPrefix("-") && !value.utf8.contains { $0 <= 0x20 || $0 == 0x7f }
    }
}
