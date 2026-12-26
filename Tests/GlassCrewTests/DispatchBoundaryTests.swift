import Foundation
import Testing
@testable import GlassCrewCore

private actor DispatchRecorder: AgentTurnRunning {
    struct Call: Sendable {
        let id: String
        let mode: ExecutionPermissionMode
        let prompt: String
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
        calls.append(Call(id: agent.id, mode: permissionMode, prompt: prompt))
        let text = prompt.hasSuffix("RELAY_TEST") ? "转交\n[[NEXT: @beta | 请完成本步骤]]" : "已处理本地测试"
        return RunnerResult(finalText: text, sessionId: nil, activities: [], errorKind: .none,
                            errorMessage: nil, durationSeconds: 0.01)
    }
}

@Suite(.serialized)
@MainActor
struct DispatchBoundaryTests {
    private func wait(_ ready: () -> Bool) async throws {
        let limit = ContinuousClock.now.advanced(by: .seconds(15))
        while !ready() {
            if ContinuousClock.now >= limit { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func withFixture(_ body: (OrchestratorStore, DispatchRecorder) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dispatch-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = DispatchRecorder()
        let store = OrchestratorStore(workspace: WorkspaceManager(rootOverride: root),
                                      runner: runner, skipAutomaticDiscovery: true)
        try await wait { !store.isLoadingData }
        var a = AgentConfig.defaultRoster()[0]
        a.driver = .customCLI
        a.id = "alpha"
        a.handle = "alpha"
        a.name = "甲"
        var b = a
        b.id = "beta"
        b.handle = "beta"
        b.name = "乙"
        store.agents = [a, b]
        store.selectOrchestrator("alpha")
        store.selectPermissionMode(.safe)
        store.createNewRoom(customMemberIds: ["alpha", "beta"])
        try await body(store, runner)
        _ = await store.prepareToQuit()
        try await wait { !store.isGalaxyRefreshing }
    }

    private func drain(_ store: OrchestratorStore) async throws {
        try await wait { store.runningJobs.isEmpty && store.roomJobs.isEmpty }
    }

    @Test func titlesStayLocalAndRespectCustomNames() async throws {
        try await withFixture { store, runner in
            store.sendUserMessage("你好")
            try await drain(store)
            store.sendUserMessage("@alpha 整理本季度进度报告\n下面是资料")
            try await drain(store)
            #expect(store.currentRoom?.title == "整理本季度进度报告")
            store.createNewRoom(title: "用户自己的名字", customMemberIds: ["alpha"])
            store.sendUserMessage("不要改动自定义的任务名称")
            try await drain(store)
            #expect(store.currentRoom?.title == "用户自己的名字")
            let calls = await runner.calls
            #expect(calls.map(\.id) == ["alpha", "alpha", "alpha"])
        }
    }

    @Test func emptyExplicitRosterDoesNotFallBackOrAcceptInput() async throws {
        try await withFixture { store, runner in
            store.createNewRoom(customMemberIds: ["alpha"])
            var disabled = store.agents[0]
            disabled.isEnabled = false
            store.saveAgent(disabled)
            #expect(store.currentRoomMembers.isEmpty)
            #expect(store.activeOrchestrator == nil)
            let before = store.currentRoom?.messages.count
            store.sendUserMessage("只有甲可以收取此问题")
            try await drain(store)
            #expect(store.currentRoom?.messages.count == before)
            #expect(await runner.calls.isEmpty)
            store.createNewRoom(customMemberIds: ["alpha"])
            #expect(store.activeOrchestrator == nil)
            store.rooms[0].memberIds = nil
            #expect(store.activeOrchestrator?.id == "beta")
        }
    }

    @Test func queueDoesNotElevateAcrossRoomsOrRelays() async throws {
        try await withFixture { store, runner in
            store.rooms[0].hasAutoTitled = true
            store.sendUserMessage("执行 RELAY_TEST")
            store.sendUserMessage("第二次提交")
            store.createNewRoom(customMemberIds: ["alpha"])
            store.selectPermissionMode(.auto)
            try await drain(store)
            let calls = await runner.calls
            #expect(calls.map(\.id) == ["alpha", "beta", "alpha"])
            #expect(calls.map(\.mode) == [.safe, .safe, .safe])
        }
    }

    @Test func tighteningAfterSubmitStillTakesEffect() async throws {
        try await withFixture { store, runner in
            store.rooms[0].hasAutoTitled = true
            store.selectPermissionMode(.turbo)
            store.sendUserMessage("按更新后的权限执行")
            store.selectPermissionMode(.safe)
            try await drain(store)
            #expect(await runner.calls.map(\.mode) == [.safe])
        }
    }

    @Test func removedMemberIsNotReauthorizedByRejoining() async throws {
        try await withFixture { store, runner in
            let room = try #require(store.currentRoom)
            store.rooms[0].hasAutoTitled = true
            store.sendUserMessage("@beta 本条在退群之前提交")
            let id = try #require(store.currentRoom?.messages.last?.id)
            store.removeMember("beta", from: room.id)
            store.addMember("beta", to: room.id)
            try await drain(store)
            #expect(await runner.calls.isEmpty)
            #expect(store.currentRoom?.messages.contains { $0.isError && $0.sourceUserMessageID == id } == true)
            store.sendUserMessage("@beta 本条在重新加入后提交")
            try await drain(store)
            #expect(await runner.calls.map(\.id) == ["beta"])
        }
    }

    @Test func modelChangesOrDisablementLeaveReceipts() async throws {
        try await withFixture { store, runner in
            store.rooms[0].hasAutoTitled = true
            store.sendUserMessage("@alpha 原配置一")
            store.sendUserMessage("@beta 原配置二")
            let ids = Set(store.currentRoom!.messages.map(\.id))
            store.switchAgentModel(agentId: "alpha", to: "new-model")
            var off = store.agents[1]
            off.isEnabled = false
            store.saveAgent(off)
            try await drain(store)
            #expect(await runner.calls.isEmpty)
            let receipts = Set(store.currentRoom!.messages.filter(\.isError).compactMap(\.sourceUserMessageID))
            #expect(receipts == ids)
        }
    }

    @Test(arguments: DriverType.allCases.filter { $0 != .openAIAPI })
    func hiddenDriverFieldIsNotStoredInHeader(driver: DriverType) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try CrewRepository(root: root)
        _ = try db.loadState()
        var a = AgentConfig.defaultRoster()[0]
        a.driver = driver
        a.apiKey = "SYNTHETIC_DISPATCH_TEST"
        try db.saveState(.init(agents: [a], activeOrchestratorId: a.id, maxAutoHops: 1,
                               rooms: [], selectedRoomId: nil, defaultCrewIds: nil, permissionMode: .safe))
        let raw = try LocalSQLite(url: root.appendingPathComponent("crew.sqlite3"), readOnly: true)
        var header = Data()
        try raw.rows("SELECT payload FROM metadata WHERE key = 'state'") { header = LocalSQLite.data($0, 0) }
        #expect(!header.isEmpty && header.range(of: Data(a.apiKey.utf8)) == nil)
        let reloaded = try db.loadState()
        #expect(reloaded?.agents.first?.apiKey == "")
    }

    @Test func outsideOrDisabledMentionsCannotChangeRoomRoster() async throws {
        try await withFixture { store, runner in
            let room = store.createNewRoom(customMemberIds: ["alpha"])
            #expect(!store.sendUserMessage("@beta 未被邀请"))
            store.startWatchdog(roomId: room.id, targetAgentId: "alpha", supervisorAgentId: "beta",
                                intervalMinutes: 60, maxRestarts: 1, goal: "仅测试")
            #expect(store.currentRoom?.watchdog == nil)
            var off = store.agents[1]
            off.isEnabled = false
            store.saveAgent(off)
            #expect(!store.sendUserMessage("@beta 已停用"))
            #expect(store.currentRoom?.messages.isEmpty == true)
            #expect(store.currentRoom?.memberIds == ["alpha"])
            try await drain(store)
            #expect(await runner.calls.isEmpty)
        }
    }

    @Test func cancelledQueueIsVisibleButExcludedFromChatAndSummary() async throws {
        try await withFixture { store, runner in
            store.sendUserMessage("已成功发送的第一条")
            try await drain(store)
            store.sendUserMessage("准备中 UNUSED1")
            store.sendUserMessage("排队中 UNUSED2")
            #expect(store.currentRoom?.messages.last?.awaitingDispatch == true)
            store.stopCurrentRoomRuns()
            try await drain(store)
            let rejected = store.currentRoom!.messages.filter { $0.content.contains("UNUSED") }
            #expect(rejected.count == 2)
            #expect(rejected.allSatisfy { $0.isError && !$0.canIncludeInContext && $0.awaitingDispatch == nil })
            store.compressCurrentRoomContext()
            try await drain(store)
            store.sendUserMessage("重新开始")
            try await drain(store)
            let calls = await runner.calls
            #expect(calls.count == 3)
            #expect(calls.allSatisfy { !$0.prompt.contains("UNUSED") })
        }
    }

    @Test func compressionStopsBeforeLaterUnsentQuestions() async throws {
        try await withFixture { store, runner in
            store.sendUserMessage("第一项 FIRST")
            try await drain(store)
            store.compressCurrentRoomContext()
            store.sendUserMessage("后续提交 FUTURE")
            try await drain(store)
            let calls = await runner.calls
            try #require(calls.count == 3)
            #expect(calls[1].prompt.contains("FIRST"))
            #expect(!calls[1].prompt.contains("FUTURE"))
            #expect(calls[2].prompt.contains("FUTURE"))
            #expect(store.currentRoom?.verifiedCompressionThrough == 2)
        }
    }

    @Test func permissionsAreBoundedInEveryCombination() {
        let modes: [ExecutionPermissionMode] = [.safe, .auto, .turbo]
        for (i, submitted) in modes.enumerated() {
            for (j, current) in modes.enumerated() {
                #expect(current.limited(to: submitted) == modes[min(i, j)])
            }
        }
    }

    @Test func preFixHeaderIsIgnoredAndRewrittenOnNextSave() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try CrewRepository(root: root)
        var agent = AgentConfig.defaultRoster()[0]
        agent.driver = .customCLI
        agent.apiKey = "SYNTHETIC_HEADER_MARKER"
        let old = PersistedAppState(agents: [agent], activeOrchestratorId: agent.id, maxAutoHops: 1,
                                    rooms: [], selectedRoomId: nil, defaultCrewIds: nil, permissionMode: .safe)
        let raw = try LocalSQLite(url: root.appendingPathComponent("crew.sqlite3"))
        try raw.run("INSERT INTO metadata (key, payload) VALUES ('state', ?)", [.blob(try JSONEncoder().encode(old))])
        let clean = try #require(try db.loadState())
        #expect(clean.agents.first?.apiKey == "")
        try db.saveState(clean)
        var bytes = Data()
        try raw.rows("SELECT payload FROM metadata WHERE key = 'state'") { bytes = LocalSQLite.data($0, 0) }
        #expect(!bytes.isEmpty && bytes.range(of: Data(agent.apiKey.utf8)) == nil)
    }

    @Test func startupDoesNotReplayInterruptedQueueOrExposeItsText() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var agent = AgentConfig.defaultRoster()[0]
        agent.id = "alpha"
        agent.handle = "alpha"
        agent.driver = .customCLI
        var room = TaskRoom(title: "测试恢复", folderName: "recovery", memberIds: [agent.id])
        room.messages = [
            ChatMessage(senderType: .user, senderName: "我", content: "LEGACY_ACCEPTED"),
            ChatMessage(senderType: .user, senderName: "我", content: "QUEUED_UNUSED", awaitingDispatch: true)
        ]
        do {
            let db = try CrewRepository(root: root)
            _ = try db.loadState()
            try db.saveState(.init(agents: [agent], activeOrchestratorId: agent.id, maxAutoHops: 1,
                                   rooms: [room], selectedRoomId: room.id, defaultCrewIds: nil, permissionMode: .safe))
        }
        let runner = DispatchRecorder()
        let store = OrchestratorStore(workspace: WorkspaceManager(rootOverride: root),
                                      runner: runner, skipAutomaticDiscovery: true)
        try await wait { !store.isLoadingData }
        let last = try #require(store.currentRoom?.messages.last)
        #expect(last.awaitingDispatch == nil && last.isError && !last.canIncludeInContext)
        store.sendUserMessage("继续正常对话")
        try await drain(store)
        let calls = await runner.calls
        try #require(calls.count == 1)
        #expect(calls[0].prompt.contains("LEGACY_ACCEPTED"))
        #expect(!calls[0].prompt.contains("QUEUED_UNUSED"))
        _ = await store.prepareToQuit()
        try await wait { !store.isGalaxyRefreshing }
    }

