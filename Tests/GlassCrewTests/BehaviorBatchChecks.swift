import Foundation
import SQLite3
import Testing
@testable import GlassCrewCore

@Suite(.serialized)
struct BehaviorBatchChecks {
    @Test @MainActor
    func routineInspectionsStayOutOfTheConversationAndManualInspectionsStillReport() async throws {
        let workspace = WorkspaceManager(rootOverride: makeRoot())
        let runner = WatchdogFixtureRunner()
        let store = OrchestratorStore(workspace: workspace, runner: runner, skipAutomaticDiscovery: true)
        defer {
            store.watchdog.stopAll()
            try? FileManager.default.removeItem(at: workspace.rootURL)
        }
        try await wait { !store.isLoadingData }
        let target = store.agents[0]
        let supervisor = store.agents[1]
        let room = store.createNewRoom(title: "Inspection fixture")
        let index = try #require(store.rooms.firstIndex { $0.id == room.id })
        let subject = "PURCHASE_REQUEST"
        let reply = "SUBSTANTIVE_REPLY"
        let noise = "HISTORICAL_WATCHDOG_NOISE"
        store.rooms[index].messages = [
            ChatMessage(senderType: .user, senderName: "我", content: subject),
            ChatMessage(senderType: .agent, agentId: target.id, senderName: target.name, content: reply)
        ] + (0..<5).map { _ in
            ChatMessage(senderType: .watchdog, agentId: target.id, senderName: "定时监工", content: noise)
        }
        store.startWatchdog(roomId: room.id, targetAgentId: target.id, supervisorAgentId: supervisor.id,
                            intervalMinutes: 60, maxRestarts: 3, goal: "fixture")
        let messageCount = try #require(store.currentRoom?.messages.count)

        await store.performWatchdogInspection(roomId: room.id)
        #expect(store.currentRoom?.watchdog?.lastVerdict == "当前无活跃运行。")
        #expect(store.currentRoom?.watchdog?.lastCheckAt != nil)
        #expect(store.currentRoom?.messages.count == messageCount)
        #expect(await runner.prompts.isEmpty)

        store.rooms[index].watchdog?.localFirst = false
        await store.performWatchdogInspection(roomId: room.id)
        #expect(store.currentRoom?.watchdog?.lastVerdict == "健康")
        #expect(store.currentRoom?.messages.count == messageCount)
        let inspectionPrompt = try #require(await runner.prompts.last)
        #expect(inspectionPrompt.contains(reply))
        #expect(!inspectionPrompt.contains(noise))

        await store.performWatchdogInspection(roomId: room.id, forceModelReview: true)
        #expect(store.currentRoom?.messages.count == messageCount + 1)
        #expect(store.currentRoom?.messages.last?.content.contains("健康") == true)
        #expect(store.currentRoomContextMetrics.activeMessageCount == 2)

        let snapshot = try #require(store.currentRoom)
        let prompt = PromptContextBuilder.build(
            for: supervisor, room: snapshot, roster: [target, supervisor], instruction: "新请求",
            context: .init(files: [], brief: nil, todos: nil), previousContext: nil, globalMemory: "",
            recalledHistory: nil, currentOrchestrator: target, hasExistingSession: false,
            queuedRequestIndex: nil, includeRequestInHistory: false, reviewPrompt: nil
        )
        #expect(prompt.contains(subject))
        #expect(prompt.contains(reply))
        #expect(!prompt.contains(noise))
        #expect(!prompt.contains("巡检正常"))

        await store.prepareToQuit()
        try await wait { !store.isGalaxyRefreshing }
    }

