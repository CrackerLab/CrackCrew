import Foundation
import Testing
@testable import GlassCrewCore

extension StabilityTests {
    @Test func sessionBindingsRejectLegacyDriverModelAndDirectoryMismatches() async throws {
        let workspace = try fixture()
        let realRoom = workspace.appendingPathComponent("current-room")
        let formerRoom = workspace.appendingPathComponent("former-room")
        let roomAlias = workspace.appendingPathComponent("room-alias")
        try FileManager.default.createDirectory(at: realRoom, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: formerRoom, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: roomAlias, withDestinationURL: realRoom)
        let currentPath = SessionBindingValidator.canonicalDirectory(realRoom).path

        var agent = AgentConfig.defaultRoster()[0]
        agent.modelId = "  provider/precise-model\n"
        let requestedModel = SessionBindingValidator.requestedModel(for: agent)
        #expect(requestedModel == "provider/precise-model")

        func decision(_ binding: AgentSessionBinding?, legacy: String? = "fixture-id") async -> SessionBindingValidator.Decision {
            await SessionBindingValidator.validate(binding, legacyID: legacy, agent: agent, workingDirectory: roomAlias)
        }
        func binding(
            id: String = "fixture-id", driver: DriverType = .agyCLI,
            model: String = "provider/precise-model", path: String? = nil,
            version: Int = AgentSessionBinding.currentProtocolVersion
        ) -> AgentSessionBinding {
            AgentSessionBinding(sessionId: id, driver: driver, modelId: model,
                                canonicalWorkingDirectory: path ?? currentPath, promptProtocolVersion: version)
        }

        let current = binding()
        #expect(await decision(current) == .resume(current))
        #expect(await decision(nil) == .discard(.legacy))
        #expect(await decision(binding(version: 1)) == .discard(.promptProtocol))
        #expect(await decision(binding(version: 3)) == .discard(.promptProtocol))
        #expect(await decision(binding(driver: .codexCLI)) == .discard(.driver))
        #expect(await decision(binding(path: formerRoom.path)) == .discard(.directory))
        #expect(await decision(binding(model: "different/precise-model")) == .discard(.model))
        #expect(await decision(binding(model: "")) == .discard(.model))
        #expect(await decision(binding(id: "-fixture-id")) == .discard(.invalidSessionID))
        #expect(await decision(current, legacy: "older-app-edited") == .discard(.inconsistentSessionID))

        agent.modelId = "   "
        let inheritedDefault = binding(model: "")
        #expect(await decision(inheritedDefault) == .resume(inheritedDefault))
        #expect(await decision(current) == .discard(.model))
    }

