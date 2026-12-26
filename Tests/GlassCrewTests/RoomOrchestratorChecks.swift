import Foundation
import Testing
@testable import GlassCrewCore

@Suite(.serialized)
@MainActor
struct RoomOrchestratorChecks {
    @Test(arguments: [true, false])
    func migrationPinsLegacyRoomsAndPreservesExplicitLeads(fromLegacyJSON: Bool) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let (neon, gpt, deepseek) = agents()
        var a = TaskRoom(title: "Room A", folderName: "a", memberIds: [neon.id, deepseek.id])
        a.messages = [ChatMessage(senderType: .user, senderName: "我", content: "既有对话")]
        a.agentSessions[neon.id] = "legacy-session"
        let b = TaskRoom(title: "Room B", folderName: "b", memberIds: [gpt.id, neon.id],
                         orchestratorId: fromLegacyJSON ? nil : gpt.id)
        let c = TaskRoom(title: "Room C", folderName: "c", memberIds: [deepseek.id, gpt.id])
        let state = PersistedAppState(agents: [neon, gpt, deepseek], activeOrchestratorId: neon.id,
                                      maxAutoHops: 3, rooms: [a, b, c], selectedRoomId: a.id,
                                      defaultCrewIds: [neon.id, gpt.id, deepseek.id])
        let legacyURL = root.appendingPathComponent("state.json")
        if fromLegacyJSON {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(state).write(to: legacyURL)
        } else {
            let repository = try CrewRepository(root: root)
            _ = try repository.loadState()
            try repository.saveState(state)
        }
        let originalJSON = fromLegacyJSON ? try Data(contentsOf: legacyURL) : nil
        let workspace = WorkspaceManager(rootOverride: root)
        let store = OrchestratorStore(workspace: workspace, skipAutomaticDiscovery: true)
        try await wait(for: "startup to finish") { !store.isLoadingData }
        #expect(store.currentRoom?.id == a.id)
        #expect(roomLead(a.id, store) == neon.id)
        #expect(roomLead(b.id, store) == (fromLegacyJSON ? neon.id : gpt.id))
        #expect(roomLead(c.id, store) == deepseek.id)
        #expect(store.currentRoom?.messages.map(\.content) == ["既有对话"])
        #expect(store.currentRoom?.agentSessions[neon.id] == "legacy-session")
        #expect(await workspace.flushPersistence().isEmpty)
        let migrated = try CrewRepository(root: root, readOnly: true).loadState()
        #expect(migrated?.rooms.map(\.orchestratorId) == [neon.id, fromLegacyJSON ? neon.id : gpt.id, deepseek.id])
        if let originalJSON { #expect(try Data(contentsOf: legacyURL) == originalJSON) }

        store.selectOrchestrator(deepseek.id, in: a.id)
        store.selectRoom(b.id)
        store.selectOrchestrator(gpt.id)
        store.selectOrchestrator(gpt.id, in: a.id)
        #expect(roomLead(a.id, store) == deepseek.id)
        #expect(roomLead(b.id, store) == gpt.id)
        #expect(roomLead(c.id, store) == deepseek.id)
        let newRoom = store.createNewRoom(customMemberIds: [neon.id, gpt.id])
        #expect(newRoom.orchestratorId == gpt.id)
        await store.prepareToQuit()
        try await wait(for: "the index to finish") { !store.isGalaxyRefreshing }

        let reopened = OrchestratorStore(workspace: WorkspaceManager(rootOverride: root), skipAutomaticDiscovery: true)
        try await wait(for: "reopened startup to finish") { !reopened.isLoadingData }
        #expect(roomLead(a.id, reopened) == deepseek.id)
        #expect(roomLead(b.id, reopened) == gpt.id)
        #expect(roomLead(c.id, reopened) == deepseek.id)
        #expect(roomLead(newRoom.id, reopened) == gpt.id)
        await reopened.prepareToQuit()
        try await wait(for: "the reopened index to finish") { !reopened.isGalaxyRefreshing }
    }

