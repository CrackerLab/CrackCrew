import Foundation
import Testing
@testable import GlassCrewCore

@Suite(.serialized)
@MainActor
struct HandoffRegressionChecks {
    enum Failure: Error {
        case failed(String)
    }

    private func makeStore(in root: URL) async throws -> (OrchestratorStore, WorkspaceManager, AgentConfig, AgentConfig) {
        let workspace = WorkspaceManager(rootOverride: root)
        let store = OrchestratorStore(workspace: workspace, galaxy: GalaxyRAGEngine(workspace: workspace),
                                      runner: CLIRunner(), skipAutomaticDiscovery: true)
        try await wait { !store.isLoadingData }
        var one = AgentConfig.defaultRoster()[0]
        one.id = "handoff-one"
        one.handle = "one"
        one.driver = .customCLI
        one.customCommandTemplate = """
            case {{prompt}} in
            *FIRST_MARKER*FIRST_MARKER*) printf duplicate ;;
            *FIRST_MARKER*SECOND_MARKER*) printf second-saw-prior ;;
            *FIRST_MARKER*) printf first-once ;;
            *) printf missing ;;
            esac
            """
        var two = one
        two.id = "handoff-two"
        two.handle = "two"
        two.customCommandTemplate = "printf unexpected-visit"
        store.agents = [one, two]
        store.activeOrchestratorId = one.id
        store.selectPermissionMode(.safe)
        return (store, workspace, one, two)
    }

