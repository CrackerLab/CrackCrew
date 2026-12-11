import Foundation
import Testing
@testable import GlassCrewCore

@Suite
struct StorageDriverChecks {
    private func initialState() -> PersistedAppState {
        var room = TaskRoom(title: "Fixture", folderName: "fixture")
        room.messages = [ChatMessage(senderType: .user, senderName: "User", content: "Initial message")]
        return PersistedAppState(agents: [], activeOrchestratorId: "neon", maxAutoHops: 3, rooms: [room], selectedRoomId: room.id)
    }

    @Test func checkProfileLockAndRetries() async throws {
        let root = try testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let profile = root.appendingPathComponent("locked", isDirectory: true)
        let first = WorkspaceManager(rootOverride: profile)
        let initial = await first.loadStartupData()
        #expect(initial.readOnlyReason == nil)
        var state = initialState()
        first.saveStateAsync(state)
        let initialErrors = await first.flushPersistence()
        #expect(initialErrors.isEmpty)

        let other = WorkspaceManager(rootOverride: profile)
        let readOnly = await other.loadStartupData()
        #expect(readOnly.readOnlyReason != nil)
        #expect(readOnly.state?.rooms.first?.messages.map(\.content) == ["Initial message"])

        let fixture = try LocalSQLite(url: profile.appendingPathComponent("crew.sqlite3"))
        try fixture.run("""
            CREATE TRIGGER test_write_failure BEFORE INSERT ON messages
            BEGIN SELECT RAISE(FAIL, 'Fixture database failure'); END
            """)
        state.rooms[0].messages.append(ChatMessage(senderType: .user, senderName: "User", content: "Pending"))
        first.saveStateAsync(state)
        let writeFailed = await first.flushPersistence()
        #expect(!writeFailed.isEmpty)
        try fixture.run("DROP TRIGGER test_write_failure")
        let retry = await first.flushPersistence()
        #expect(retry.isEmpty)
        let persisted = try CrewRepository(root: profile, readOnly: true).loadState()
        #expect(persisted?.rooms.first?.messages.map(\.content) == ["Initial message", "Pending"])
    }