    @Test @MainActor
    func disablingAndDeletingParticipantsReleasesOnlyTheAffectedWatchdogs() async throws {
        let workspace = WorkspaceManager(rootOverride: makeRoot())
        let store = OrchestratorStore(workspace: workspace, skipAutomaticDiscovery: true)
        defer {
            store.watchdog.stopAll()
            try? FileManager.default.removeItem(at: workspace.rootURL)
        }
        try await wait { !store.isLoadingData }
        var firstTarget = store.agents[0]
        let supervisor = store.agents[1]
        let otherTarget = store.agents[2]
        let a = store.createNewRoom(title: "First watch")
        let b = store.createNewRoom(title: "Second watch")
        for (room, target) in [(a, firstTarget), (b, otherTarget)] {
            store.startWatchdog(roomId: room.id, targetAgentId: target.id, supervisorAgentId: supervisor.id,
                                intervalMinutes: 60, maxRestarts: 3, goal: "fixture")
        }
        #expect(store.watchdog.hasSleepAssertion)

        firstTarget.isEnabled = false
        store.saveAgent(firstTarget)
        let first = try #require(store.rooms.first { $0.id == a.id })
        #expect(first.watchdog?.isEnabled == false)
        #expect(first.watchdog?.nextCheckAt == nil)
        #expect(first.watchdog?.lastVerdict?.contains("停用") == true)
        #expect(first.messages.last?.senderType == .system)
        #expect(store.rooms.first { $0.id == b.id }?.watchdog?.isEnabled == true)
        #expect(store.watchdog.hasSleepAssertion)

        store.deleteAgent(supervisor.id)
        let index = try #require(store.rooms.firstIndex { $0.id == b.id })
        #expect(store.rooms[index].watchdog?.isEnabled == false)
        #expect(store.rooms[index].watchdog?.lastVerdict?.contains("删除") == true)
        #expect(!store.watchdog.hasSleepAssertion)

        // Historical state can still reference a supervisor who has disappeared.
        store.rooms[index].watchdog?.isEnabled = true
        store.restoreActiveWatchdogs()
        #expect(store.rooms[index].watchdog?.isEnabled == false)
        #expect(!store.watchdog.hasSleepAssertion)
        store.rooms[index].watchdog?.isEnabled = true
        await store.performWatchdogInspection(roomId: b.id)
        #expect(store.rooms[index].watchdog?.isEnabled == false)
        #expect(!store.watchdog.hasSleepAssertion)

        await store.prepareToQuit()
        try await wait { !store.isGalaxyRefreshing }
    }