    @Test func queuedHandoffsRetainCausalContext() async throws {
        let root = try testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _, one, _) = try await makeStore(in: root)
        _ = store.createNewRoom(title: "Handoff ordering", customMemberIds: [one.id])
        store.rooms[0].hasAutoTitled = true
        store.sendUserMessage("@one FIRST_MARKER 编写天气提醒")
        store.sendUserMessage("@one SECOND_MARKER 改变会议日期")
        try await wait { !store.anyAgentBusyInCurrentRoom }
        let replies = store.currentRoom?.messages.filter { $0.agentId == one.id }.map(\.content)
        guard replies == ["first-once", "second-saw-prior"] else { throw Failure.failed("Queued prompts lost ordering or duplicated the request: \(String(describing: replies))") }
        await store.prepareToQuit()
    }

    @Test func relaysRespectMarkdownAndRoomMembership() async throws {
        let root = try testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _, one, two) = try await makeStore(in: root)
        _ = store.createNewRoom(title: "Handoff quoting", customMemberIds: [one.id, two.id])
        store.rooms[0].hasAutoTitled = true
        store.agents[0].customCommandTemplate = "printf '%s\\n' '仅解释协议' '~~~text' '[[NEXT: @two | 这是普通示例]]' '~~~'"
        store.sendUserMessage("@one 请仅举例说明")
        try await wait { !store.anyAgentBusyInCurrentRoom }
        guard store.currentRoom?.messages.contains(where: { $0.agentId == two.id }) == false,
              store.currentRoom?.messages.last?.content.contains("[[NEXT: @two") == true else {
            throw Failure.failed("Markdown relay example was executed or removed")
        }
        store.agents[0].customCommandTemplate = "printf '%s\\n' '未获取所需材料' '[[NEXT: @missing | 等待补材料]]'"
        store.rooms[0].todos = [
            TaskTodoItem(title: "准备材料", status: .inProgress, assigneeHandle: "one"),
            TaskTodoItem(title: "审阅材料", status: .pending, assigneeHandle: "two")
        ]
        store.sendUserMessage("@one 请汇报备料进度")
        try await wait { !store.anyAgentBusyInCurrentRoom }
        guard store.currentRoom?.todos?.map(\.status) == [.inProgress, .pending],
              store.currentRoom?.messages.last?.content.contains("@missing") == true else {
            throw Failure.failed("Rejected relay changed Todo completion or went unreported")
        }
        _ = store.createNewRoom(title: "Handoff membership", customMemberIds: [one.id])
        store.rooms[0].hasAutoTitled = true
        store.agents[0].customCommandTemplate = "printf '[[NEXT: @two | 请继续]]'"
        store.sendUserMessage("@one 请汇报下一步")
        try await wait { !store.anyAgentBusyInCurrentRoom }
        guard store.currentRoom?.messages.contains(where: { $0.agentId == two.id }) == false,
              store.currentRoom?.messages.last?.content.contains("@two") == true else {
            throw Failure.failed("Relay crossed the room's roster")
        }
        await store.prepareToQuit()
    }

    @Test func fallbackLeaderRoutesAndPlans() async throws {
        let root = try testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, _, one, two) = try await makeStore(in: root)
        store.activeOrchestratorId = "agent-outside-the-room"
        _ = store.createNewRoom(title: "Fallback leader", customMemberIds: [one.id, two.id])
        store.rooms[0].hasAutoTitled = true
        store.agents[0].customCommandTemplate = "printf '%s\\n' '1. @one 整理材料并提交简报' '2. @two 阅读简报并确认范围'"
        store.sendUserMessage("请按两人分工安排任务")
        try await wait { !store.anyAgentBusyInCurrentRoom }
        guard store.activeOrchestrator?.id == one.id, store.currentRoom?.todos?.count == 2 else {
            throw Failure.failed("Fallback room leader cannot create a plan")
        }
        await store.prepareToQuit()
    }

    @Test func contextDeltaIsAcknowledgedOnlyOnSuccess() async throws {
        let root = try testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (store, workspace, one, _) = try await makeStore(in: root)
        // This fixture emits structured session events and exercises native resume.
        store.agents[0].customJSONEvents = true
        let resume = store.createNewRoom(title: "Resume context", customMemberIds: [one.id])
        store.rooms[0].hasAutoTitled = true
        let directory = await workspace.ensureRoomReady(for: resume, agents: [one])
        let briefFile = directory.appendingPathComponent("notes/BRIEF.md")
        try "FIRST_BRIEF".write(to: briefFile, atomically: true, encoding: .utf8)
        store.agents[0].customCommandTemplate = #"printf '%s\n' '{"type":"message","session_id":"working-session","text":"ready"}'"#
        store.sendUserMessage("@one 初次读任务简报")
        try await wait { !store.anyAgentBusyInCurrentRoom }
        guard store.currentRoom?.agentSessions[one.id] == "working-session" else {
            throw Failure.failed("Fixture did not capture a native session")
        }
        try "REVISED_BRIEF".write(to: briefFile, atomically: true, encoding: .utf8)
        store.agents[0].customCommandTemplate = #"printf '%s\n' '{"type":"message","session_id":"failed-session","text":"partial"}'; exit 1"#
        store.sendUserMessage("@one 使用新的约束")
        try await wait { !store.anyAgentBusyInCurrentRoom }
        guard store.currentRoom?.agentSessions[one.id] == "working-session" else {
            throw Failure.failed("Failed invocation overwrote the confirmed session")
        }
        store.agents[0].customCommandTemplate = """
            case {{prompt}} in
            *REVISED_BRIEF*) printf '%s\\n' '{"type":"message","session_id":"working-session","text":"revision-present"}' ;;
            *) printf missing ;;
            esac
            """
        store.sendUserMessage("@one 继续使用新的约束")
        try await wait { !store.anyAgentBusyInCurrentRoom }
        guard store.currentRoom?.messages.last?.content == "revision-present" else {
            throw Failure.failed("Failed invocation swallowed a context update")
        }
        try FileManager.default.removeItem(at: briefFile)
        store.agents[0].customCommandTemplate = "case {{prompt}} in *当前没有任务简报*) printf tombstone ;; *) printf missing ;; esac"
        store.sendUserMessage("@one 任务简报已清空")
        try await wait { !store.anyAgentBusyInCurrentRoom }
        guard store.currentRoom?.messages.last?.content == "tombstone" else {
            throw Failure.failed("Resumed native session missed the cleared brief")
        }
        await store.prepareToQuit()
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !predicate(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard predicate() else { throw Failure.failed("Timed out waiting for local handoff fixture") }
    }
}
