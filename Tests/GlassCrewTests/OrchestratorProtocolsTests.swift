import Foundation
import Testing
@testable import GlassCrewCore

@Suite(.serialized)
struct OrchestratorProtocolsTests {
    @Test
    func parsesStructuredHandoffsWithoutExecutingQuotedExamples() {
        let response = """
            初稿已完成。
            [[NEXT: @reviewer | 核对报告]]
            """
        let (body, relay) = ControlProtocolParser.parseRelayDirective(from: response)
        #expect(body.trimmingCharacters(in: .whitespacesAndNewlines) == "初稿已完成。")
        #expect(relay?.targetHandle == "reviewer")
        #expect(relay?.instruction == "核对报告")
        #expect(ControlProtocolParser.parseRelayDirective(from: "> [[NEXT: @reviewer | 只做示例]]").1 == nil)
        #expect(ControlProtocolParser.parseRelayDirective(from: "~~~text\n[[NEXT: @reviewer | 示例]]\n~~~").1 == nil)
        #expect(ControlProtocolParser.parseRelayDirective(from: "~~~text\n[[NEXT: @reviewer | 未结束的示例]]").1 == nil)

        let (chat, steps) = ControlProtocolParser.parseTodoBlock(from: "计划如下\n[[TODO]]\n- [x] 核对数据 | @reviewer\n- [ ] 归档 | @author\n[[/TODO]]")
        #expect(chat.contains("计划如下"))
        #expect(!chat.contains("[[TODO]]"))
        #expect(steps?.map(\.status) == [.done, .pending])
        #expect(steps?.map(\.assigneeHandle) == ["reviewer", "author"])

        let (author, reviewer) = agents()
        let mentioned = ControlProtocolParser.mentionedAgents(in: "@reviewer 和 @author，再请 @reviewer 看一遍",
                                                               candidates: [author, reviewer], broadcast: [author])
        #expect(mentioned.map(\.id) == [reviewer.id, author.id])
        #expect(ControlProtocolParser.mentionedAgents(in: "@all", candidates: [author, reviewer],
                                                      broadcast: [author]).map(\.id) == [author.id])

        // Trailing [[NEXT]] + [[TODO-DONE]] must parse in either order, with blank lines, or on one line.
        let todoID = UUID()
        let nextBeforeDone = """
            已完成采购预算表。

            [[NEXT: @reviewer | 按 brief 起草执行清单 [x] 核验]]
            [[TODO-DONE: \(todoID.uuidString)]]
            """
        let parsedA = ControlProtocolParser.parseTrailingControls(from: nextBeforeDone, todoItemID: todoID)
        #expect(parsedA.cleanedText == "已完成采购预算表。")
        #expect(parsedA.explicitlyCompleted)
        #expect(parsedA.relayDirective?.targetHandle == "reviewer")
        #expect(parsedA.relayDirective?.instruction == "按 brief 起草执行清单 [x] 核验")

        let doneBeforeNext = """
            已完成清单。

            [[TODO-DONE：\(todoID.uuidString.lowercased())]]

            [[NEXT: @author | 终稿审计]]
            """
        let parsedB = ControlProtocolParser.parseTrailingControls(from: doneBeforeNext, todoItemID: todoID)
        #expect(parsedB.cleanedText == "已完成清单。")
        #expect(parsedB.explicitlyCompleted)
        #expect(parsedB.relayDirective?.targetHandle == "author")
        #expect(parsedB.relayDirective?.instruction == "终稿审计")

        let sameLine = "已完成。\n[[NEXT: @reviewer | 下一步]] [[TODO-DONE: \(todoID.uuidString)]]"
        let parsedC = ControlProtocolParser.parseTrailingControls(from: sameLine, todoItemID: todoID)
        #expect(parsedC.cleanedText == "已完成。")
        #expect(parsedC.explicitlyCompleted)
        #expect(parsedC.relayDirective?.targetHandle == "reviewer")
        #expect(parsedC.relayDirective?.instruction == "下一步")

        let wrongID = ControlProtocolParser.parseTrailingControls(
            from: "仅汇报。\n[[NEXT: @reviewer | 请继续]]\n[[TODO-DONE: \(UUID().uuidString)]]",
            todoItemID: todoID
        )
        #expect(!wrongID.explicitlyCompleted)
        #expect(wrongID.relayDirective == nil)

        let fencedControls = "说明\n```text\n[[NEXT: @reviewer | 示例]]\n[[TODO-DONE: \(todoID.uuidString)]]\n```"
        let parsedFenced = ControlProtocolParser.parseTrailingControls(from: fencedControls, todoItemID: todoID)
        #expect(!parsedFenced.explicitlyCompleted)
        #expect(parsedFenced.relayDirective == nil)
    }

    @Test
    @MainActor
    func multiStepRelayContinuesWhenTodoDoneFollowsNextDirective() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = WorkspaceManager(rootOverride: root)
        let runner = FourStepRelayTestRunner()
        let store = OrchestratorStore(workspace: workspace, galaxy: GalaxyRAGEngine(workspace: workspace),
                                      runner: runner, skipAutomaticDiscovery: true)
        try await wait { !store.isLoadingData }
        var lead = AgentConfig.defaultRoster()[0]
        lead.id = "lead"
        lead.handle = "hy4"
        lead.name = "HY4"
        lead.driver = .customCLI
        var budgeter = lead
        budgeter.id = "budgeter"
        budgeter.handle = "dsfree"
        budgeter.name = "DeepSeek"
        var ops = lead
        ops.id = "ops"
        ops.handle = "mimo"
        ops.name = "MiMo"
        store.agents = [lead, budgeter, ops]
        store.activeOrchestratorId = lead.id
        store.maxAutoHops = 3
        store.selectPermissionMode(.safe)
        let room = store.createNewRoom(title: "Relay chain fixture", customMemberIds: [lead.id, budgeter.id, ops.id])
        let index = try #require(store.rooms.firstIndex { $0.id == room.id })
        store.rooms[index].hasAutoTitled = true

        store.sendUserMessage("请按专长接力完成 4 步筹备包")
        try await wait { !store.anyAgentBusyInCurrentRoom }

        #expect(await runner.callOrder == ["hy4", "dsfree", "mimo", "hy4"])
        let todos = try #require(store.currentRoom?.todos)
        #expect(todos.count == 4)
        #expect(todos.allSatisfy { $0.status == .done })
        let agentMessages = (store.currentRoom?.messages ?? []).filter { $0.senderType == .agent }
        #expect(agentMessages.count == 4)
        #expect(agentMessages.allSatisfy { !$0.content.contains("[[NEXT:") && !$0.content.contains("[[TODO-DONE:") })
        await store.prepareToQuit()
        try await wait { !store.isGalaxyRefreshing }
    }

    @Test
    func promptOmitsFutureRequestsAndRemovesAcknowledgedBrief() {
        let (author, _) = agents()
        let precedingReply = ChatMessage(senderType: .agent, agentId: author.id, senderName: author.name, content: "OLD_REPLY")
        var room = TaskRoom(title: "Prompt fixture", folderName: "prompt-fixture")
        room.messages = [
            precedingReply,
            ChatMessage(senderType: .user, senderName: "我", content: "QUEUED_REQUEST"),
            ChatMessage(senderType: .user, senderName: "我", content: "FUTURE_REQUEST")
        ]
        let context = PromptContextBuilder.Context(files: ["same.md"], brief: nil, todos: nil)
        let acknowledged = PromptContextBuilder.Delivery(
            sessionID: "fixture",
            responseID: precedingReply.id,
            values: PromptContextBuilder.Context(files: ["same.md"], brief: "OLD_BRIEF", todos: nil)
        )
        let prompt = PromptContextBuilder.build(
            for: author, room: room, roster: [author], instruction: "QUEUED_REQUEST", context: context,
            previousContext: acknowledged, globalMemory: "", recalledHistory: nil, currentOrchestrator: author,
            hasExistingSession: true, queuedRequestIndex: 1, includeRequestInHistory: false, reviewPrompt: nil
        )
        #expect(prompt.components(separatedBy: "QUEUED_REQUEST").count == 2)
        #expect(!prompt.contains("FUTURE_REQUEST"))
        #expect(!prompt.contains("OLD_REPLY"))
        #expect(!prompt.contains("OLD_BRIEF"))
        #expect(prompt.contains("当前没有任务简报"))
        #expect(!prompt.contains("工作区文件更新"))
    }

    @Test
    func cooldownExpiresOnItsOwn() {
        var failures = AutomaticRelayFailures()
        let now = Date(timeIntervalSince1970: 1_000)
        failures.record(at: now, retryAt: nil)
        #expect(failures.reason(at: now) == nil)
        failures.record(at: now.addingTimeInterval(1), retryAt: nil)
        #expect(failures.reason(at: now.addingTimeInterval(10)) != nil)
        #expect(failures.reason(at: now.addingTimeInterval(182)) == nil)
        failures.record(at: now.addingTimeInterval(200), retryAt: now.addingTimeInterval(300))
        #expect(failures.reason(at: now.addingTimeInterval(201)) == "暂处于限流冷却")
        #expect(failures.reason(at: now.addingTimeInterval(300)) == nil)
    }

    @Test(arguments: [[RunnerErrorKind.rateLimited], [.authExpired, .generic]])
    @MainActor
    func automaticRelayWaitsForManualRetry(_ failures: [RunnerErrorKind]) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = WorkspaceManager(rootOverride: root)
        let runner = HandoffTestRunner(outcomes: failures + [.none, .none])
        let store = OrchestratorStore(workspace: workspace, galaxy: GalaxyRAGEngine(workspace: workspace),
                                      runner: runner, skipAutomaticDiscovery: true)
        try await wait { !store.isLoadingData }
        let (author, reviewer) = agents()
        store.agents = [author, reviewer]
        store.activeOrchestratorId = author.id
        store.selectPermissionMode(.safe)
        let room = store.createNewRoom(title: "Cooldown fixture", customMemberIds: [author.id, reviewer.id])
        let index = try #require(store.rooms.firstIndex { $0.id == room.id })
        store.rooms[index].hasAutoTitled = true

        for _ in failures {
            store.sendUserMessage("@reviewer 手动核对当前材料")
            try await wait { !store.anyAgentBusyInCurrentRoom }
        }
        #expect(await runner.reviewerCalls == failures.count)

        store.sendUserMessage("@author 开始协作")
        try await wait { !store.anyAgentBusyInCurrentRoom }
        #expect(await runner.reviewerCalls == failures.count)
        #expect(store.currentRoom?.messages.contains {
            $0.content.contains("自动接力暂缓") && $0.content.contains("手动 @reviewer")
        } == true)

        store.sendUserMessage("@reviewer 手动重试")
        try await wait { !store.anyAgentBusyInCurrentRoom }
        #expect(await runner.reviewerCalls == failures.count + 1)

        store.sendUserMessage("@author 重新开始协作")
        try await wait { !store.anyAgentBusyInCurrentRoom }
        #expect(await runner.reviewerCalls == failures.count + 2)
        await store.prepareToQuit()
        try await wait { !store.isGalaxyRefreshing }
    }

    private func agents() -> (AgentConfig, AgentConfig) {
        var author = AgentConfig.defaultRoster()[0]
        author.id = "author"
        author.handle = "author"
        author.driver = .customCLI
        var reviewer = author
        reviewer.id = "reviewer"
        reviewer.handle = "reviewer"
        return (author, reviewer)
    }

    @MainActor
    private func wait(_ done: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !done(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        try #require(done())
    }
}

