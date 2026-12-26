import Foundation
import Testing
@testable import GlassCrewCore

private actor OutcomeRunner: AgentTurnRunning {
    private(set) var inputs: [String] = []
    private(set) var sessions: [String?] = []
    private(set) var waiting = false

    func run(agent: AgentConfig, prompt: String, workingDirectory: URL, sessionId: String?, readOnly: Bool,
             permissionMode: ExecutionPermissionMode, handle: ActiveRunHandle,
             onStreamDelta: @escaping @Sendable (String) -> Void, onActivity: @escaping @Sendable (String) -> Void,
             onProgress: @escaping @Sendable (ReplyProgressEvent) -> Void, onUsageUpdate: @escaping @Sendable (TokenUsageSnapshot) -> Void) async -> RunnerResult {
        inputs.append(prompt)
        sessions.append(sessionId)
        if prompt.hasSuffix("STOP_A") {
            onStreamDelta("RAW-STOP")
            waiting = true
            let limit = ContinuousClock.now + .seconds(8)
            while !handle.isCancelled && ContinuousClock.now < limit { try? await Task.sleep(for: .milliseconds(5)) }
            return RunnerResult(finalText: "RAW-STOP", sessionId: "unused", activities: [], errorKind: .cancelled,
                                errorMessage: "已停止", durationSeconds: 0.1)
        }
        if prompt.hasSuffix("FAIL_A") || agent.id == "beta" {
            return RunnerResult(finalText: "RAW-FAIL", sessionId: "bad", activities: [], errorKind: .generic,
                                errorMessage: "模拟失败", durationSeconds: 0.01)
        }
        return RunnerResult(finalText: "GOOD-ANSWER", sessionId: "session", activities: [], errorKind: .none,
                            errorMessage: nil, durationSeconds: 0.01)
    }
}

// Each scenario starts a store on the main actor and uses the shared workspace workers.
// Serialize scenarios in this suite but retain concurrency within each scenario.
@Suite(.serialized)
@MainActor
struct TurnOutcomeTests {
    private struct WaitTimedOut: Error {
        let file: String
        let line: Int
    }

