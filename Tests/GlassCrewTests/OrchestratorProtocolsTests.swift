import Foundation
import Testing
@testable import GlassCrewCore

@Suite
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
            previousContext: acknowledged, globalMemory: "", recalledHistory: nil, isOrchestrator: true,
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
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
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
        onThinkingDelta: @escaping @Sendable (String) -> Void,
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
