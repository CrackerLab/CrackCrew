import Foundation
import Testing
@testable import GlassCrewCore

extension StabilityTests {
    @Test func testReviewDoesNotInterceptWorkspaceActions() {
        var reviewer = AgentConfig.defaultRoster()[0]
        reviewer.id = "checkpoint-author"
        reviewer.handle = "checkpoint-author"
        reviewer.isEnabled = true
        let requests: [(String, Bool)] = [
            ("@checkpoint-author Delete this report", false),
            ("@checkpoint-author 先检查一下，然后执行 git checkout release", false),
            ("@checkpoint-author check this and run `git switch release`", false),
            ("@checkpoint-author check this and refactor the parser", false),
            ("@checkpoint-author 帮我检查并重构解析器", false),
            ("@checkpoint-author 先检查一下再运行git checkout release", false),
            ("@checkpoint-author 审查 `git checkout` 的文档", true),
            ("@checkpoint-author check this and run git checkout --help", true),
            ("@checkpoint-author check this", true)
        ]
        for (text, isReview) in requests {
            let review = WatchdogService.detectExplicitReview(in: text, mentionedAgents: [reviewer],
                                                               allAgents: [reviewer], recentMessages: [])
            checkEqual(review != nil, isReview)
        }
    }

    @MainActor
    @Test func testReviewEvidenceUsesActualChangedPaths() async throws {
        let workspace = WorkspaceManager(rootOverride: try fixture())
        let store = OrchestratorStore(workspace: workspace, galaxy: GalaxyRAGEngine(workspace: workspace),
                                      runner: CLIRunner(), skipAutomaticDiscovery: true)
        try await waitForReviewFixture { !store.isLoadingData }
        var writer = AgentConfig.defaultRoster()[0]
        writer.id = "evidence-writer"
        writer.handle = "writer"
        writer.driver = .customCLI
        writer.customCommandTemplate = "/usr/bin/touch added.md && printf new > updated.md && /bin/rm obsolete.md && printf writer-complete"

        var reviewer = writer
        reviewer.id = "evidence-reviewer"
        reviewer.handle = "reviewer"
        reviewer.customCommandTemplate = """
            if /usr/bin/touch review-write-probe 2>/dev/null; then printf write-allowed; exit; fi
            case {{prompt}} in
                *'已核实的发现'*'没法核实的'*'同根因合并'*'新建 "added.md"'*'删除 "obsolete.md"'*'修改 "updated.md"'*) printf verified-first-review ;;
                *) printf missing-review-evidence ;;
            esac
            """
        store.agents = [writer, reviewer]
        store.activeOrchestratorId = writer.id
        store.selectPermissionMode(.auto)
        let room = store.createNewRoom(title: "Review evidence fixture", customMemberIds: [writer.id, reviewer.id])
        store.rooms[0].hasAutoTitled = true
        let directory = await workspace.ensureRoomReady(for: room, agents: [writer, reviewer])
        try Data("old".utf8).write(to: directory.appendingPathComponent("updated.md"))
        try Data("old".utf8).write(to: directory.appendingPathComponent("obsolete.md"))
        try Data("reference".utf8).write(to: directory.appendingPathComponent("unrelated.md"))

        store.sendUserMessage("@writer 请整理测试文档")
        try await waitForReviewFixture { !store.anyAgentBusyInCurrentRoom }
        let contribution = try require(store.currentRoom?.messages.last { $0.agentId == writer.id })
        checkEqual(contribution.content, "writer-complete")
        let changes = try require(contribution.workspaceChanges)
        checkEqual(changes.map(\.path), ["added.md", "obsolete.md", "updated.md"])
        checkEqual(changes.map(\.kind), [.added, .deleted, .modified])

        store.sendUserMessage("@reviewer 请审查 @writer 刚才的工作")
        try await waitForReviewFixture { !store.anyAgentBusyInCurrentRoom }
        let initialReview = try require(store.currentRoom?.messages.last { $0.agentId == reviewer.id })
        checkEqual(initialReview.content, "verified-first-review")
        checkEqual(initialReview.reviewReceipt?.subjectReplyID, contribution.id)
        checkFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("review-write-probe").path))

        store.agents[1].customCommandTemplate = """
            case {{prompt}} in
                *'同一对象的后续复核'*'高风险或中风险'*'停止反复派发复核'*) printf verified-follow-up ;;
                *) printf missing-follow-up ;;
            esac
            """
        store.sendUserMessage("@reviewer 请再审查 @writer 刚才的工作")
        try await waitForReviewFixture { !store.anyAgentBusyInCurrentRoom }
        checkEqual(store.currentRoom?.messages.last?.content, "verified-follow-up")
        store.agents[1].customCommandTemplate = """
            case {{prompt}} in
                *'同一对象的后续复核'*) printf incorrect-follow-up ;;
                *) printf independent-review ;;
            esac
            """
        store.sendUserMessage("@reviewer 请审查 @writer 的 updated.md")
        try await waitForReviewFixture { !store.anyAgentBusyInCurrentRoom }
        checkEqual(store.currentRoom?.messages.last?.content, "independent-review")

        store.agents[0].customCommandTemplate = """
            case {{prompt}} in
                *'审阅意见是待核验的线索'*'证据不足的意见暂不采纳'*) printf checked-review ;;
                *) printf missing-review-handoff ;;
            esac
            """
        store.sendUserMessage("@writer 请处理上面的评语")
        try await waitForReviewFixture { !store.anyAgentBusyInCurrentRoom }
        checkEqual(store.currentRoom?.messages.last?.content, "checked-review")
        await store.prepareToQuit()
    }

    @MainActor
    private func waitForReviewFixture(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        check(predicate())
    }
}