    @Test @MainActor
    func freeModelOptOutSurvivesPersistenceAndCatalogReconciliation() async throws {
        let workspace = WorkspaceManager(rootOverride: makeRoot())
        defer { try? FileManager.default.removeItem(at: workspace.rootURL) }
        let store = OrchestratorStore(workspace: workspace, skipAutomaticDiscovery: true)
        try await wait { !store.isLoadingData }
        let freeRoster = AgentConfig.builtInFreeRoster()
        var model = freeRoster[0]
        let other = freeRoster[1]
        let both = DriverModelCatalog(options: [model, other].map {
            ModelOption(id: $0.modelId, displayName: $0.name, group: "opencode")
        })
        let otherOnly = DriverModelCatalog(options: Array(both.options.dropFirst()))
        let legacy = try JSONDecoder().decode(AgentConfig.self, from: Data(#"{"id":"legacy","isEnabled":false}"#.utf8))
        #expect(legacy.userDisabled == nil)

        model.isEnabled = false
        store.saveAgent(model)
        store.syncDynamicOpenCodeFreeAgents(from: both)
        #expect(store.agents.first { $0.id == model.id }?.isEnabled == false)
        #expect(store.agents.first { $0.id == model.id }?.userDisabled == true)
        await store.prepareToQuit()
        try await wait { !store.isGalaxyRefreshing }

        let reopened = OrchestratorStore(workspace: workspace, skipAutomaticDiscovery: true)
        try await wait { !reopened.isLoadingData }
        reopened.syncDynamicOpenCodeFreeAgents(from: both)
        #expect(reopened.agents.first { $0.id == model.id }?.isEnabled == false)
        #expect(reopened.agents.first { $0.id == model.id }?.userDisabled == true)
        model = try #require(reopened.agents.first { $0.id == model.id })
        model.isEnabled = true
        reopened.saveAgent(model)
        reopened.syncDynamicOpenCodeFreeAgents(from: otherOnly)
        #expect(reopened.agents.first { $0.id == model.id }?.isEnabled == false)
        #expect(reopened.agents.first { $0.id == model.id }?.userDisabled == false)
        reopened.syncDynamicOpenCodeFreeAgents(from: both)
        #expect(reopened.agents.first { $0.id == model.id }?.isEnabled == true)
        await reopened.prepareToQuit()
        try await wait { !reopened.isGalaxyRefreshing }
    }

    @Test
    func galaxyCollapsesCanonicallyEquivalentDocumentsAndDoesNotIndexWatchdogMessages() async throws {
        let workspace = WorkspaceManager(rootOverride: makeRoot())
        defer { try? FileManager.default.removeItem(at: workspace.rootURL) }
        var room = TaskRoom(title: "Record fixture", folderName: "record-fixture")
        room.messages = [
            ChatMessage(senderType: .user, senderName: "我", content: "Actual room topic"),
            ChatMessage(senderType: .watchdog, senderName: "定时监工", content: "Watchdog noise")
        ]
        let directory = workspace.roomDirectory(for: room)
        let nested = directory.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let composed = "Caf\u{e9}.md"
        let decomposed = "Cafe\u{301}.md"
        try Data("First sibling".utf8).write(to: directory.appendingPathComponent(composed))
        try Data("Equivalent sibling".utf8).write(to: directory.appendingPathComponent(decomposed))
        try Data("Different relative path".utf8).write(to: nested.appendingPathComponent(composed))

        let preparer = GalaxyPreparer(workspace: workspace)
        let dbURL = workspace.rootURL.appendingPathComponent("fixture-galaxy.db")
        let index = GalaxyIndexStore(dbURL: dbURL)
        for _ in 0..<2 {
            let graph = await preparer.prepareGraph(rooms: [room], changedRoomIDs: [room.id],
                                                     invalidatedPaths: [], forceFileRefresh: false)
            let roomDraft = try #require(graph.rows.first { $0.node.kind == .task }?.draft)
            #expect(roomDraft.summary == "Actual room topic")
            #expect(!roomDraft.body.contains("Watchdog noise"))
            let docs = graph.rows.filter { $0.node.kind == .doc }
            #expect(docs.count == 2)
            #expect(Set(docs.map(\.node.id)).count == docs.count)
            _ = await index.publish(graph)
        }
        let db = try LocalSQLite(url: dbURL, readOnly: true)
        var ftsRows: Int64 = 0
        try db.rows("SELECT COUNT(*) FROM nodes_fts WHERE id LIKE 'doc-%'") { row in
            ftsRows = sqlite3_column_int64(row, 0)
        }
        #expect(ftsRows == 2)
    }

    private func makeRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    @MainActor
    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(predicate())
    }
}

private actor WatchdogFixtureRunner: AgentTurnRunning {
    private(set) var prompts: [String] = []

    func run(
        agent: AgentConfig, prompt: String, workingDirectory: URL, sessionId: String?,
        readOnly: Bool, permissionMode: ExecutionPermissionMode, handle: ActiveRunHandle,
        onStreamDelta: @escaping @Sendable (String) -> Void,
        onActivity: @escaping @Sendable (String) -> Void,
        onProgress: @escaping @Sendable (ReplyProgressEvent) -> Void,
        onUsageUpdate: @escaping @Sendable (TokenUsageSnapshot) -> Void
    ) async -> RunnerResult {
        prompts.append(prompt)
        return RunnerResult(finalText: "STATUS: HEALTHY\nSUMMARY: 健康", sessionId: nil, activities: [],
                            errorKind: .none, errorMessage: nil, durationSeconds: 0)
    }
}