    @Test
    func removingDisablingOrDeletingLeadsRepairsOnlyAffectedRooms() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OrchestratorStore(workspace: WorkspaceManager(rootOverride: root), skipAutomaticDiscovery: true)
        try await wait(for: "startup to finish") { !store.isLoadingData }
        let (neon, gpt, deepseek) = agents()
        let a = store.createNewRoom(title: "Room A", customMemberIds: [neon.id, deepseek.id])
        let b = store.createNewRoom(title: "Room B", customMemberIds: [neon.id, gpt.id])
        let c = store.createNewRoom(title: "Room C", customMemberIds: [neon.id])
        let d = store.createNewRoom(title: "Room D", customMemberIds: [neon.id, deepseek.id])
        store.selectOrchestrator(gpt.id, in: b.id)
        store.removeMember(neon.id, from: a.id)
        #expect(roomLead(a.id, store) == deepseek.id)
        #expect(roomLead(b.id, store) == gpt.id)
        #expect(roomLead(c.id, store) == neon.id)
        #expect(store.activeOrchestratorId == gpt.id)

        var unavailable = neon
        unavailable.isEnabled = false
        store.saveAgent(unavailable)
        // Fail closed for an explicit roster. No member of B may be silently added to C.
        #expect(roomLead(c.id, store) == nil)
        store.selectRoom(c.id)
        #expect(store.currentRoom?.memberIds == [neon.id])
        #expect(!store.sendUserMessage("这条草稿不能发往其他群"))
        #expect(roomLead(a.id, store) == deepseek.id)
        #expect(roomLead(d.id, store) == deepseek.id)
        unavailable.isEnabled = true
        store.saveAgent(unavailable)
        #expect(roomLead(c.id, store) == neon.id)
        #expect(roomLead(d.id, store) == deepseek.id)
        store.deleteAgent(gpt.id)
        #expect(roomLead(b.id, store) == neon.id)
        #expect(roomLead(c.id, store) == neon.id)
        #expect(roomLead(a.id, store) == deepseek.id)
        await store.prepareToQuit()
        try await wait(for: "the index to finish") { !store.isGalaxyRefreshing }
    }

    @Test
    func continuingSessionsUseCurrentRoomAndTurnRoles() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = RoomRoleFixtureRunner()
        let store = OrchestratorStore(workspace: WorkspaceManager(rootOverride: root), runner: runner,
                                      skipAutomaticDiscovery: true)
        try await wait(for: "startup to finish") { !store.isLoadingData }
        store.selectPermissionMode(.safe)
        let (neon, gpt, deepseek) = agents()
        let a = store.createNewRoom(title: "Room A", customMemberIds: [neon.id, deepseek.id])
        let b = store.createNewRoom(title: "Room B", customMemberIds: [neon.id, gpt.id])
        for index in store.rooms.indices { store.rooms[index].hasAutoTitled = true }
        store.selectRoom(a.id)
        store.sendUserMessage("先汇总资料")
        try await wait(for: "room A to finish") { !store.isRoomBusy(a.id) }
        let first = try #require(await runner.calls.last)
        #expect(first.agentID == neon.id)
        #expect(first.sessionID == nil)
        let firstParagraph = try #require(first.prompt.components(separatedBy: "\n\n").first)
        #expect(firstParagraph.contains("本任务群的成员「Neon」"))
        #expect(!firstParagraph.contains("总控") && !firstParagraph.contains("审阅者"))
        #expect(first.prompt.contains("【本轮职责】当前本群总控是你（@neon）"))

        store.selectOrchestrator(deepseek.id, in: a.id)
        store.selectOrchestrator(gpt.id, in: b.id)
        store.sendUserMessage("@neon 撰写报告")
        try await wait(for: "room A to finish") { !store.isRoomBusy(a.id) }
        let continued = try #require(await runner.calls.last)
        #expect(continued.agentID == neon.id)
        #expect(continued.sessionID == "session-neon")
        #expect(continued.prompt.contains("当前本群总控是「DeepSeek」（@deepseek）"))
        #expect(!continued.prompt.contains("当前本群总控是你"))
        #expect(!continued.prompt.contains("本任务群的成员「Neon」"))

        store.selectRoom(b.id)
        store.sendUserMessage("@gpt 审查 @neon")
        try await wait(for: "room B to finish") { !store.isRoomBusy(b.id) }
        let review = try #require(await runner.calls.last)
        #expect(review.agentID == gpt.id)
        #expect(review.sessionID == nil)
        #expect(review.readOnly)
        #expect(review.prompt.contains("【本轮职责】本轮由你担任只读审阅者"))
        store.sendUserMessage("@gpt 起草交付材料")
        try await wait(for: "room B to finish") { !store.isRoomBusy(b.id) }
        let afterReview = try #require(await runner.calls.last)
        #expect(afterReview.sessionID == "session-gpt")
        #expect(!afterReview.readOnly)
        #expect(afterReview.prompt.contains("【本轮职责】当前本群总控是你（@gpt）"))
        #expect(!afterReview.prompt.contains("本轮由你担任只读审阅者"))

        await store.prepareToQuit()
        try await wait(for: "the index to finish") { !store.isGalaxyRefreshing }
    }

    @Test
    func queuedUnaddressedRequestFollowsItsOwnRoomsLatestLead() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = RoomRoleFixtureRunner()
        let store = OrchestratorStore(workspace: WorkspaceManager(rootOverride: root), runner: runner,
                                      skipAutomaticDiscovery: true)
        try await wait(for: "startup to finish") { !store.isLoadingData }
        store.selectPermissionMode(.safe)
        let (neon, gpt, deepseek) = agents()
        let a = store.createNewRoom(title: "Queued room", customMemberIds: [neon.id, deepseek.id])
        let b = store.createNewRoom(title: "Visible room", customMemberIds: [neon.id, gpt.id])
        for index in store.rooms.indices { store.rooms[index].hasAutoTitled = true }
        let gate = RoomRoleGate()
        store.enqueueRoomJob(a.id) { _ in await gate.wait() }
        store.selectRoom(a.id)
        store.sendUserMessage("整理排队中的材料")
        store.selectOrchestrator(deepseek.id, in: a.id)
        store.selectRoom(b.id)
        store.selectOrchestrator(gpt.id)
        await gate.open()
        try await wait(for: "room A to finish") { !store.isRoomBusy(a.id) }
        let calls = await runner.calls
        #expect(calls.map(\.agentID) == [deepseek.id])
        #expect(calls.first?.prompt.contains("当前本群总控是你（@deepseek）") == true)
        #expect(store.activeOrchestrator?.id == gpt.id)
        await store.prepareToQuit()
        try await wait(for: "the index to finish") { !store.isGalaxyRefreshing }
    }

    private func agents() -> (AgentConfig, AgentConfig, AgentConfig) {
        let roster = AgentConfig.defaultRoster()
        return (roster[0], roster[1], roster[2])
    }

    private func roomLead(_ roomID: UUID, _ store: OrchestratorStore) -> String? {
        store.rooms.first { $0.id == roomID }?.orchestratorId
    }

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func wait(for description: String, until predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(predicate(), "Timed out waiting for \(description)")
    }
}