    @Test func openCodeSessionVerifyUsesOnlyTheIndexedDirectory() async throws {
        let root = try fixture()
        let verified = root.appendingPathComponent("verified-room")
        let elsewhere = root.appendingPathComponent("older-room")
        let alias = root.appendingPathComponent("room-alias")
        try FileManager.default.createDirectory(at: verified, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: verified)
        let path = SessionBindingValidator.canonicalDirectory(verified).path

        let testDatabase = root.appendingPathComponent("opencode.db")
        let connection = try LocalSQLite(url: testDatabase)
        try connection.run("CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT)")
        try connection.run("INSERT INTO session (id, directory) VALUES (?, ?)", [.text("test-id"), .text(elsewhere.path)])

        var agent = AgentConfig.defaultRoster()[0]
        agent.driver = .opencodeCLI
        agent.modelId = ""
        let binding = AgentSessionBinding(sessionId: "test-id", driver: agent.driver, modelId: "", canonicalWorkingDirectory: path)

        func decision(database: URL = testDatabase) async -> SessionBindingValidator.Decision {
            await SessionBindingValidator.validate(binding, legacyID: nil, agent: agent, workingDirectory: verified,
                                                   openCodeDatabase: { database })
        }

        #expect(await decision() == .discard(.openCodeDirectory))
        try connection.run("UPDATE session SET directory = ? WHERE id = ?", [.text(alias.path), .text("test-id")])
        #expect(await decision() == .resume(binding))
        let absentDatabase = root.appendingPathComponent("missing.db")
        #expect(await decision(database: absentDatabase) == .resume(binding))
        #expect(!FileManager.default.fileExists(atPath: absentDatabase.path))

        try connection.run("BEGIN EXCLUSIVE")
        #expect(await decision() == .resume(binding))
        try connection.run("ROLLBACK")
        try connection.run("DELETE FROM session")
        #expect(await decision() == .discard(.openCodeSessionMissing))
        #expect(await SessionBindingValidator.validate(nil, legacyID: "test-id", agent: agent, workingDirectory: verified,
                                                        openCodeDatabase: { testDatabase }) == .discard(.legacy))

        let xdgData = root.appendingPathComponent("data", isDirectory: true)
        let data = xdgData.appendingPathComponent("opencode", isDirectory: true)
        #expect(SessionBindingValidator.openCodeDatabaseURL(environment: ["XDG_DATA_HOME": xdgData.path], home: root)
                == data.appendingPathComponent("opencode.db"))
        #expect(SessionBindingValidator.openCodeDatabaseURL(environment: ["XDG_DATA_HOME": xdgData.path, "OPENCODE_DB": "channel.db"], home: root)
                == data.appendingPathComponent("channel.db"))
        #expect(SessionBindingValidator.openCodeDatabaseURL(environment: ["OPENCODE_DB": testDatabase.path], home: root)
                == testDatabase)
        #expect(SessionBindingValidator.openCodeDatabaseURL(environment: ["OPENCODE_DB": ":memory:"], home: root) == nil)
    }

    @Test func sqliteRoundTripsLegacyAndStructuredSessionsWithoutDroppingChat() throws {
        let repo = try CrewRepository(root: fixture())
        _ = try repo.loadState()
        let member = AgentConfig.defaultRoster()[0]
        var room = TaskRoom(title: "Existing chat", folderName: "saved")
        room.messages = [ChatMessage(senderType: .user, senderName: "Fixture", content: "Keep this")]
        room.agentSessions[member.id] = "legacy-session"
        var state = PersistedAppState(agents: [member], activeOrchestratorId: member.id,
                                      maxAutoHops: 3, rooms: [room], selectedRoomId: room.id)
        try repo.saveState(state)

        let legacy = try #require(repo.loadState()?.rooms.first)
        #expect(legacy.sessionBindings == nil)
        #expect(legacy.agentSessions[member.id] == "legacy-session")
        #expect(legacy.messages.map(\.content) == ["Keep this"])

        let binding = AgentSessionBinding(sessionId: "structured-session", driver: member.driver,
                                          modelId: member.modelId, canonicalWorkingDirectory: "/fixture/saved",
                                          createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        room.setSessionBinding(binding, for: member.id)
        state.rooms = [room]
        try repo.saveState(state)
        var loaded = try #require(repo.loadState()?.rooms.first)
        #expect(loaded.sessionBindings?[member.id] == binding)
        #expect(loaded.agentSessions[member.id] == binding.sessionId)
        #expect(loaded.messages.map(\.content) == ["Keep this"])

        loaded.clearSession(for: member.id)
        #expect(loaded.agentSessions.isEmpty)
        #expect(loaded.sessionBindings == nil)

        loaded.setSessionBinding(binding, for: member.id)
        loaded.clearAllSessions()
        #expect(loaded.agentSessions.isEmpty)
        #expect(loaded.sessionBindings == nil)
    }

    @Test func orchestratorStartsFreshAfterMovingASessionAndThenResumes() async throws {
        let workspace = WorkspaceManager(rootOverride: try fixture())
        let runner = BindingRecordingRunner()
        let store = OrchestratorStore(workspace: workspace, galaxy: GalaxyRAGEngine(workspace: workspace),
                                      runner: runner, skipAutomaticDiscovery: true)
        let clock = ContinuousClock()
        func waitFor(_ isReady: () -> Bool) async throws {
            let deadline = clock.now.advanced(by: .seconds(8))
            while !isReady(), clock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try #require(isReady())
        }
        try await waitFor { !store.isLoadingData }

        var agent = AgentConfig.defaultRoster()[0]
        agent.handle = "binding"
        agent.modelId = "chosen/model"
        let colleague = AgentConfig.defaultRoster()[1]
        store.agents = [agent, colleague]
        store.activeOrchestratorId = agent.id
        store.selectPermissionMode(.safe)
        let room = store.createNewRoom(title: "Fixture", customMemberIds: [agent.id, colleague.id])
        let index = try #require(store.rooms.firstIndex(where: { $0.id == room.id }))
        store.rooms[index].hasAutoTitled = true
        store.rooms[index].setSessionBinding(
            AgentSessionBinding(sessionId: "incorrect-directory", driver: agent.driver, modelId: agent.modelId,
                                canonicalWorkingDirectory: workspace.rootURL.appendingPathComponent("former-room").path),
            for: agent.id
        )

        store.sendUserMessage("@binding 写一行试验结果")
        try await waitFor { !store.anyAgentBusyInCurrentRoom }
        let created = try #require(store.currentRoom?.sessionBindings?[agent.id])
        #expect(created.sessionId == "fresh-session")
        #expect(created.promptProtocolVersion == AgentSessionBinding.currentProtocolVersion)
        #expect(created.canonicalWorkingDirectory == workspace.roomDirectory(for: room).resolvingSymlinksInPath().path)

        store.sendUserMessage("@binding 补充一行记录")
        try await waitFor { !store.anyAgentBusyInCurrentRoom }
        #expect(await runner.requestedSessions == [nil, created.sessionId])
        #expect(store.currentRoom?.sessionBindings?[agent.id] == created)

        // Removing and re-adding a member does not allow the already-running turn
        // to repopulate the binding the removal cleared.
        await runner.holdNextCall()
        store.sendUserMessage("@binding 再补充一行记录")
        let deadline = clock.now.advanced(by: .seconds(8))
        while await !runner.isPaused, clock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let paused = await runner.isPaused
        if !paused { await runner.releaseCall() }
        try #require(paused)
        store.removeMember(agent.id, from: room.id)
        store.addMember(agent.id, to: room.id)
        await runner.releaseCall()
        try await waitFor { !store.anyAgentBusyInCurrentRoom }
        #expect(store.currentRoom?.sessionBindings?[agent.id] == nil)
        #expect(store.currentRoom?.agentSessions[agent.id] == nil)

        await store.prepareToQuit()
        try await waitFor { !store.isGalaxyRefreshing }
    }
}

private actor BindingRecordingRunner: AgentTurnRunning {
    private(set) var requestedSessions: [String?] = []
    private(set) var isPaused = false
    private var hold = false

    func holdNextCall() { hold = true }
    func releaseCall() { hold = false }

    func run(
        agent: AgentConfig, prompt: String, workingDirectory: URL, sessionId: String?,
        readOnly: Bool, permissionMode: ExecutionPermissionMode, handle: ActiveRunHandle,
        onStreamDelta: @escaping @Sendable (String) -> Void, onActivity: @escaping @Sendable (String) -> Void,
        onProgress: @escaping @Sendable (ReplyProgressEvent) -> Void, onUsageUpdate: @escaping @Sendable (TokenUsageSnapshot) -> Void
    ) async -> RunnerResult {
        requestedSessions.append(sessionId)
        if hold {
            isPaused = true
            while hold && !handle.isCancelled && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            isPaused = false
        }
        return RunnerResult(finalText: "试验完成", sessionId: sessionId ?? "fresh-session", activities: [],
                            errorKind: .none, errorMessage: nil, durationSeconds: 0)
    }
}
