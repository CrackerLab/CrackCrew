import Foundation

enum StorageDriverChecks {
    static func run() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("crackcrew-storage-checks-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await checkProfileLockAndRetries(root: root)
        try checkRevisionAndRecovery(root: root)
        try await checkDriverBoundaries(root: root)
        print("PASS workspace writer exclusion and verified storage retry")
        print("PASS stale writes and per-row recovery preserve existing chat data")
        print("PASS CLI completion checks and long-prompt stdin transport")
    }

    private static func initialState() -> PersistedAppState {
        var room = TaskRoom(title: "Fixture", folderName: "fixture")
        room.messages = [ChatMessage(senderType: .user, senderName: "User", content: "Initial message")]
        return PersistedAppState(agents: [], activeOrchestratorId: "neon", maxAutoHops: 3, rooms: [room], selectedRoomId: room.id)
    }

    private static func checkProfileLockAndRetries(root: URL) async throws {
        let profile = root.appendingPathComponent("locked", isDirectory: true)
        let first = WorkspaceManager(rootOverride: profile)
        let initial = await first.loadStartupData()
        precondition(initial.readOnlyReason == nil)
        var state = initialState()
        first.saveStateAsync(state)
        let initialErrors = await first.flushPersistence()
        precondition(initialErrors.isEmpty)

        let other = WorkspaceManager(rootOverride: profile)
        let readOnly = await other.loadStartupData()
        precondition(readOnly.readOnlyReason != nil)
        precondition(readOnly.state?.rooms.first?.messages.map(\.content) == ["Initial message"])

        let fixture = try LocalSQLite(url: profile.appendingPathComponent("crew.sqlite3"))
        try fixture.run("""
            CREATE TRIGGER test_write_failure BEFORE INSERT ON messages
            BEGIN SELECT RAISE(FAIL, 'Fixture database failure'); END
            """)
        state.rooms[0].messages.append(ChatMessage(senderType: .user, senderName: "User", content: "Pending"))
        first.saveStateAsync(state)
        let writeFailed = await first.flushPersistence()
        precondition(!writeFailed.isEmpty)
        try fixture.run("DROP TRIGGER test_write_failure")
        let retry = await first.flushPersistence()
        precondition(retry.isEmpty)
        let persisted = try CrewRepository(root: profile, readOnly: true).loadState()
        precondition(persisted?.rooms.first?.messages.map(\.content) == ["Initial message", "Pending"])
    }

    private static func checkRevisionAndRecovery(root: URL) throws {
        let profile = root.appendingPathComponent("recovery")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        let first = try CrewRepository(root: profile)
        _ = try first.loadState()
        var state = initialState()
        try first.saveState(state)
        let stale = try CrewRepository(root: profile)
        let previous = try stale.loadState()
        state.rooms[0].messages.append(ChatMessage(senderType: .agent, senderName: "Agent", content: "Latest reply"))
        try first.saveState(state)
        do {
            try stale.saveState(previous!)
            fatalError("Stale conversation replaced committed chat data")
        } catch is LocalSQLite.Failure {}

        let fixture = try LocalSQLite(url: profile.appendingPathComponent("crew.sqlite3"))
        try fixture.run("UPDATE rooms SET payload = ?", [.blob(Data(#"{"title":"Fixture","folderName":"fixture"}"#.utf8))])
        let restored = try CrewRepository(root: profile).loadState()
        precondition(restored?.rooms.first?.id == state.rooms[0].id)
        precondition(restored?.rooms.first?.messages.count == 2)
        try fixture.run("UPDATE messages SET payload = ? WHERE position = 1",
                        [.blob(Data(#"{"senderType":"future-sender","content":"Fixture","senderName":"Fixture"}"#.utf8))])
        let repository = try CrewRepository(root: profile)
        let partial = try repository.loadState()
        precondition(partial?.rooms.first?.messages.map(\.content) == ["Initial message"])
        precondition(repository.stateRecoveryMessage != nil)
        do {
            try repository.saveState(initialState())
            fatalError("Unreadable rows were replaced")
        } catch is LocalSQLite.Failure {}
    }

    private static func checkDriverBoundaries(root: URL) async throws {
        let driver = root.appendingPathComponent("mock-driver")
        let failure = #"{"event":"result","result":{"status":"FAILED","response":"partial text","error":"Fixture cannot complete"}}"#
        let agyOK = #"{"event":"result","result":{"status":"SUCCESS","response":"accepted"}}"#
        let openCodeOK = """
            {"type":"text","part":{"type":"text","text":"accepted"}}
            {"type":"step_finish","part":{"reason":"stop"}}
            """
        let unfinished = #"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"partial text"}}"#
        let longPrompt = String(repeating: "字", count: 22_000)
        for (kind, event, prompt, expectSuccess) in [
            (DriverType.agyCLI, failure, "fixture", false),
            (.agyCLI, unfinished, "fixture", false),
            (.agyCLI, agyOK, longPrompt, true),
            (.opencodeCLI, openCodeOK, longPrompt, true)
        ] {
            let verifyStdin = expectSuccess ? "test \"$(/usr/bin/wc -c)\" -ge 66000 || exit 39\n" : ""
            let script = "#!/bin/sh\n\(verifyStdin)printf '%s\\n' '\(event)'\n"
            try Data(script.utf8).write(to: driver, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)
            var agent = AgentConfig.defaultRoster()[0]
            agent.driver = kind
            agent.binaryPath = driver.path
            let result = await CLIRunner.shared.run(agent: agent, prompt: prompt, workingDirectory: root,
                                                   sessionId: nil, permissionMode: .safe,
                                                   handle: ActiveRunHandle(agentId: agent.id, roomId: UUID()),
                                                   onStreamDelta: { _ in }, onActivity: { _ in })
            precondition((result.errorKind == .none) == expectSuccess, result.errorMessage ?? "Unconfirmed result")
            precondition(result.finalText == (expectSuccess ? "accepted" : "partial text"))
        }
    }
}
