import Foundation
import Testing
@testable import GlassCrewCore

/// Exercises the actual command, subprocess, parser, MainActor batching and database paths.
/// All members are shell fixtures and the only input is synthetic text.
@MainActor
struct LiveReplyIntegrationTests {
    private func wait(_ condition: () -> Bool) async throws {
        let until = ContinuousClock.now + .seconds(15)
        while !condition() {
            guard ContinuousClock.now < until else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(8))
        }
    }

    private func run(
        _ script: String, driver: DriverType = .customCLI, json: Bool = true,
        action: (OrchestratorStore, UUID, URL) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OrchestratorStore(workspace: WorkspaceManager(rootOverride: root), skipAutomaticDiscovery: true)
        do {
            try await wait { !store.isLoadingData }
            var agent = AgentConfig.defaultRoster()[0]
            agent.id = "alpha"
            agent.handle = "alpha"
            agent.driver = driver
            if driver != .customCLI {
                let fixture = root.appendingPathComponent("mock-output")
                try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: fixture)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
                agent.binaryPath = fixture.path
                try #require(EnvironmentResolver.shared.resolveBinary(for: driver, overridePath: fixture.path) == fixture.path)
            }
            agent.modelId = "local-fixture"
            agent.customJSONEvents = json
            agent.customCommandTemplate = script
            store.agents = [agent]
            store.selectPermissionMode(.safe)
            let room = store.createNewRoom(title: "本机回放", customMemberIds: [agent.id])
            #expect(store.sendUserMessage("核对合成数据"))
            try await action(store, room.id, root)
        } catch {
            await store.prepareToQuit()
            throw error
        }
        #expect(await store.prepareToQuit().isEmpty)
    }

    @Test func progressAndPartialAnswerRoundTripWithoutExtraMessages() async throws {
        try await run(#"""
            printf '%s\n' '{"type":"thinking","delta":"NON_DISPLAY_MARKER"}'
            printf '%s\n' '{"type":"progress","id":"step1","text":"正在核对"}'
            printf '%s\n' '{"type":"progress","id":"step1","text":"正在核对 QA_ONLY_PROGRESS"}'
            printf '%s\n' '{"type":"progress","id":"step2","text":"已读 [[NEXT: @alpha | IGNORE]]"}'
            printf '%s\n' '{"type":"text","delta":"开头"}'
            /bin/sleep 0.6
            printf '%s\n' '{"type":"text","delta":"和结尾"}'
            """#) { store, roomID, root in
            try await wait { store.liveMessages.values.first?.message.content == "开头" }
            let live = try #require(store.liveMessages.values.first)
            #expect(live.phase == .writing)
            #expect(live.message.activities.count == 2)
            #expect(live.message.thinkingContent == nil)
            try await wait { !store.isRoomBusy(roomID) }
            let room = try #require(store.currentRoom)
            let answer = try #require(room.messages.last)
            #expect(room.messages.count == 2)
            #expect(answer.content == "开头和结尾")
            #expect(!answer.isStreaming && !answer.isError)
            #expect(!live.phase.showsTyping)
            #expect(store.liveMessages.isEmpty)
            #expect(answer.activities.map(\.label) == ["正在核对 QA_ONLY_PROGRESS", "已读 [[NEXT: @alpha | IGNORE]]"])
            #expect(try RoomHistorySearch(messages: room.messages).matches("QA_ONLY_PROGRESS").isEmpty)
            let agent = try #require(store.agents.first)
            let context = PromptContextBuilder.Context(files: [], brief: nil, todos: nil)
            let next = PromptContextBuilder.build(
                for: agent, room: room, roster: [agent], instruction: "下一条", context: context,
                previousContext: nil, globalMemory: "", recalledHistory: nil, currentOrchestrator: agent,
                hasExistingSession: false, queuedRequestIndex: nil, includeRequestInHistory: false, reviewPrompt: nil
            )
            #expect(next.contains("开头和结尾"))
            #expect(!next.contains("QA_ONLY_PROGRESS") && !next.contains("NON_DISPLAY_MARKER"))
            #expect(await store.finishSaving().isEmpty)
            let copy = await WorkspaceManager(rootOverride: root).loadStartupData()
            let saved = try #require(copy.state?.rooms.first { $0.id == roomID }?.messages.last)
            #expect(saved.activities.map(\.label) == answer.activities.map(\.label))
            #expect(saved.content == answer.content)
            let encoded = try JSONEncoder().encode(saved)
            #expect(!String(decoding: encoded, as: UTF8.self).contains("NON_DISPLAY_MARKER"))
        }
    }

    @Test func cancellationStopsDotsBeforeSubprocessFinishes() async throws {
        try await run(#"""
            printf '%s\n' '{"type":"progress","id":"start","text":"读取合成材料"}'
            printf '%s\n' '{"type":"text","delta":"阶段性输出"}'
            /bin/sleep 10
            printf '%s\n' '{"type":"text","delta":"不应到达"}'
            """#) { store, roomID, _ in
            try await wait { store.liveMessages.values.first?.message.content == "阶段性输出" }
            let live = try #require(store.liveMessages.values.first)
            #expect(live.phase.showsTyping)
            store.stopCurrentRoomRuns()
            #expect(live.phase == .stopping)
            #expect(!live.phase.showsTyping)
            try await wait { !store.isRoomBusy(roomID) }
            let answer = try #require(store.currentRoom?.messages.last)
            #expect(answer.wasStopped == true && answer.isError)
            #expect(!answer.isStreaming)
            #expect(answer.content.contains("阶段性输出"))
            #expect(!answer.content.contains("不应到达"))
            #expect(answer.activities.map(\.label) == ["读取合成材料"])
        }
    }

    @Test func progressAloneCannotFinishATask() async throws {
        try await run(#"""
            printf '%s\n' '{"type":"progress","id":"one","text":"只报告进度"}'
            """#) { store, roomID, _ in
            try await wait { !store.isRoomBusy(roomID) }
            let answer = try #require(store.currentRoom?.messages.last)
            #expect(answer.isError)
            #expect(answer.activities.first?.label == "只报告进度")
            #expect(!answer.content.contains("只报告进度"))
            #expect(!answer.canIncludeInContext)
            #expect(!answer.isStreaming)
        }
    }

    @Test func failedTurnRetainsItsStepsButDoesNotKeepTyping() async throws {
        try await run(#"""
            printf '%s\n' '{"type":"progress","text":"正在执行"}'
            printf '%s\n' '{"type":"text","delta":"已接收的正文"}'
            exit 2
            """#) { store, roomID, _ in
            try await wait { !store.isRoomBusy(roomID) }
            let answer = try #require(store.currentRoom?.messages.last)
            #expect(answer.isError && !answer.isStreaming)
            #expect(answer.content.contains("已接收的正文"))
            #expect(answer.activities.first?.label == "正在执行")
            #expect(!answer.canIncludeInContext)
            #expect(store.liveMessages.isEmpty)
        }
    }

    @Test func lastPartialTextSurvivesAnIdleConnectionBeforeCancel() async throws {
        try await run(#"""
            printf '%s\n' '{"type":"text","delta":"第一句。"}'
            /bin/sleep 0.25
            printf '%s\n' '{"type":"text","delta":"停在半句"}'
            /bin/sleep 14
            """#) { store, roomID, root in
            let expected = "第一句。停在半句"
            try await wait { store.liveMessages.values.first?.message.content == expected }
            try await Task.sleep(for: .milliseconds(2_350))
            #expect(store.isRoomBusy(roomID))
            // Do not call finishSaving() here. An explicit save would mask a missing idle checkpoint.
            let copy = await WorkspaceManager(rootOverride: root).loadStartupData()
            let saved = try #require(copy.state?.rooms.first { $0.id == roomID }?.messages.last)
            #expect(saved.isStreaming)
            #expect(saved.content == expected)
            store.stopCurrentRoomRuns()
            try await wait { !store.isRoomBusy(roomID) }
            #expect(store.currentRoom?.messages.last?.wasStopped == true)
        }
    }

    @Test(arguments: [DriverType.codexCLI, .agyCLI, .opencodeCLI])
    func realDriverFramesStopTypingBeforeSlowProcessCleanup(driver: DriverType) async throws {
        let script: String
        switch driver {
        case .codexCLI:
            script = #"""
                /bin/cat >/dev/null
                printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","id":"p","text":"正在核对"}}'
                /bin/sleep 0.16
                printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","id":"f","text":"已经完成"}}' '{"type":"turn.completed"}'
                """#
        case .agyCLI:
            script = #"""
                printf '%s\n' '{"event":"step_update","step_update":{"step_type":"progress","text_delta":"正在核对","step_index":1}}'
                /bin/sleep 0.16
                printf '%s\n' '{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"已经","step_index":2}}' '{"event":"result","result":{"status":"SUCCESS","response":"已经完成"}}'
                """#
        case .opencodeCLI:
            script = #"""
                /bin/cat >/dev/null
                printf '%s\n' '{"type":"text","part":{"id":"a","text":"正在核对"}}' '{"type":"step_finish","part":{"reason":"tool-calls"}}'
                /bin/sleep 0.16
                printf '%s\n' '{"type":"step_start"}' '{"type":"text","part":{"id":"b","text":"已经完成"}}' '{"type":"step_finish","part":{"reason":"stop"}}'
                """#
        default:
            throw CancellationError()
        }
        try await run(script + "\n/bin/sleep 1.3", driver: driver) { store, roomID, _ in
            try await wait { store.liveMessages.values.first?.message.content == "已经完成" }
            let current = try #require(store.liveMessages.values.first)
            try await Task.sleep(for: .milliseconds(120))
            #expect(store.isRoomBusy(roomID))
            #expect(current.phase == .finishing)
            #expect(!current.phase.showsTyping)
            #expect(current.message.activities.map(\.label) == ["正在核对"])
            let active = try #require(store.activeHandles.values.first)
            #expect(active.telemetrySnapshot().outputTail == "已经完成")
            try await wait { !store.isRoomBusy(roomID) }
            let answer = try #require(store.currentRoom?.messages.last)
            #expect(answer.content == "已经完成")
            #expect(!answer.isError && !answer.isStreaming)
            #expect(answer.activities.map(\.label) == ["正在核对"])
            #expect(store.liveMessages.isEmpty)
        }
    }
}

extension LiveReplyIntegrationTests {
    @Test func openCodeSingleBurstDecisionAndPublicToolsSurviveReopen() async throws {
        let script = #"""
            /bin/cat >/dev/null
            printf '%s\n' '{"type":"step_start"}' '{"type":"reasoning","part":{"id":"q1","type":"reasoning","text":"DO_NOT_RENDER_THIS"}}'
            printf '%s\n' '{"type":"tool_use","part":{"type":"tool","id":"td","tool":"read","state":{"status":"completed"}}}' '{"type":"step_finish","part":{"reason":"tool-calls"}}'
            /bin/sleep 0.12
            printf '%s\n' '{"type":"step_start"}' '{"type":"text","part":{"id":"b","text":"已核对表格的日期和编号。请 Tester 拍板：下一轮允许写入任务目录，还是保持只读？"}}' '{"type":"step_finish","part":{"reason":"stop"}}'
            """#
        try await run(script, driver: .opencodeCLI) { store,roomID,root in
            try await wait { !store.isRoomBusy(roomID) }
            let original = try #require(store.currentRoom?.messages.last)
            #expect(original.decision?.options.count == 2)
            #expect(original.answerBody == "已核对表格的日期和编号。")
            #expect(original.activities.count == 1)
            #expect(original.thinkingContent == nil)
            #expect(!original.content.contains("DO_NOT_RENDER_THIS"))
            #expect(!original.activities.contains { $0.label.contains("DO_NOT_RENDER_THIS") })
            #expect(store.currentRoom?.openDecisionIDs == [original.id])
            #expect(await store.workspace.flushPersistence().isEmpty)
            let copy = await WorkspaceManager(rootOverride: root).loadStartupData()
            let restored = try #require(copy.state?.rooms.first { $0.id == roomID })
            #expect(restored.openDecisionIDs == [original.id])
            #expect(restored.messages.last?.decision == original.decision)
            #expect(restored.messages.last?.content == original.content)
        }
    }
}

extension LiveReplyIntegrationTests {
    @Test func plainCustomOutputIsVisibleWithoutANewlineBeforeExit() async throws {
        try await run(#"""
            printf '%s' '开始处理📋'
            /bin/sleep 1.0
            printf '好了\r\n  正文\r\n\r\n结束\n'
            """#, json: false) { store, roomID, _ in
            try await wait { store.liveMessages.values.first?.message.content == "开始处理📋" || !store.isRoomBusy(roomID) }
            #expect(store.isRoomBusy(roomID))
            #expect(store.liveMessages.values.first?.message.content == "开始处理📋")
            try await wait { !store.isRoomBusy(roomID) }
            let answer = try #require(store.currentRoom?.messages.last)
            #expect(!answer.isError && answer.content == "开始处理📋好了\n  正文\n\n结束")
        }
    }
}
