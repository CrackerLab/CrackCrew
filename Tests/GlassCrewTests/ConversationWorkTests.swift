import Foundation
import Testing
@testable import GlassCrewCore

@Suite(.serialized)
struct PendingQuestionsTests {
    private func fixture() throws -> (TaskRoom, ChatMessage) {
        let asked = ChatMessage(senderType: .user, senderName: "我", content: "请复核")
        let item = try #require(ReplyDecision.structured("[[ASK: 如何继续 | 单独复核 | 请同事处理]]"))
        let card = ChatMessage(senderType: .agent, agentId: "alpha", senderName: "甲", content: "核对完成",
                               sourceUserMessageID: asked.id, decision: item)
        return (TaskRoom(title: "复核", folderName: "room", messages: [asked, card]), card)
    }

    @Test func rejectedReplacementDoesNotLoseUnansweredQuestion() throws {
        let (source, card) = try fixture()
        for phase in [DeliveryReceipt.Phase.unsent, .stopped, .interrupted, .failed] {
            var room = source
            var message = ChatMessage(senderType: .user, senderName: "我", content: "其他事项", awaitingDispatch: true)
            let member = AgentConfig.defaultRoster()[0]
            message.deliveries = [DeliveryReceipt(member)]
            message.updateDelivery(member, phase)
            room.messages.append(message)
            #expect(message.isError && !message.canIncludeInContext)
            #expect(room.openDecisionIDs == [card.id], "Closed after \(phase.rawValue)")
        }
    }

    @Test func pendingOrCancelledReplacementPreservesQuestionUntilDelivery() throws {
        let (source, card) = try fixture()
        var room = source
        let member = AgentConfig.defaultRoster()[0]
        var message = ChatMessage(senderType: .user, senderName: "我", content: "换个问题", awaitingDispatch: true)
        message.deliveries = [DeliveryReceipt(member)]
        room.messages.append(message)
        #expect(room.openDecisionIDs == [card.id])
        room.messages[2].updateDelivery(member, .running)
        #expect(room.openDecisionIDs == [card.id])
        room.messages[2].updateDelivery(member, .succeeded)
        #expect(room.openDecisionIDs.isEmpty)
    }

    @Test func earlierDecisionStaysClosedAfterARealNewerRequest() throws {
        var (room, _) = try fixture()
        room.messages.append(ChatMessage(senderType: .user, senderName: "我", content: "新任务"))
        room.messages.append(ChatMessage(senderType: .user, senderName: "我", content: "未发送", isError: true))
        #expect(room.openDecisionIDs.isEmpty)
    }
}