private actor HandoffTestRunner: AgentTurnRunning {
    private var outcomes: ArraySlice<RunnerErrorKind>
    private(set) var reviewerCalls = 0

    init(outcomes: [RunnerErrorKind]) {
        self.outcomes = outcomes[...]
    }

    func run(
        agent: AgentConfig, prompt: String, workingDirectory: URL, sessionId: String?,
        readOnly: Bool, permissionMode: ExecutionPermissionMode, handle: ActiveRunHandle,
        onStreamDelta: @escaping @Sendable (String) -> Void,
        onActivity: @escaping @Sendable (String) -> Void,
        onProgress: @escaping @Sendable (ReplyProgressEvent) -> Void,
        onUsageUpdate: @escaping @Sendable (TokenUsageSnapshot) -> Void
    ) async -> RunnerResult {
        if agent.id == "author" {
            return RunnerResult(finalText: "请继续。\n[[NEXT: @reviewer | 阅读材料并回复]]", sessionId: nil,
                                activities: [], errorKind: .none, errorMessage: nil, durationSeconds: 0)
        }
        reviewerCalls += 1
        let kind = outcomes.popFirst() ?? .none
        return RunnerResult(finalText: kind == .none ? "已完成" : "", sessionId: nil,
                            activities: [], errorKind: kind, errorMessage: kind == .none ? nil : "测试错误", durationSeconds: 0)
    }
}