    @Test func checkRevisionAndRecovery() throws {
        let root = try testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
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
            try stale.saveState(try #require(previous))
            Issue.record("Stale conversation replaced committed chat data")
        } catch is LocalSQLite.Failure {}

        let fixture = try LocalSQLite(url: profile.appendingPathComponent("crew.sqlite3"))
        try fixture.run("UPDATE rooms SET payload = ?", [.blob(Data(#"{"title":"Fixture","folderName":"fixture"}"#.utf8))])
        let restored = try CrewRepository(root: profile).loadState()
        #expect(restored?.rooms.first?.id == state.rooms[0].id)
        #expect(restored?.rooms.first?.messages.count == 2)
        try fixture.run("UPDATE messages SET payload = ? WHERE position = 1",
                        [.blob(Data(#"{"senderType":"future-sender","content":"Fixture","senderName":"Fixture"}"#.utf8))])
        let repository = try CrewRepository(root: profile)
        let partial = try repository.loadState()
        #expect(partial?.rooms.first?.messages.map(\.content) == ["Initial message"])
        #expect(repository.stateRecoveryMessage != nil)
        do {
            try repository.saveState(initialState())
            Issue.record("Unreadable rows were replaced")
        } catch is LocalSQLite.Failure {}
    }

    @Test func checkDriverBoundaries() async throws {
        let root = try testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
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
            let result = await CLIRunner().run(agent: agent, prompt: prompt, workingDirectory: root,
                                                   sessionId: nil, permissionMode: .safe,
                                                   handle: ActiveRunHandle(agentId: agent.id, roomId: UUID()),
                                                   onStreamDelta: { _ in }, onActivity: { _ in })
            #expect((result.errorKind == .none) == expectSuccess, "\(result.errorMessage ?? "Unconfirmed result")")
            #expect(result.finalText == (expectSuccess ? "accepted" : "partial text"))
        }
    }

    @Test func checkOpenCodeExternalDirectoryPermissionAndSandbox() async throws {
        let root = try testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let currentRoom = root.appendingPathComponent("Tasks/current-room", isDirectory: true)
        let historyNotes = root.appendingPathComponent("Tasks/history-room/notes", isDirectory: true)
        try fm.createDirectory(at: currentRoom, withIntermediateDirectories: true)
        try fm.createDirectory(at: historyNotes, withIntermediateDirectories: true)
        let historyBrief = historyNotes.appendingPathComponent("BRIEF.md")
        try Data("historical-lemonade-brief".utf8).write(to: historyBrief)

        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath().path
        let autoJSON = try #require(CLIRunner.openCodePermissionEnvironmentValue(mode: .auto, workingDirectory: currentRoom))
        let autoParsed = try #require(try JSONSerialization.jsonObject(with: Data(autoJSON.utf8)) as? [String: Any])
        let autoExt = try #require(autoParsed["external_directory"] as? [String: String])
        #expect(autoExt["*"] == "deny")
        #expect(autoParsed["doom_loop"] as? String == "deny")
        #expect(autoExt["\(canonicalRoot)/*"] == "allow")
        #expect(autoExt["\(canonicalRoot)/**"] == "allow")

        let mergedJSON = try #require(CLIRunner.openCodePermissionEnvironmentValue(
            mode: .safe,
            workingDirectory: currentRoom,
            existingValue: #"{"read":{"*.secret":"deny"},"external_directory":{"/tmp/custom/*":"allow"}}"#
        ))
        let mergedParsed = try #require(try JSONSerialization.jsonObject(with: Data(mergedJSON.utf8)) as? [String: Any])
        let mergedRead = try #require(mergedParsed["read"] as? [String: String])
        let mergedExt = try #require(mergedParsed["external_directory"] as? [String: String])
        #expect(mergedRead["*.secret"] == "deny")
        #expect(mergedExt["/tmp/custom/*"] == nil)
        #expect(mergedExt["\(canonicalRoot)/**"] == "allow")

        let standaloneJSON = try #require(CLIRunner.openCodePermissionEnvironmentValue(mode: .auto, workingDirectory: root))
        let standalone = try #require(try JSONSerialization.jsonObject(with: Data(standaloneJSON.utf8)) as? [String: Any])
        let standaloneExt = try #require(standalone["external_directory"] as? [String: String])
        #expect(standaloneExt == ["*": "deny", "\(canonicalRoot)/*": "allow", "\(canonicalRoot)/**": "allow"])
        let turboJSON = try #require(CLIRunner.openCodePermissionEnvironmentValue(mode: .turbo, workingDirectory: root))
        let turboParsed = try #require(try JSONSerialization.jsonObject(with: Data(turboJSON.utf8)) as? [String: Any])
        #expect(turboParsed["external_directory"] as? String == "allow")

        let fixtureProfile = try #require(WorkspaceSandbox.profile(
            mode: .auto,
            directory: URL(fileURLWithPath: "/opt/crackcrew-fixture/Tasks/current-room"),
            driver: .opencodeCLI,
            environment: [:]
        ))
        #expect(fixtureProfile.contains("(deny file-write*)"))
        #expect(fixtureProfile.contains("(allow file-write* (subpath \"/opt/crackcrew-fixture/Tasks/current-room\"))"))
        #expect(!fixtureProfile.contains("(allow file-write* (subpath \"/opt/crackcrew-fixture\"))"))
        #expect(!fixtureProfile.contains("(allow file-write* (subpath \"/opt/crackcrew-fixture/Tasks/history-room\"))"))

        let driver = root.appendingPathComponent("mock-opencode")
        let gitDir = currentRoom.appendingPathComponent(".git", isDirectory: true)
        try fm.createDirectory(at: gitDir, withIntermediateDirectories: true)
        let escapedBrief = historyBrief.path.replacingOccurrences(of: "'", with: "'\\''")
        let escapedGitWrite = gitDir.appendingPathComponent("mutated.txt").path.replacingOccurrences(of: "'", with: "'\\''")
        let escapedCurrentWrite = currentRoom.appendingPathComponent("output.txt").path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
            #!/bin/sh
            test -n "$OPENCODE_PERMISSION" || exit 41
            printf '%s' "$OPENCODE_PERMISSION" | /usr/bin/grep -Fq '\(canonicalRoot)/**' || exit 42
            test "$(/bin/cat '\(escapedBrief)')" = "historical-lemonade-brief" || exit 43
            if /usr/bin/touch '\(escapedGitWrite)' 2>/dev/null; then exit 44; fi
            /usr/bin/touch '\(escapedCurrentWrite)' || exit 45
            printf '%s\\n' '{"type":"text","part":{"type":"text","text":"verified-cross-room-read"}}'
            printf '%s\\n' '{"type":"step_finish","part":{"reason":"stop"}}'
            """
        try Data(script.utf8).write(to: driver, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)

        var agent = AgentConfig.defaultRoster().first { $0.driver == .opencodeCLI } ?? AgentConfig.defaultRoster()[0]
        agent.driver = .opencodeCLI
        agent.binaryPath = driver.path
        let result = await CLIRunner().run(
            agent: agent, prompt: "read history brief", workingDirectory: currentRoom,
            sessionId: nil, permissionMode: .auto,
            handle: ActiveRunHandle(agentId: agent.id, roomId: UUID()),
            onStreamDelta: { _ in }, onActivity: { _ in }
        )
        #expect(result.errorKind == .none, "\(result.errorMessage ?? "Unexpected OpenCode error")")
        #expect(result.finalText == "verified-cross-room-read")
        #expect(fm.fileExists(atPath: currentRoom.appendingPathComponent("output.txt").path))
        #expect(!fm.fileExists(atPath: gitDir.appendingPathComponent("mutated.txt").path))
    }
}