private actor WorkQueueRunner: AgentTurnRunning {
    struct Call: Sendable {
        var member: String
        var prompt: String
        var mode: ExecutionPermissionMode
    }
    private(set) var calls: [Call] = []
    private var unlocked = false
    func release() { unlocked = true }

    func run(agent: AgentConfig, prompt: String, workingDirectory: URL, sessionId: String?, readOnly: Bool,
             permissionMode: ExecutionPermissionMode, handle: ActiveRunHandle,
             onStreamDelta: @escaping @Sendable (String) -> Void, onActivity: @escaping @Sendable (String) -> Void,
             onProgress: @escaping @Sendable (ReplyProgressEvent) -> Void,
             onUsageUpdate: @escaping @Sendable (TokenUsageSnapshot) -> Void) async -> RunnerResult {
        calls.append(Call(member: agent.id, prompt: prompt, mode: permissionMode))
        if prompt.hasSuffix("WAIT") {
            onStreamDelta("已开始")
            let until = ContinuousClock.now.advanced(by: .seconds(12))
            while !unlocked && !handle.isCancelled && ContinuousClock.now < until {
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        let answer = prompt.hasSuffix("ASK") || prompt.hasSuffix("ASK WAIT") ? "请选择处理方式。\n[[ASK: 如何继续 | 不改原表 | 复制一份]]" : "完成"
        let kind: RunnerErrorKind = handle.isCancelled ? .cancelled : (prompt.hasSuffix("FAIL") ? .generic : .none)
        return RunnerResult(finalText: kind == .none ? answer : "", sessionId: nil, activities: [],
                            errorKind: kind, errorMessage: kind == .none ? nil : "合成失败", durationSeconds: 0.01)
    }
}

@Suite(.serialized)
@MainActor
struct ConversationWorkTests {
    private func wait(_ ready: () async -> Bool) async throws {
        let until = ContinuousClock.now.advanced(by: .seconds(15))
        while !(await ready()) {
            if ContinuousClock.now >= until { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(8))
        }
    }

    private func exercise(_ body: (OrchestratorStore, WorkQueueRunner, UUID, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cc-work-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = WorkQueueRunner()
        let store = OrchestratorStore(workspace: WorkspaceManager(rootOverride: root),
                                      runner: runner, skipAutomaticDiscovery: true)
        try await wait { !store.isLoadingData }
        store.agents = ["alpha", "beta"].map { id in
            var a = AgentConfig.defaultRoster()[0]
            a.id = id
            a.name = id == "alpha" ? "甲" : "乙"
            a.handle = id
            a.driver = .customCLI
            a.isEnabled = true
            return a
        }
        store.selectOrchestrator("alpha")
        store.selectPermissionMode(.safe)
        let room = store.createNewRoom(title: "合成", customMemberIds: ["alpha", "beta"])
        do {
            try await body(store, runner, room.id, root)
        } catch {
            await runner.release()
            _ = await store.prepareToQuit()
            throw error
        }
        await runner.release()
        #expect(await store.prepareToQuit().isEmpty)
    }

    private func drain(_ store: OrchestratorStore) async throws {
        try await wait { store.roomJobs.isEmpty && store.runningJobs.isEmpty }
    }

    @Test func removingOneOfThreeKeepsOrderContextAndDurableReceipt() async throws {
        try await exercise { store, runner, room, root in
            #expect(store.sendUserMessage("@alpha WAIT"))
            try await wait { await runner.calls.count == 1 }
            #expect(store.sendUserMessage("@beta 下一轮"))
            #expect(store.sendUserMessage("@alpha 整理误发的资料 NEVER_SENT"))
            #expect(store.sendUserMessage("最后一轮"))
            let waiting = store.queuedRequests(in: room)
            let original = store.workStatus(in: room)
            let removed = try #require(waiting.dropFirst().first)
            #expect(waiting.count == 3 && original.waiting == waiting.map(\.id))
            #expect(store.recoverableText(roomID: room, messageID: removed.id) == nil)
            #expect(!store.withdrawQueuedRequest(roomID: UUID(), messageID: removed.id))
            #expect(!store.withdrawQueuedRequest(roomID: room, messageID: store.currentRoom!.messages[0].id))
            #expect(store.withdrawQueuedRequest(roomID: room, messageID: removed.id))
            #expect(!store.withdrawQueuedRequest(roomID: room, messageID: removed.id))
            #expect(!store.stopRoomWork(roomID: room, expected: original))
            let status = store.workStatus(in: room)
            #expect(status.runningID == original.runningID && !status.isStopping)
            #expect(status.waiting == [waiting[0].id, waiting[2].id])
            #expect(store.recoverableText(roomID: room, messageID: removed.id) == removed.content)
            await runner.release()
            try await drain(store)
            let calls = await runner.calls
            #expect(calls.map(\.member) == ["alpha", "beta", "alpha"])
            #expect(calls.allSatisfy { !$0.prompt.contains("NEVER_SENT") })
            #expect(!store.workStatus(in: room).isActive)
            #expect(await store.finishSaving().isEmpty)
            let reloaded = try CrewRepository(root: root, readOnly: true).loadState()
            let saved = try #require(reloaded?.rooms.first(where: { $0.id == room })?.messages.first(where: { $0.id == removed.id }))
            #expect(saved.isError && saved.mayRecoverText && !saved.canIncludeInContext)
            #expect(saved.deliveries?.first?.phase == .unsent)
        }
    }

    @Test func stopOneTurnDoesNotConsumeQueuedRequestOrEscalateItsPermission() async throws {
        try await exercise { store, runner, room, _ in
            #expect(store.sendUserMessage("@alpha WAIT"))
            try await wait { await runner.calls.count == 1 }
            #expect(store.sendUserMessage("@beta 第二条 WAIT"))
            let pending = try #require(store.queuedRequests(in: room).first)
            let first = try #require(store.workStatus(in: room).runningID)
            store.selectPermissionMode(.auto)
            #expect(store.stopTurn(roomID: room, runningID: first))
            #expect(!store.stopTurn(roomID: room, runningID: first))
            #expect(store.workStatus(in: room).isStopping)
            try await wait { await runner.calls.count == 2 }
            #expect(!store.stopTurn(roomID: room, runningID: first))
            #expect(!store.withdrawQueuedRequest(roomID: room, messageID: pending.id))
            #expect(store.queuedRequests(in: room).isEmpty)
            #expect(store.workStatus(in: room).runningID != nil)
            #expect(await runner.calls.last?.mode == .safe)
            await runner.release()
            try await drain(store)
            let users = store.currentRoom!.messages.filter { $0.senderType == .user }
            #expect(users[0].deliveries?.first?.phase == .stopped)
            #expect(users[0].mayRecoverText && !users[1].mayRecoverText)
            #expect(users[1].hasSuccessfulDelivery)
        }
    }

    @Test func roomSwitchAndDrainingTwoGlobalSlotsCannotWithdrawFromWrongRoom() async throws {
        try await exercise { store, runner, first, _ in
            store.sendUserMessage("甲 WAIT")
            let second = store.createNewRoom(customMemberIds: ["alpha"]).id
            store.sendUserMessage("乙 WAIT")
            try await wait { await runner.calls.count == 2 }
            let third = store.createNewRoom(customMemberIds: ["beta"]).id
            store.sendUserMessage("@beta 不发出")
            let item = try #require(store.queuedRequests(in: third).first)
            #expect(store.workStatus(in: third).runningID == nil && store.isRoomBusy(third))
            store.selectRoom(first)
            #expect(!store.withdrawQueuedRequest(roomID: third, messageID: item.id))
            #expect(store.queuedRequests(in: third).isEmpty)
            store.selectRoom(third)
            #expect(store.withdrawQueuedRequest(roomID: third, messageID: item.id))
            #expect(!store.isRoomBusy(third) && store.isRoomBusy(first) && store.isRoomBusy(second))
            store.selectRoom(second)
            #expect(store.recoverableText(roomID: third, messageID: item.id) == nil)
            await runner.release()
            try await drain(store)
            #expect(await runner.calls.count == 2)
        }
    }

    @Test func failedFreshRequestRestoresPreviousQuestionAndDisablesWatchdog() async throws {
        try await exercise { store, runner, _, _ in
            #expect(store.sendUserMessage("ASK"))
            try await drain(store)
            let before = try #require(store.currentRoom?.openDecisions.first)
            #expect(store.sendUserMessage("FAIL"))
            try await drain(store)
            #expect(store.currentRoom?.openDecisionIDs == [before.id])
            #expect(store.sendUserMessage("换个主题"))
            try await drain(store)
            #expect(store.currentRoom?.openDecisionIDs.isEmpty == true)
            #expect(await runner.calls.count == 3)
        }
    }

    @Test func withdrawingProvisionalPlanAndReminderClearsTheirOwnSideEffects() async throws {
        try await exercise { store, runner, room, _ in
            store.sendUserMessage("WAIT")
            try await wait { await runner.calls.count == 1 }
            store.sendUserMessage("1. @alpha 整理资料\n2. @beta 制作表格")
            #expect(store.currentRoom?.todos?.count == 2)
            let plan = try #require(store.queuedRequests(in: room).first)
            #expect(store.withdrawQueuedRequest(roomID: room, messageID: plan.id))
            #expect(store.currentRoom?.todos == nil)
            store.sendUserMessage("@alpha 汇总材料，@beta 每隔1小时定时巡检")
            let reminder = try #require(store.queuedRequests(in: room).first)
            #expect(store.pendingWatchdogProposal != nil)
            #expect(store.withdrawQueuedRequest(roomID: room, messageID: reminder.id))
            #expect(store.pendingWatchdogProposal == nil && store.currentRoom?.watchdog == nil)
            await runner.release()
            try await drain(store)
            #expect(await runner.calls.count == 1)
        }
    }
}

extension ConversationWorkTests {
    @Test func messagesQueuedBeforeAnAskCannotCloseAnUnseenCard() async throws {
        try await exercise { store,runner,room,root in
            #expect(store.sendUserMessage("@alpha ASK WAIT"))
            try await wait { await runner.calls.count == 1 }
            #expect(store.sendUserMessage("@beta ASK"))
            #expect(store.sendUserMessage("@alpha 追加问题"))
            await runner.release()
            try await drain(store)
            let pending = try #require(store.currentRoom?.openDecisions)
            #expect(pending.compactMap(\.agentId) == ["alpha", "beta"])
            #expect(await store.finishSaving().isEmpty)
            let state = try CrewRepository(root: root, readOnly: true).loadState()
            let restored = try #require(state?.rooms.first(where: { $0.id == room }))
            #expect(restored.openDecisions.count == 2)
            if let first = pending.first {
                store.dismissDecision(roomID: room, replyID: first.id)
                #expect(store.currentRoom?.openDecisions.map(\.id) == [pending.last!.id])
            }
            #expect(store.sendUserMessage("另一个主题"))
            try await drain(store)
            #expect(store.currentRoom?.openDecisions.isEmpty == true)
        }
    }

    @Test func stoppingAllDropsUnconfirmedProposalsOnlyForCancelledQueuedMessages() async throws {
        try await exercise { store, runner, room, _ in
            #expect(store.sendUserMessage("@alpha WAIT"))
            try await wait { await runner.calls.count == 1 }
            #expect(store.sendUserMessage("@alpha 汇总材料，@beta 每隔1小时定时巡检"))
            #expect(store.watchdogProposals[room] != nil)
            #expect(store.stopRoomWork(roomID: room, expected: store.workStatus(in: room)))
            try await drain(store)
            #expect(store.watchdogProposals[room] == nil)
            #expect(await runner.calls.count == 1)
        }
    }
}

extension ConversationWorkTests {
    @Test func importingPreventsAccidentallySendingBeforeResultButNotOtherRooms() async throws {
        try await exercise { store,runner,room,root in
            let file = root.appendingPathComponent("合成参考.txt")
            try Data("abc".utf8).write(to: file)
            store.attachFiles([file, root.appendingPathComponent("丢失.txt")])
            #expect(store.isRoomBusy(room))
            #expect(!store.sendUserMessage("@alpha 需要附件"))
            let second = store.createNewRoom(title: "other", customMemberIds: ["alpha", "beta"])
            #expect(store.sendUserMessage("@alpha 另一个任务"))
            try await drain(store)
            #expect(!store.isRoomBusy(room) && !store.isRoomBusy(second.id))
            store.selectRoom(room)
            #expect(store.currentRoom?.messages.flatMap(\.fileCards).map(\.fileName) == ["合成参考.txt"])
            #expect(store.currentRoom?.messages.contains(where: { $0.isError && $0.content.contains("丢失.txt") }) == true)
            #expect(store.sendUserMessage("核对成功的附件"))
            try await drain(store)
            #expect(await runner.calls.count == 2)
        }
    }

    @Test func fileDropDoesNotImportAnEntireFolderOrALink() async throws {
        try await exercise { store,_,_,root in
            let folder = root.appendingPathComponent("文件夹", isDirectory: true)
            let link = root.appendingPathComponent("引用.txt")
            let original = folder.appendingPathComponent("original.txt")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("abc".utf8).write(to: original)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
            store.attachFiles([folder,link,original])
            try await drain(store)
            let results = try #require(store.currentRoom?.messages)
            #expect(results.flatMap(\.fileCards).map(\.fileName) == ["original.txt"])
            #expect(results.contains(where: { $0.isError && $0.content.contains("引用.txt") && $0.content.contains("文件夹") }))
        }
    }
}

extension ConversationWorkTests {
    @Test func renameIsLocalDurableAndNeverReplacedByLateAutoNaming() async throws {
        try await exercise { store,runner,room,root in
            let source = try #require(store.currentRoom)
            #expect(store.sendUserMessage("@alpha 原来的问题 WAIT"))
            try await wait { await runner.calls.count == 1 }
            for invalid in ["   ", "标题\n内容", "\u{200B}", "一\u{0000}二", String(repeating:"新",count:81)] {
                #expect(!store.renameRoom(room, from:source.title, to:invalid))
            }
            #expect(store.renameRoom(room,from:source.title,to:"  新任务  "))
            #expect(!store.renameRoom(room,from:source.title,to:"陈旧标题"))
            await runner.release()
            try await drain(store)
            #expect(store.currentRoom?.title == "新任务")
            let b = store.createNewRoom(title:"其他")
            #expect(store.renameRoom(room,from:"新任务",to:"\n  研发👩🏽‍💻 / 第 1 组 \n"))
            #expect(store.currentRoom?.id == b.id)
            #expect(await store.finishSaving().isEmpty)
            let state = try CrewRepository(root: root,readOnly:true).loadState()
            let restored = try #require(state?.rooms.first(where: { $0.id == room }))
            #expect(restored.title == "研发👩🏽‍💻 / 第 1 组")
            #expect(restored.folderName == source.folderName && restored.memberIds == source.memberIds)
            #expect(restored.messages.last?.senderType == .agent && restored.hasAutoTitled == true)
            store.deleteRoom(restored)
            #expect(!store.renameRoom(room,from:restored.title,to:"幽灵任务"))
            store.selectRoom(room)
            #expect(store.currentRoom?.id == b.id)
        }
    }

    @Test func workSummaryCountsRequestsAndImportsAcrossRoomsButNotIndexing() async throws {
        try await exercise { store,runner,room,_ in
            #expect(store.workAtQuit.isEmpty)
            #expect(store.sendUserMessage("WAIT"))
            try await wait { await runner.calls.count == 1 }
            #expect(store.sendUserMessage("@alpha 后续步骤"))
            #expect(store.sendUserMessage("@beta 复核最新内容"))
            let b=store.createNewRoom(title:"other")
            let batch=try #require(store.beginAttachmentBatch(in:b.id,count:2))
            #expect(store.workAtQuit == QuitWorkSummary(running:1,queued:2,imports:1,undos:0))
            store.resolveAttachments([],for:batch)
            store.resolveAttachments([],for:batch)
            try await wait { !store.hasPendingAttachments(in:b.id) }
            #expect(store.currentRoom?.messages.filter(\.isError).count == 1)
            store.selectRoom(room)
            store.stopCurrentRoomRuns()
            try await drain(store)
            #expect(store.workAtQuit.isEmpty)
        }
    }
}