    @Test func interruptedMessagesDescribeWhatWasActuallyRecovered() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = WorkspaceManager(rootOverride: root)
        let store = OrchestratorStore(workspace: workspace, skipAutomaticDiscovery: true)
        try await wait { !store.isLoadingData }
        store.createNewRoom(title: "恢复")
        store.rooms[0].messages = ["", "首段"].map {
            ChatMessage(senderType: .agent, senderName: "甲", content: $0, isStreaming: true)
        }
        await store.prepareToQuit()
        let reopened = OrchestratorStore(workspace: workspace, skipAutomaticDiscovery: true)
        try await wait { !reopened.isLoadingData }
        let messages = reopened.currentRoom?.messages ?? []
        #expect(messages.count == 2 && messages.allSatisfy { $0.isError && !$0.isStreaming })
        #expect(messages.first?.content.contains("未能恢复正文") == true)
        #expect(messages.last?.content.hasPrefix("首段") == true)
        #expect(messages.last?.content.contains("可能不完整") == true)
        await reopened.prepareToQuit()
    }

    @Test func attachmentResultsAccountForEachFile() async throws {
        try await withFixture { store, _ in
            let file = store.workspace.rootURL.appendingPathComponent("sample.txt")
            try Data("文本".utf8).write(to: file)
            let missing = store.workspace.rootURL.appendingPathComponent("missing.txt")
            store.attachFiles([file, missing, file])
            try await drain(store)
            let messages = store.currentRoom?.messages ?? []
            #expect(messages.flatMap(\.fileCards).map(\.fileName) == ["sample.txt", "sample-2.txt"])
            #expect(messages.contains { $0.isError && $0.content.contains("missing.txt") })
        }
    }
}