    private func wait(file: String = #fileID, line: Int = #line, _ ready: () async -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(15)
        while !(await ready()) {
            guard ContinuousClock.now < limit else { throw WaitTimedOut(file: file, line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func run(_ action: (OrchestratorStore, OutcomeRunner) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = OutcomeRunner()
        let store = OrchestratorStore(workspace: WorkspaceManager(rootOverride: root), runner: runner, skipAutomaticDiscovery: true)
        try await wait { !store.isLoadingData }
        store.agents = ["alpha","beta"].map { name in
            var a = AgentConfig.defaultRoster()[0]
            a.id = name
            a.name = name
            a.handle = name
            a.driver = .customCLI
            return a
        }
        store.selectPermissionMode(.safe)
        store.selectOrchestrator("alpha")
        store.createNewRoom(customMemberIds: ["alpha", "beta"])
        do { try await action(store, runner) }
        catch { await store.prepareToQuit(); throw error }
        await store.prepareToQuit()
    }

    @Test func failedOrStoppedRequestsStayVisibleButOutOfLaterPrompts() async throws {
        try await run { store, runner in
            store.sendUserMessage("STOP_A")
            try await wait { await runner.waiting }
            store.stopCurrentRoomRuns()
            try await wait { !store.anyAgentBusyInCurrentRoom }
            store.sendUserMessage("FAIL_A")
            try await wait { !store.anyAgentBusyInCurrentRoom }
            let room = try #require(store.currentRoom)
            #expect(room.messages.count == 4)
            #expect(room.messages.first?.deliverySummary == "@alpha 已停止")
            #expect(room.messages[2].deliverySummary == "@alpha 执行失败")
            #expect(room.messages.allSatisfy { !$0.canIncludeInContext })
            #expect(!room.title.contains("STOP_A") && !room.title.contains("FAIL_A"))
            #expect(room.messages.contains { $0.content.contains("RAW-STOP") })
            #expect(room.messages.contains { $0.content.contains("RAW-FAIL") })
            store.sendUserMessage("GOOD")
            try await wait { !store.anyAgentBusyInCurrentRoom }
            store.compressCurrentRoomContext()
            try await wait { !store.anyAgentBusyInCurrentRoom }
            let prompts = await runner.inputs
            #expect(prompts.count == 4)
            for prompt in prompts.suffix(2) {
                #expect(!prompt.contains("STOP_A") && !prompt.contains("FAIL_A"))
                #expect(!prompt.contains("RAW-STOP") && !prompt.contains("RAW-FAIL"))
            }
            let saved = try #require(store.currentRoom)
            let copy = try JSONDecoder().decode(TaskRoom.self, from: JSONEncoder().encode(saved))
            #expect(copy.messages.prefix(4).allSatisfy { !$0.canIncludeInContext })
        }
    }

    @Test func oneSuccessfulRecipientKeepsTheQuestionButNotFailedProse() async throws {
        try await run { store, runner in
            store.sendUserMessage("@all MIXED")
            try await wait { !store.anyAgentBusyInCurrentRoom }
            let room = try #require(store.currentRoom)
            #expect(room.messages.filter(\.canIncludeInContext).map(\.content) == ["@all MIXED","GOOD-ANSWER"])
            #expect(room.messages.first?.deliverySummary == "@alpha 已回复 · @beta 执行失败")
            store.sendUserMessage("FOLLOW")
            try await wait { !store.anyAgentBusyInCurrentRoom }
            let prompts = await runner.inputs
            #expect(prompts.count == 3)
            #expect(prompts.last?.contains("RAW-FAIL") == false)
        }
    }

    @Test func stopDropsRemainingRecipientAndAnyUnconfirmedPlan() async throws {
        try await run { store, runner in
            store.sendUserMessage("warmup")
            try await wait { !store.anyAgentBusyInCurrentRoom }
            #expect(store.currentRoom?.agentSessions["alpha"] == "session")
            store.sendUserMessage("1. @alpha 整理\n2. @beta STOP_A")
            try await wait { await runner.waiting }
            #expect(store.currentRoom?.todos?.count == 2)
            #expect(store.makePersistedSnapshot().rooms.first?.todos == nil)
            store.stopCurrentRoomRuns()
            try await wait { !store.anyAgentBusyInCurrentRoom }
            let room = try #require(store.currentRoom)
            #expect(room.todos == nil)
            #expect(room.agentSessions["alpha"] == nil)
            #expect(room.messages.last(where: { $0.senderType == .user })?.deliverySummary == "@alpha 已停止 · @beta 未发送")
            #expect(await runner.inputs.count == 2)
            store.sendUserMessage("fresh")
            try await wait { !store.anyAgentBusyInCurrentRoom }
            let sessions = await runner.sessions
            #expect(sessions.count == 3 && sessions[2] == nil)
            let last = await runner.inputs.last
            #expect(last?.contains("STOP_A") == false)
        }
    }

    @Test func queuedTodoRemainsPendingIfTheRunnerFails() async throws {
        try await run { store, _ in
            let room = try #require(store.currentRoom)
            let step = TaskTodoItem(title: "资料整理", status: .pending, assigneeHandle: "beta")
            store.rooms[0].todos = [step]
            store.dispatchTodoItem(step, in: room.id)
            try await wait { !store.anyAgentBusyInCurrentRoom }
            #expect(store.currentRoom?.todos == [step])
            #expect(store.currentRoom?.messages.first?.deliverySummary == "@beta 执行失败")
        }
    }

    @Test func checkpointFailureStopsBeforeDispatchAndKeepsAttachmentCopies() async throws {
        try await run { store, runner in
            let room = try #require(store.currentRoom)
            let dir = await store.workspace.ensureRoomReady(for: room, agents: store.agents)
            let refs = dir.appendingPathComponent(".git/refs/crackcrew")
            try FileManager.default.createDirectory(at: refs, withIntermediateDirectories: true)
            // Fresh disposable repository. A file in place of the pending ref directory forces Git to refuse.
            try Data("fixture".utf8).write(to: refs.appendingPathComponent("pending"), options: .withoutOverwriting)
            store.selectPermissionMode(.auto)
            store.sendUserMessage("checkpoint fixture")
            try await wait { !store.anyAgentBusyInCurrentRoom }
            #expect(await runner.inputs.isEmpty)
            #expect(store.currentRoom?.messages.first?.deliverySummary == "@alpha 未发送")
            #expect(store.currentRoom?.messages.last?.content.contains("恢复点") == true)
            try Data().write(to: refs.appendingPathComponent("recovery.lock"), options: .withoutOverwriting)
            let source = store.workspace.rootURL.appendingPathComponent("sample.txt")
            try Data("data".utf8).write(to: source)
            store.attachFiles([source])
            try await wait { store.roomJobs.isEmpty && store.runningJobs.isEmpty }
            let rows = try #require(store.currentRoom?.messages)
            #expect(rows.flatMap(\.fileCards).contains { $0.fileName == "sample.txt" })
            #expect(rows.last?.isError == true && rows.last?.content.contains("未能建立恢复点") == true)
        }
    }

    @Test func closedAppMarksInterruptedAndUnsentSeparately() async throws {
        try await run { store, _ in
            let a = store.agents[0], b = store.agents[1]
            var user = ChatMessage(senderType: .user, senderName: "我", content: "PREVIOUS")
            user.deliveries = [DeliveryReceipt(a), DeliveryReceipt(b)]
            user.updateDelivery(a, .running)
            store.rooms[0].agentSessions = [a.id: "before"]
            store.rooms[0].messages = [user, ChatMessage(senderType: .agent, agentId: a.id, senderName: a.name,
                content: "prefix", isStreaming: true, sourceUserMessageID: user.id)]
            await store.prepareToQuit()
            let reopened = OrchestratorStore(workspace: store.workspace, skipAutomaticDiscovery: true)
            try await wait { !reopened.isLoadingData }
            let recovered = reopened.currentRoom
            await reopened.prepareToQuit()
            #expect(recovered?.messages.first?.deliverySummary == "@alpha 运行中断 · @beta 未发送")
            #expect(recovered?.messages.allSatisfy { !$0.canIncludeInContext } == true)
            #expect(recovered?.agentSessions.isEmpty == true)
        }
    }

    @Test func discardingCompressionPreviewsDoesNotRunBillOrResetSessions() async throws {
        try await run { store, runner in
            store.rooms[0].messages = (0..<10000).map {
                ChatMessage(senderType: .user, senderName: "我", content: "本地测试 \($0)")
            }
            store.rooms[0].agentSessions = ["alpha":"keep-this-session"]
            let original = try #require(store.currentRoom)
            let baseline = store.usageEntries.count
            for _ in 0..<3 {
                let preview = try #require(await store.previewCompression())
                #expect(preview.messages == 10000 && preview.remaining > 1)
                // Dismissal must require no store-side undo. Only confirmation may dispatch.
            }
            #expect(await runner.inputs.isEmpty)
            #expect(store.usageEntries.count == baseline)
            #expect(store.currentRoom?.messages == original.messages)
            #expect(store.currentRoom?.agentSessions == original.agentSessions)
            #expect(store.currentRoom?.compressionResume == nil)
            #expect(store.runningJobs.isEmpty && store.roomJobs.isEmpty)
            let brief = await store.workspace.readWorkspaceBriefAsync(in: original)
            #expect(brief == nil)
        }
    }

    @Test func confirmationNeverCrossesIntoAnotherRoomOrAReplacementModel() async throws {
        try await run { store, runner in
            store.rooms[0].messages = [ChatMessage(senderType: .user, senderName: "我", content: "same")]
            let first = try #require(store.currentRoom)
            let preview = try #require(await store.previewCompression())
            store.createNewRoom(title: "Other", customMemberIds: ["alpha", "beta"])
            store.rooms[0].messages = first.messages
            store.compressCurrentRoomContext(confirmed: preview)
            try await wait { store.runningJobs.isEmpty && store.roomJobs.isEmpty }
            #expect(await runner.inputs.isEmpty)
            store.selectRoom(first.id)
            var replacement = store.agents[0]
            replacement.modelId += "-replacement"
            store.saveAgent(replacement)
            store.compressCurrentRoomContext(confirmed: preview)
            try await wait { store.runningJobs.isEmpty && store.roomJobs.isEmpty }
            #expect(await runner.inputs.isEmpty)
            #expect(store.usageEntries.isEmpty)
            #expect(store.rooms.allSatisfy { $0.compressionResume == nil })
        }
    }

    @Test func modifiedHistoryInvalidatesAnApprovedPreviewBeforeCallingTheDriver() async throws {
        try await run { store, runner in
            store.rooms[0].messages = [ChatMessage(senderType: .user, senderName: "我", content: "one")]
            let preview = try #require(await store.previewCompression())
            #expect(preview.total == 1)
            store.rooms[0].messages[0].content = "two"
            store.compressCurrentRoomContext(confirmed: preview)
            try await wait { !store.anyAgentBusyInCurrentRoom }
            #expect(await runner.inputs.isEmpty)
            #expect(store.currentRoom?.verifiedCompressionThrough == nil)
        }
    }

    @Test func resumeRequiresTheSamePrefixBriefModelAndFiles() {
        var room = TaskRoom(title: "comp", folderName: "qa")
        room.messages = [ChatMessage(senderType: .user, senderName: "我", content: String(repeating: "甲", count: 15000))]
        var agent = AgentConfig.defaultRoster()[0]
        agent.modelId = "gpt-test"
        func make(_ prior: String = "brief", _ files: [String] = ["a.md"]) -> CompressionPlan {
            CompressionPlan.build(room: room, agent: agent, previous: prior, files: files, revision: 0)
        }
        let initial = make()
        #expect(initial.preview.total == 3 && initial.preview.referenceCost != "未知")
        room.compressionResume = CompressionResume(agentID: agent.id, completed: 2,
                                                   signature: initial.batches[1].signature, brief: "stage 2")
        #expect(make().preview.remaining == 1 && make().initialBrief == "stage 2")
        #expect(make("revised").preview.reused == 0)
        #expect(make("brief", ["b.md"]).preview.reused == 0)
        room.messages[0].content.append("additional")
        #expect(make().preview.reused == 2)
        agent.modelId = "different"
        #expect(make().preview.reused == 0)
        agent.modelId = "gpt-test"
        room.messages[0].content = "changed" + room.messages[0].content
        #expect(make().preview.reused == 0)
    }
}