private actor FourStepRelayTestRunner: AgentTurnRunning {
    private(set) var callOrder: [String] = []

    func run(
        agent: AgentConfig, prompt: String, workingDirectory: URL, sessionId: String?,
        readOnly: Bool, permissionMode: ExecutionPermissionMode, handle: ActiveRunHandle,
        onStreamDelta: @escaping @Sendable (String) -> Void,
        onActivity: @escaping @Sendable (String) -> Void,
        onProgress: @escaping @Sendable (ReplyProgressEvent) -> Void,
        onUsageUpdate: @escaping @Sendable (TokenUsageSnapshot) -> Void
    ) async -> RunnerResult {
        callOrder.append(agent.handle)
        let todoToken = Self.extractTodoDoneToken(from: prompt)
        let reply: String
        switch callOrder.count {
        case 1:
            reply = """
                已完成第 1 步定盘。
                [[TODO]]
                - [x] 定盘规范 | @hy4
                - [ ] 预算表 | @dsfree
                - [ ] 执行清单 | @mimo
                - [ ] 验算定稿 | @hy4
                [[/TODO]]
                [[NEXT: @dsfree | 起草预算表]]
                """
        case 2:
            reply = """
                已完成预算表。

                [[NEXT: @mimo | 起草执行清单]]
                \(todoToken ?? "")
                """
        case 3:
            reply = """
                已完成执行清单。

                [[NEXT: @hy4 | 审计修订并定稿交付]]
                \(todoToken ?? "")
                """
        default:
            reply = """
                全部验算并修订定稿完成。

                \(todoToken ?? "")
                """
        }
        return RunnerResult(finalText: reply, sessionId: "session-\(agent.handle)",
                            activities: [], errorKind: .none, errorMessage: nil, durationSeconds: 0)
    }

    private static func extractTodoDoneToken(from prompt: String) -> String? {
        guard let range = prompt.range(of: #"\[\[TODO-DONE:\s*[0-9A-Fa-f-]+\]\]"#, options: .regularExpression) else {
            return nil
        }
        return String(prompt[range])
    }
}