private actor RoomRoleFixtureRunner: AgentTurnRunning {
    struct Call: Sendable {
        let agentID: String
        let sessionID: String?
        let prompt: String
        let readOnly: Bool
    }

    private(set) var calls: [Call] = []

    func run(
        agent: AgentConfig, prompt: String, workingDirectory: URL, sessionId: String?,
        readOnly: Bool, permissionMode: ExecutionPermissionMode, handle: ActiveRunHandle,
        onStreamDelta: @escaping @Sendable (String) -> Void,
        onActivity: @escaping @Sendable (String) -> Void,
        onProgress: @escaping @Sendable (ReplyProgressEvent) -> Void,
        onUsageUpdate: @escaping @Sendable (TokenUsageSnapshot) -> Void
    ) async -> RunnerResult {
        calls.append(Call(agentID: agent.id, sessionID: sessionId, prompt: prompt, readOnly: readOnly))
        return RunnerResult(finalText: "已完成", sessionId: "session-\(agent.id)", activities: [],
                            errorKind: .none, errorMessage: nil, durationSeconds: 0)
    }
}

private actor RoomRoleGate {
    private var isOpen = false
    private var waiter: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiter = $0 }
    }

    func open() {
        isOpen = true
        waiter?.resume()
        waiter = nil
    }
}
