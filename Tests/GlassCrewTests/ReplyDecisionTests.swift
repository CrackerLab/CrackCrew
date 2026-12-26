import Foundation
import Testing
@testable import GlassCrewCore

struct ReplyDecisionTests {
    @Test func completionBudgetNeverTruncatesRouting() {
        let long = String(repeating:"汉",count:24_000)
        for suffix in ["", "abc", "中文", "长"+String(repeating:"字",count:63)] {
            let text = long + " ＠" + suffix
            #expect(MessageSyntax.completionQuery(in:text, maximumCandidateLength:64)==suffix)
        }
        let alias = String(repeating:"a",count:192)
        #expect(MessageSyntax.completionQuery(in:"@"+alias,maximumCandidateLength:64)==nil)
        #expect(MessageSyntax.completionQuery(in:"@"+alias,maximumCandidateLength:192)==alias)
        #expect(MessageSyntax.completionQuery(in:"@"+alias)==alias)
        var agent=makeTeam()[0]
        agent.handle=alias
        #expect(MessageSyntax.route("@"+alias+" 继续",candidates:[agent],broadcast:[agent]).agents.map(\.id)==[agent.id])
        for noQuery in [long, long + " @all", "a@abc", "`@abc", "> @xyz", "```\n@abc"] {
            #expect(MessageSyntax.completionQuery(in:noQuery,maximumCandidateLength:64)==nil)
        }
    }

    @Test func naturalReviewTailAndList() throws {
        let answer = "结果已核对。\n本轮只读，未生成新表。请 Tester 拍板：下轮允许我写入任务目录，还是直接交给 @alpha 合并。"
        let d = try #require(ReplyDecision.infer(from: answer))
        #expect(!d.isStructured)
        #expect(d.options == ["下轮允许我写入任务目录", "直接交给 @alpha 合并"])
        let list = try #require(ReplyDecision.infer(from: "已核对。\r\n### **需要你拍板**\r\nA. 汇总表格\r\nB. 补齐日期\r\nC. 等待补充"))
        #expect(list.options == ["汇总表格", "补齐日期", "等待补充"])
        #expect(ReplyDecision.infer(from: "请确认是否允许本轮写入任务目录？")?.options.count == 2)
        #expect(ReplyDecision.infer(from: "请你选择：交给小甲，还是交给小乙？")?.options == ["交给小甲","交给小乙"])
    }

    @Test func trailingABPromptKeepsRealAlternativesAndPermissionMeaning() throws {
        for prompt in ["如果需要，请回复 A 或 B。","请回复 A/B","请直接回复：A 或者 B 即可。","Which should I do next, A or B?"] {
            if !prompt.hasPrefix("如果需要") {
                let plain = try #require(ReplyDecision.infer(from:prompt))
                #expect(plain.options == ["A","B"] && !plain.isStructured)
                #expect(plain.optionLabel(at: 0) == "A" && plain.optionLabel(at: 1) == "B")
            }
            let answer = "已核对 36 项，2 项需补日期。"
            let reply = answer + "\r\n**A.** 允许写入任务目录。另存副本\r\nB：保持只读\r\n\r\n" + prompt
            let parsed = ControlProtocolParser.parseTrailingControls(from:reply,todoItemID:nil)
            let decision = try #require(parsed.decision)
            #expect(decision.options == ["允许写入任务目录。另存副本","保持只读"])
            #expect(decision.optionLabel(at: 0) == "A. 允许写入任务目录。另存副本")
            #expect(decision.optionLabel(at: 1) == "B. 保持只读")
            #expect(decision.requiresWriteConsent(for:0) && decision.declinesWrite(for:1))
            #expect(parsed.relayDirective == nil && !parsed.explicitlyCompleted)
            var message = ChatMessage(senderType:.agent,senderName:"送审",content:parsed.cleanedText)
            message.decision = decision
            #expect(message.answerBody == answer)
            #expect(message.content.contains("另存副本"))
        }
    }

    @Test func trailingABPromptDoesNotHideOtherOptionsOrTurnExamplesIntoCards() {
        let prompt="请回复 A 或 B。"
        let english="Which should I do next, A or B?"
        for text in ["可选方案：\nA：请甲处理\nB：请乙处理","如果你同意，我会请回复人核对 A 或 B。",
                     "示例：\n"+prompt, "Example:\n"+english, "> "+english, "`"+prompt+"`",
                     "```\n"+prompt+"\n```","请回复 A 或 B 或 C。","请回复 A 或 B，然后继续。",
                     "A. 排版\nB. 交接\nC. 停止\n"+prompt,"A. 继续\n"+prompt,"B. 甲\nA. 乙\n"+prompt,
                     "1. 继续\n2. 暂停\n"+prompt, "A. 继续\nB. 继续\n"+prompt,
                     "示例：\nA. 继续\nB. 暂停\n"+prompt] {
            #expect(ReplyDecision.infer(from:text)==nil,"\(text)")
        }
    }

    @Test func ordinaryAnswersOrExamplesCannotRequestApproval() {
        let request = "请你拍板：继续追加，还是停止？"
        for reply in ["审批流程中还是经常需要你拍板。", "请确认表格中的日期。", "是否填写原内容？", "你可以自行选择。",
                      "例如：" + request, "“" + request + "”", "> " + request, "    " + request,
                      "`" + request + "`", "~~~\n" + request, "```\n" + request + "\n```",
                      "请你拍板：方案 A，还是方案 A？", request + "\n接下来我会继续。", "请选择：\n1. 只有一个",
                      "```\n[[ASK: 你选择什么 | 甲 | 乙]]\n```", "> [[ASK: 你选择什么 | 甲 | 乙]]",
                      "文本中 [[ASK: 你选择什么 | 甲 | 乙]]", "    [[ASK: 你选择什么 | 甲 | 乙]]",
                      "[[ASK: 无效 | 一 | 一]]", "[[ASK: 无效 | 一 | ]]","[[ASK: 题 | 一 | 二 | 三 | 四 | 五 | 六]]",
                      "[[ASK: 题 | 一 | " + String(repeating: "多", count: 121) + "]]"] {
            let parsed = ControlProtocolParser.parseTrailingControls(from: reply, todoItemID: nil)
            #expect(parsed.decision == nil, "misidentified: \(reply)")
        }
    }

    @Test func pendingDecisionSuppressesActionsAndHasPlainHistory() throws {
        let todo = UUID()
        let ask = "[[ASK：接下来怎么做？｜委托 @beta 整理｜仅列清单]]"
        let next = "[[NEXT: @beta | 不应立即派发]]"
        let done = "[[TODO-DONE: \(todo.uuidString)]]"
        for lines in [[ask,next,done], [done,ask,next], [next,done,ask], [done,next,ask]] {
            let text = (["核对已完成。"] + lines).joined(separator: "\n\n")
            let parsed = ControlProtocolParser.parseTrailingControls(from: text, todoItemID: todo)
            let d = try #require(parsed.decision)
            #expect(parsed.relayDirective == nil && !parsed.explicitlyCompleted)
            #expect(parsed.cleanedText.contains("委托 @beta 整理") && !parsed.cleanedText.contains("[["))
            var msg = ChatMessage(senderType:.agent, senderName:"甲",content:parsed.cleanedText)
            msg.decision = d
            #expect(msg.answerBody == "核对已完成。")
            let copy = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(msg))
            #expect(copy == msg)
        }
        let natural = ControlProtocolParser.parseTrailingControls(from: "请你拍板：你来修改，还是由我修改？\n" + next, todoItemID: nil)
        #expect(natural.decision != nil && natural.relayDirective == nil)
    }

    @Test func completionFastPathStillHonoursMarkdownAndUnicode() {
        for (text,q) in [("＠", ""),("abc @One_2-A","one_2-a"),("请@小乙","小乙"),("请＠beta","beta"),("```\n@x\n```\n@a","a")] {
            #expect(MessageSyntax.completionQuery(in:text) == q)
        }
        for text in ["`@beta", "> @beta", "```\n@beta","@all","alpha@beta","@beta 后续","@beta，","@beta\n",String(repeating:"@x 文档。",count:2000)] {
            #expect(MessageSyntax.completionQuery(in:text) == nil)
        }
    }

    @MainActor @Test func reviewRoutesToTheReviewer() {
        let team = makeTeam()
        for (input,id) in [("@beta 请审核 @alpha 的示例表格，按两种方案列出待确认事项。","beta"),
                           ("＠beta审核@alpha 的结果","beta"), ("@beta 审核 @alpha 的修改，不要写入","beta"),
                           ("把 @alpha 的表交给 @beta 复核","beta"), ("@alpha 的分析，请 @beta 审查","beta"),
                           ("@beta 请审核 @alpha 刚生成的文档，给出修改建议","beta"),
                           ("请 @beta 检查 @alpha 更新过的表，暂不写入","beta"),
                           ("@beta review @alpha and do not edit the spreadsheet","beta"),
                           ("@alpha 审核 @beta 后直接修改文档",""),
                           ("@alpha 审核 @beta 刚生成的文档，给出修改建议并修改原表",""), ("@alpha 审核并合并 @beta 的表",""),
                           ("1. @alpha 核实表格\n2. @beta 审核","")] {
            let route = MessageSyntax.route(input, candidates:team, broadcast:team)
            let review = WatchdogService.detectExplicitReview(in: input, mentionedAgents:route.agents, allAgents:team, recentMessages:[])
            #expect((review?.supervisor.id ?? "") == id, "\(input)")
            if !id.isEmpty { #expect(review?.target?.id == "alpha") }
        }
    }

    @Test func permissionSuggestionsCannotMassAddress() throws {
        let d = try #require(ReplyDecision.structured("[[ASK: 如何处理？ | 交给 @alpha 归档 | @all | @beta 和 @alpha | 交给 @disabled ]]"))
        let team = makeTeam()
        #expect(d.suggestedRecipient(for: 0, in: team) == "alpha")
        for i in 1...4 { #expect(d.suggestedRecipient(for: i, in: team) == nil) }
    }
}

private func makeTeam() -> [AgentConfig] {
    ["alpha","beta"].map { name in
        var a = AgentConfig.defaultRoster()[0]
        a.id = name
        a.name = name
        a.handle = name
        a.driver = .customCLI
        a.isEnabled = true
        a.customJSONEvents = true
        return a
    }
}

private actor DecisionRunner: AgentTurnRunning {
    struct Call: Sendable {
        let id: String
        let prompt: String
        let readOnly: Bool
        let permission: ExecutionPermissionMode
    }
    private(set) var calls: [Call] = []
    let first: String
    let error: RunnerErrorKind
    var nextError: RunnerErrorKind = .none
    private var followUp = "已完成。\n[[NEXT: @beta | 本轮不应再次接力]]"
    func setFollowUp(_ text: String) { followUp = text }
    func failNext(_ why: RunnerErrorKind) { nextError = why }
    init(_ answer:String, _ error:RunnerErrorKind = .none) { first=answer;self.error=error }

    func run(agent: AgentConfig, prompt: String, workingDirectory: URL, sessionId: String?, readOnly: Bool,
             permissionMode: ExecutionPermissionMode, handle: ActiveRunHandle,
             onStreamDelta: @escaping @Sendable (String) -> Void, onActivity: @escaping @Sendable (String) -> Void,
             onProgress: @escaping @Sendable (ReplyProgressEvent) -> Void, onUsageUpdate: @escaping @Sendable (TokenUsageSnapshot) -> Void) async -> RunnerResult {
        calls.append(.init(id:agent.id,prompt:prompt,readOnly:readOnly,permission:permissionMode))
        onProgress(.step(ToolActivity(label:"请你拍板：假选项，还是假请求？")))
        let answer = calls.count == 1 ? first : followUp
        onStreamDelta(answer)
        let failure = calls.count == 1 ? error : nextError
        nextError = .none
        return RunnerResult(finalText:answer,sessionId:nil,activities:[],errorKind:failure,errorMessage:nil,durationSeconds:0.03)
    }
}

// Each scenario starts a store on the main actor and uses the shared workspace workers.
// Serialize scenarios in this suite but retain concurrency within each scenario.
@Suite(.serialized)
@MainActor
struct DecisionFlowTests {
    private struct WaitTimedOut: Error {
        let file: String
        let line: Int
    }

    private func wait(file: String = #fileID, line: Int = #line, _ ready: () -> Bool) async throws {
        let until = ContinuousClock.now + .seconds(12)
        while !ready() {
            guard ContinuousClock.now < until else { throw WaitTimedOut(file: file, line: line) }
            try await Task.sleep(for:.milliseconds(10))
        }
    }

    private func run(_ reply: String, error: RunnerErrorKind = .none, _ action:(OrchestratorStore,DecisionRunner,URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("decision-\(UUID())")
        defer { try? FileManager.default.removeItem(at:root) }
        let runner = DecisionRunner(reply,error)
        let store = OrchestratorStore(workspace:WorkspaceManager(rootOverride:root),runner:runner,skipAutomaticDiscovery:true)
        try await wait { !store.isLoadingData }
        store.agents = makeTeam()
        store.selectPermissionMode(.auto)
        store.selectOrchestrator("alpha")
        store.createNewRoom(customMemberIds:["alpha","beta"])
        #expect(store.sendUserMessage("@beta 请审核 @alpha 的表格"))
        try await wait { !store.anyAgentBusyInCurrentRoom }
        do {try await action(store,runner,root)}
        catch { await store.prepareToQuit(); throw error }
        #expect(await store.prepareToQuit().isEmpty)
    }

    private func installOldCodex(in store: OrchestratorStore, pinned: Bool = true) {
        var member = store.agents[0]
        member.driver = .codexCLI
        member.binaryPath = pinned ? "/synthetic/old" : ""
        member.modelId = ""
        store.agents[0] = member
        store.selectOrchestrator(member.id)
        var installs = [CodexInventory.Installation(path: "/synthetic/old", version: .init(0,174,0))]
        if pinned { installs.append(.init(path: "/synthetic/new", version: .init(0,177,1))) }
        let choices = [ModelOption(id:"gpt-6.3-astra",displayName:"Astra"),
                       ModelOption(id:"gpt-6.2-sol",displayName:"Sol")]
        store.modelCatalogs[.codexCLI] = DriverModelCatalog(
            options: choices, defaultModelId: "gpt-6.3-astra",
            codexInventory: CodexInventory(installations: installs, defaultModel:"gpt-6.3-astra", customProvider:false))
    }

    @Test func codexGateKeepsUnsentMessagesOutOfQueueAndRespectsReviewRecipient() async throws {
        try await run("已核对。") { store,runner,_ in
            installOldCodex(in: store)
            let room = try #require(store.currentRoom)
            let options = store.modelOptions(for:.codexCLI)
            #expect(store.modelMenuLabel(options[0],for:store.agents[0]).contains("0.177.1"))
            #expect(store.modelMenuLabel(options[1],for:store.agents[0]) == "Sol")
            for text in ["补充说明", "@alpha 继续整理", "@all 分别核对", "@beta @alpha 分别整理"] {
                #expect(!store.sendUserMessage(text))
                #expect(store.currentRoom?.messages.map(\.id) == room.messages.map(\.id))
                #expect(store.blockedCodexMember?.id == "alpha")
                #expect(!store.anyAgentBusyInCurrentRoom)
            }
            #expect(await runner.calls.count == 1)
            store.dismissCodexWarning()
            #expect(store.blockedCodexMember == nil)
            #expect(store.sendUserMessage("@beta 请审核 @alpha 的表格"))
            try await wait { !store.anyAgentBusyInCurrentRoom }
            #expect(await runner.calls.map(\.id) == ["beta","beta"])
            #expect(store.blockedCodexMember == nil)
        }
    }

    @Test func codexGatePreservesOpenCardAndOnlyManualRetryDispatches() async throws {
        try await run("[[ASK: 下一步如何整理？ | 整理成表格 | 保留原文]]") { store,runner,_ in
            installOldCodex(in: store)
            let room = try #require(store.currentRoom)
            let original = try #require(room.messages.last)
            let card = try #require(original.decision)
            @MainActor func submit() -> Bool {
                store.answerDecision(roomID:room.id,replyID:original.id,expected:card,recipient:store.agents[0],
                                     choice:0,note:"只整理一份",allowWorkspaceWrite:false)
            }
            #expect(!submit())
            #expect(store.currentRoom?.openDecisionIDs == [original.id])
            #expect(store.currentRoom?.messages.count == room.messages.count)
            let blocked = try #require(store.blockedCodexMember)
            store.useAutomaticCodex(for:blocked)
            #expect(store.blockedCodexMember == nil && store.agents[0].binaryPath.isEmpty)
            #expect(store.agents[0].modelId == "")
            #expect(await runner.calls.count == 1)
            #expect(submit())
            #expect(!submit())
            try await wait { !store.anyAgentBusyInCurrentRoom }
            #expect(await runner.calls.map(\.id) == ["beta","alpha"])
            #expect(await runner.calls.last?.permission == .safe)
            #expect(store.currentRoom?.openDecisionIDs.isEmpty == true)
        }
    }

    @Test func codexGateCanRecoverByChoosingAvailableModel() async throws {
        try await run("已核对。") { store,runner,_ in
            installOldCodex(in: store, pinned: false)
            await runner.setFollowUp("已完成。")
            #expect(!store.sendUserMessage("继续整理"))
            let blocked = try #require(store.blockedCodexMember)
            let status = try #require(store.codexReadiness(for:blocked))
            #expect(status.alternatives == ["gpt-6.2-sol"] && !status.canUseAutomatic)
            store.switchAgentModel(agentId:blocked.id,to:status.alternatives[0])
            #expect(store.blockedCodexMember == nil)
            #expect(await runner.calls.count == 1)
            #expect(store.sendUserMessage("继续整理"))
            try await wait { !store.anyAgentBusyInCurrentRoom }
            let deliveries = await runner.calls.map(\.id)
            #expect(deliveries == ["beta","alpha"])
            #expect(store.agents[1].driver == .customCLI && store.agents[0].modelId == "gpt-6.2-sol")
        }
    }

    @Test func reviewToSingleRecipientAndNoDuplicateDispatch() async throws {
        let first = String(repeating:"核对数据。",count:450) + "TAIL-716。\n请你拍板：下一轮由我写入目录，还是交给 @alpha 汇总？\n[[NEXT: @alpha | 不应启动]]"
        try await run(first) { store,runner,_ in
            let room = try #require(store.currentRoom)
            let original = try #require(room.messages.last)
            let d = try #require(original.decision)
            let calls = await runner.calls
            #expect(calls.map(\.id) == ["beta"])
            #expect(calls.first?.readOnly == true && calls.first?.prompt.contains("[[ASK:") == true)
            #expect(room.openDecisionIDs == [original.id])
            let target = store.agents[0]
            let send: @MainActor () -> Bool = {
                store.answerDecision(roomID:room.id,replyID:original.id,expected:d,recipient:target,
                                     choice:1,note:"补充条件：@all @beta 不代表再派发",allowWorkspaceWrite:false)
            }
            #expect(send())
            #expect(!send())
            try await wait { !store.anyAgentBusyInCurrentRoom }
            #expect(!send())
            let finished = await runner.calls
            #expect(finished.map(\.id) == ["beta","alpha"])
            #expect(finished.last?.permission == .safe)
            let single = try #require(finished.last?.prompt)
            #expect(single.contains("TAIL-716"))
            #expect(single.contains("本轮只读") && single.contains("单独处理"))
            #expect(!single.contains("直接完成读改与落盘") && !single.contains("[[NEXT:"))
            #expect(single.components(separatedBy: "核对数据。").count == 451)
            #expect(store.permissionMode == .auto && store.currentRoom?.openDecisionIDs.isEmpty == true)
            let selection = try #require(store.currentRoom?.messages.last { $0.senderType == .user })
            #expect(selection.decisionReplyTo == original.id && selection.hasSuccessfulDelivery)
            #expect(selection.deliveries?.count == 1 && selection.deliveries?.first?.agentID == "alpha")
        }
    }

    @Test func replyingToABLabelsCannotOverrideWriteRefusal() async throws {
        try await run("已完成初审。\nA. 允许写入任务目录\nB. 仅保留只读报告\n请回复 A 或 B。") { store,runner,_ in
            let room = try #require(store.currentRoom)
            let original = try #require(room.messages.last)
            let card = try #require(original.decision)
            let agent = store.agents[1]
            @MainActor func submit(_ choice:Int, _ write:Bool) -> Bool {
                store.answerDecision(roomID:room.id,replyID:original.id,expected:card,recipient:agent,
                                     choice:choice,note:"",allowWorkspaceWrite:write)
            }
            #expect(!submit(0,false))
            #expect(!submit(1,true))
            #expect(submit(1,false))
            try await wait { !store.anyAgentBusyInCurrentRoom }
            let calls=await runner.calls
            #expect(calls.count == 2 && calls.last?.permission == .safe)
            let answer=try #require(store.currentRoom?.messages.last(where:{$0.senderType == .user}))
            #expect(answer.content.contains("B. 仅保留只读报告"))
            #expect(store.permissionMode == .auto)
        }
    }

    @Test func permissionIsSeparateAndCapped() async throws {
        try await run("[[ASK: 是否允许写入新表？ | 同意写入 | 暂缓]]") { store,runner,_ in
            let room = try #require(store.currentRoom)
            let original = try #require(room.messages.last)
            let decision = try #require(original.decision)
            let agent = store.agents[0]
            @MainActor func send(_ note:String, _ selected:Int?,_ write:Bool) -> Bool {
                store.answerDecision(roomID:room.id,replyID:original.id,expected:decision,recipient:agent,
                                     choice:selected,note:note,allowWorkspaceWrite:write)
            }
            store.selectPermissionMode(.safe)
            #expect(!send("",0,true))
            #expect(!send("",-1,false))
            #expect(!send("",nil,false))
            #expect(!send(String(repeating:"x",count:2001),nil,false))
            store.selectPermissionMode(.turbo)
            #expect(send("按原表另存一份",nil,true))
            try await wait { !store.anyAgentBusyInCurrentRoom }
            let calls = await runner.calls
            #expect(calls.count == 2 && calls.last?.permission == .auto)
            #expect(store.permissionMode == .turbo)
        }
    }

    @Test func crossRoomDisabledStaleAndManualResponsesAreRefused() async throws {
        try await run("[[ASK: 如何处理？ | 甲 | 乙]]") { store,_,_ in
            let room = try #require(store.currentRoom)
            let original = try #require(room.messages.last)
            let d = try #require(original.decision)
            let target = store.agents[0]
            let send: @MainActor () -> Bool = {store.answerDecision(roomID:room.id,replyID:original.id,expected:d,recipient:target,choice:0,note:"",allowWorkspaceWrite:false)}
            store.createNewRoom(customMemberIds:["alpha","beta"])
            #expect(!send())
            store.selectRoom(room.id)
            store.agents[0].isEnabled = false
            #expect(!send())
            store.agents[0] = target
            store.sendUserMessage("@alpha 我有另一个任务")
            try await wait { !store.anyAgentBusyInCurrentRoom }
            #expect(!send())
        }
    }

    @Test func stoppedOrFailedAndProgressOnlyNeverYieldACard() async throws {
        for kind:RunnerErrorKind in [.cancelled,.generic] {
            try await run("[[ASK: 是否继续？ | 是 | 否]]",error:kind) { store,_,_ in
                #expect(store.currentRoom?.messages.last?.decision == nil)
                #expect(store.currentRoom?.openDecisionIDs.isEmpty == true)
            }
        }
        try await run("已完成。") { store,_,_ in
            #expect(store.currentRoom?.messages.last?.decision == nil)
        }
    }
}

extension ReplyDecisionTests {
    @Test func noRepetitionInActiveCardAndNoLossInHistory() throws {
        let content = "未写入任何示例文件。请 Tester 拍板：下一轮允许写入 `summary.md`，还是把意见交给 @alpha 合并？"
        let decision = try #require(ReplyDecision.infer(from: content))
        var reply = ChatMessage(senderType: .agent, senderName: "乙", content: content)
        reply.decision = decision
        #expect(reply.answerBody == "未写入任何示例文件。")
        #expect(reply.content == content)
        #expect(decision.requiresWriteConsent(for: 0))
        #expect(!decision.requiresWriteConsent(for: 1))
        #expect(!decision.requiresWriteConsent(for: 99))
        #expect(ReplyDecision.infer(from: "下面是示例：\n请你拍板：一，还是二？") == nil)
        #expect(ReplyDecision.infer(from: "示例：\n请选择：\n1. 一\n2. 二") == nil)
        let list = "等待人工确认。\n需要你拍板：\n1. 复核数据\n2. 继续排版"
        reply.content = list
        let listDecision = try #require(ReplyDecision.infer(from: list))
        reply.decision = listDecision
        #expect(reply.answerBody == "等待人工确认。")
    }

    @Test func controlsAreHiddenWhileStreamingAndRecoveryStaysLossless() {
        let prefix = "这一段才是给用户的正文。"
        let marker = "[[ASK: 请选择 | 先合并 | 先汇总]]"
        var m = ChatMessage(senderType: .agent, senderName: "乙", content: prefix, isStreaming: true)
        for length in 1...marker.count {
            m.content = prefix + "\n" + marker.prefix(length)
            #expect(m.displayDraft.content == prefix)
            #expect(m.content == prefix + "\n" + marker.prefix(length))
        }
        m.content = prefix + "\n[[NEXT: @alpha | 稍后执行]]\n[[ASK: 选择方案 | 甲 | 乙]]"
        #expect(m.displayDraft.content == prefix)
        m.content = prefix + "\n[参考链接](https://example.invalid)"
        #expect(m.displayDraft.content == m.content)
        m.isStreaming = false
        m.content = marker
        #expect(m.displayDraft.content == marker)
    }

    @Test func excerptKeepsBothEndsOfLongChineseAndEmojiReviews() {
        let head = "开头"
        let tail = "最后一行请交给本机甲。"
        let full = head + String(repeating:"👩🏽‍💻e\u{301}这是一段复核内容。",count:2000) + tail
        let result = ReplyDecision.excerpt(full)
        #expect(result.utf8.count < 33_000)
        #expect(result.hasPrefix(head) && result.hasSuffix(tail))
        #expect(!result.contains("\u{FFFD}"))
        #expect(result.contains("中段已省略"))
    }

    @Test func multipleReviewersAreIndependentAndNewerTasksSupersedeOldRequests() throws {
        let question = try #require(ReplyDecision.structured("[[ASK: 怎么做？ | 甲 | 乙]]"))
        let user = ChatMessage(senderType:.user,senderName:"我",content:"请复核")
        let first = ChatMessage(senderType:.agent,agentId:"alpha",senderName:"甲",content:"提问",sourceUserMessageID:user.id,decision:question)
        let second = ChatMessage(senderType:.agent,agentId:"beta",senderName:"乙",content:"提问",sourceUserMessageID:user.id,decision:question)
        var room = TaskRoom(title:"会签",folderName:"review",memberIds:["alpha","beta"])
        room.messages=[user,first,second]
        #expect(room.openDecisionIDs == [first.id,second.id])
        var answer = ChatMessage(senderType:.user,senderName:"我",content:"同意第一项",decisionReplyTo:first.id)
        room.messages.append(answer)
        #expect(room.openDecisionIDs == [second.id])
        answer.isError = true
        room.messages[3] = answer
        #expect(room.openDecisionIDs == [first.id,second.id])
        room.messages.append(ChatMessage(senderType:.user,senderName:"我",content:"请立即处理另一件事"))
        var late = first
        late.id = UUID()
        room.messages.append(late)
        #expect(room.openDecisionIDs.isEmpty)
    }
}

extension DecisionFlowTests {
    @Test func pendingWatchdogIsQuietAndDismissalIsLocalAndDurable() async throws {
        try await run("只读复核完成。\n[[ASK: 选择下一步 | 继续核对 | 暂缓]]") { store,runner,root in
            let room = try #require(store.currentRoom)
            let original = try #require(room.messages.last)
            let d = try #require(original.decision)
            let idx = try #require(store.currentRoomIndex)
            store.rooms[idx].watchdog = WatchdogConfig(isEnabled:true,targetAgentId:"alpha",supervisorAgentId:"beta",localFirst:false)
            await store.performWatchdogInspection(roomId:room.id)
            await store.performWatchdogInspection(roomId:room.id,forceModelReview:true)
            #expect(await runner.calls.count == 1)
            #expect(store.currentRoom?.watchdog?.restartsUsed == 0)
            store.rooms[idx].watchdog=nil
            store.dismissDecision(roomID:UUID(),replyID:original.id)
            #expect(store.currentRoom?.openDecisionIDs == [original.id])
            store.dismissDecision(roomID:room.id,replyID:original.id)
            #expect(store.currentRoom?.openDecisionIDs.isEmpty == true)
            let answer = store.answerDecision(roomID:room.id,replyID:original.id,expected:d,recipient:store.agents[0],
                                              choice:0,note:"",allowWorkspaceWrite:false)
            #expect(!answer)
            #expect(await runner.calls.count == 1)
            #expect(await store.workspace.flushPersistence().isEmpty)
            let loaded = await WorkspaceManager(rootOverride:root).loadStartupData()
            let restored = try #require(loaded.state?.rooms.first(where: { $0.id == room.id }))
            #expect(restored.messages.count == room.messages.count)
            #expect(restored.openDecisionIDs.isEmpty)
            #expect(restored.messages.last?.content == original.content)
        }
    }

    @Test func writingChoiceStillNeedsIndependentConsent() async throws {
        try await run("请你拍板：下一轮允许我写入任务目录，还是交给 @alpha 汇总？") { store,runner,_ in
            let room = try #require(store.currentRoom)
            let original = try #require(room.messages.last)
            let d = try #require(original.decision)
            let target = store.agents[1]
            #expect(!store.answerDecision(roomID:room.id,replyID:original.id,expected:d,recipient:target,
                                          choice:0,note:"",allowWorkspaceWrite:false))
            #expect(await runner.calls.count == 1)
            #expect(store.answerDecision(roomID:room.id,replyID:original.id,expected:d,recipient:target,
                                         choice:0,note:"只改合成表。",allowWorkspaceWrite:true))
            try await wait { !store.anyAgentBusyInCurrentRoom }
            let calls = await runner.calls
            #expect(calls.map(\.id) == ["beta","beta"])
            #expect(calls.last?.permission == .auto)
            #expect(calls.last?.prompt.contains("仅可在当前任务目录内") == true)
            #expect(calls.last?.prompt.contains("[[NEXT:") == false)
            #expect(store.permissionMode == .auto)
        }
    }
}

extension ReplyDecisionTests {
    @Test func distinguishFactCheckingFromPermission() throws {
        for plain in ["请确认签署日期是否有误？", "请确认交付清单是否遗漏。", "请确认是否已完成原件核实。"] {
            #expect(ReplyDecision.infer(from: plain) == nil)
        }
        let request = try #require(ReplyDecision.infer(from: "请确认是否允许我修改文件？"))
        #expect(request.requiresWriteConsent(for: 0))
        #expect(request.declinesWrite(for: 1))
        let pick = try #require(ReplyDecision.structured("[[ASK: 下一步 | 仅读取 | 由我写入 | 只读核实 | 先不落盘 | 保持现状]]"))
        #expect(pick.requiresWriteConsent(for: 1))
        for index in 2...4 { #expect(pick.declinesWrite(for: index)) }
        #expect(!pick.declinesWrite(for: nil) && !pick.declinesWrite(for: 8))
    }

    @Test func clarifyScopeForBothNewAndResumedSessions() throws {
        var member = makeTeam()[0]
        var room = TaskRoom(title: "范围", folderName: "scope", memberIds: [member.id])
        var original = ChatMessage(senderType: .agent, agentId: member.id, senderName: "甲", content: "已复核。")
        original.decision = ReplyDecision.structured("[[ASK: 下一步 | 保留 | 修改]]")
        var answer = ChatMessage(senderType: .user, senderName: "我", content: "保留")
        answer.decisionReplyTo = original.id
        room.messages = [original, answer]
        for existing in [false, true] {
            for driver: DriverType in [.customCLI, .openAIAPI, .opencodeCLI] {
                member.driver = driver
                for writable in [false, true] {
                    let prompt = PromptContextBuilder.build(for: member, room: room, roster: [member],
                        instruction: "核对", context: .init(files: [], brief: nil, todos: nil),
                        previousContext: nil, globalMemory: "", recalledHistory: nil, currentOrchestrator: member,
                        hasExistingSession: existing, queuedRequestIndex: 1, includeRequestInHistory: false,
                        reviewPrompt: nil, canWrite: writable)
                    #expect(!prompt.contains("[[NEXT:") && prompt.contains("单独处理"))
                    #expect(prompt.contains("本轮只读") == (!writable || driver == .openAIAPI))
                    #expect(prompt.contains("无法直接读写本地文件") == (driver == .openAIAPI))
                    #expect(!prompt.contains("已复核。"))
                }
            }
        }
    }
}

extension DecisionFlowTests {
    @Test func declineWriteCannotCarryWriteAuthorization() async throws {
        try await run("请确认是否允许我写入任务目录？") { store,runner,_ in
            let room = try #require(store.currentRoom)
            let original = try #require(room.messages.last)
            let d = try #require(original.decision)
            let target = store.agents[1]
            #expect(!store.answerDecision(roomID: room.id, replyID: original.id, expected: d, recipient: target,
                                          choice: 1, note: "", allowWorkspaceWrite: true))
            #expect(await runner.calls.count == 1)
            #expect(store.answerDecision(roomID: room.id, replyID: original.id, expected: d, recipient: target,
                                         choice: 1, note: "", allowWorkspaceWrite: false))
            try await wait { !store.anyAgentBusyInCurrentRoom }
            #expect(await runner.calls.last?.permission == .safe)
        }
    }

    @Test func failedChoiceIsRetryableWithoutSilentResubmission() async throws {
        try await run("[[ASK: 下一步 | 核对 | 先暂停]]") { store,runner,root in
            let room = try #require(store.currentRoom)
            let original = try #require(room.messages.last)
            let d = try #require(original.decision)
            let target = store.agents[0]
            @MainActor func send() -> Bool {
                store.answerDecision(roomID: room.id, replyID: original.id, expected: d, recipient: target,
                                     choice: 0, note: "按行号整理", allowWorkspaceWrite: false)
            }
            for kind: RunnerErrorKind in [.cancelled, .generic] {
                await runner.failNext(kind)
                #expect(send())
                #expect(!send())
                try await wait { !store.anyAgentBusyInCurrentRoom }
                #expect(store.currentRoom?.openDecisionIDs == [original.id])
                #expect(await store.workspace.flushPersistence().isEmpty)
                let loaded = await WorkspaceManager(rootOverride:root).loadStartupData()
                #expect(loaded.state?.rooms.first(where: { $0.id == room.id })?.openDecisionIDs == [original.id])
            }
            #expect(await runner.calls.count == 3)
            #expect(send())
            try await wait { !store.anyAgentBusyInCurrentRoom }
            #expect(store.currentRoom?.openDecisionIDs.isEmpty == true)
            #expect(!send())
            #expect(await runner.calls.count == 4)
        }
    }
}

extension ReplyDecisionTests {
    @Test func conversationalAlternativesKeepMeaningAndHistory() throws {
        for (line,expected) in [
            ("请问下一步是新建副本还是修改原稿？",["新建副本","修改原稿"]),
            ("你想先看全文，还是只看差异？",["先看全文","只看差异"]),
            ("您更想让 @alpha 合并，还是交给 @beta 排版？",["让 @alpha 合并","交给 @beta 排版"]),
            ("请问，先整理目录还是先补充表头?",["先整理目录","先补充表头"]),
            ("**你更倾向单独交付，还是统一汇总？**",["单独交付","统一汇总"])
        ] {
            let answer = "已核对六项。\n" + line
            let parsed = ControlProtocolParser.parseTrailingControls(from: answer, todoItemID: nil)
            let d = try #require(parsed.decision)
            #expect(!d.isStructured && d.options == expected)
            #expect(parsed.cleanedText == answer)
            var m = ChatMessage(senderType: .agent, senderName: "乙", content: parsed.cleanedText)
            m.decision = d
            #expect(m.answerBody == "已核对六项。")
            let restored = try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(m))
            #expect(restored.answerBody == m.answerBody && restored.content == answer && restored.decision == d)
        }
    }

    @Test func presentationAndContinueAreDirectQuestionsOnly() throws {
        for q in ["是否继续下一轮？","是否继续下一步？","是否由我继续整理？","需要我排版吗？","要不要我来排版？","是否需要我生成副本?"] {
            let question = try #require(ReplyDecision.infer(from: q))
            #expect(question.options.count == 2)
            #expect(question.declinesWrite(for: 1))
            #expect(!question.requiresWriteConsent(for: 0))
        }
        let next = try #require(ReplyDecision.infer(from: "是否需要我写入任务目录？"))
        #expect(next.requiresWriteConsent(for: 0))
        #expect(next.declinesWrite(for: 1))
    }

    @Test func directDecisionWithLabelledAlternatives() throws {
        for (question,answers) in [
            ("需要你决定：立即排版 / 等原稿", ["立即排版","等原稿"]),
            ("请你拍板：A 继续，B 等待。", ["继续","等待"]),
            ("请你选择：A.交给 @alpha，B.交给 @beta。", ["交给 @alpha","交给 @beta"]),
            ("请您决定：A：保留源表，B：新建副本", ["保留源表","新建副本"])
        ] {
            let decision = try #require(ReplyDecision.infer(from: question))
            #expect(decision.options == answers)
        }
    }

    @Test func directListQuestionsRequireActualChoices() throws {
        for label in ["怎么做更合适？", "下一步怎么处理？", "您更倾向哪一种？", "你更倾向哪个方案？"] {
            #expect(ReplyDecision.infer(from: label) == nil)
            #expect(ReplyDecision.infer(from: label + "\n- 甲") == nil)
            let card = try #require(ReplyDecision.infer(from: "已准备。\n" + label + "\n- 甲\n- 乙"))
            #expect(card.options == ["甲","乙"])
        }
    }

    @Test func noImplicitCardsForStatementsReferencesAndFactualChecks() {
        for text in [
            "是否已经排版？","日期是否填写正确？","是否要核对？","你想要的表格还是原来的格式吗？",
            "你希望的日期还是空白。","请问是否还是原格式？","是否继续下一轮取决于排期。",
            "是否继续下一轮", "需要我排版时请告知。","需要我排版吗？仅为示例。","如果需要，请回复 A 或 B。",
            "可选方案：\nA. 导入\nB. 核对","请你选择：A 同意，B 等待，C 退回","请你选择：A 甲，B 乙、C 丙",
            "请你选择：文件夹/文件名","请你选择：第 1/2 页 / 第 2/2 页","请你拍板：A 继续，A 等待",
            "请确认：单位 / 数量","你想先看全文，还是只看差异。","你想先看全文还是只看差异还是退出？",
            "“是否继续下一轮？”","示例：\n你想看全文，还是只看差异？","> 需要我排版吗？",
            "```text\n怎么做更合适？\n- 导入\n- 保留\n```","    请问下一步是继续还是保留？"
        ] {
            #expect(ReplyDecision.infer(from:text) == nil, "text should remain prose: \(text)")
        }
    }

    @Test func naturalChoiceHasPriorityOverRelayAndStepCompletion() throws {
        let id = UUID()
        let text = "已整理。\n你想让 @beta 复查，还是交给 @alpha 排版？\n[[NEXT: @alpha | 核实日期]]\n[[TODO-DONE: \(id.uuidString)]]"
        let result = ControlProtocolParser.parseTrailingControls(from:text, todoItemID:id)
        let choice = try #require(result.decision)
        #expect(result.relayDirective == nil && !result.explicitlyCompleted)
        #expect(choice.suggestedRecipient(for:0, in:makeTeam()) == "beta")
        #expect(choice.suggestedRecipient(for:1, in:makeTeam()) == "alpha")
        #expect(!result.cleanedText.contains("[["))
    }

    @Test func permissionSynonymsPreserveSeparateWriteConfirmation() throws {
        for verb in ["开放写权限","开启写权限","授予写权限","放开写权限","允许写入任务目录"] {
            let d = try #require(ReplyDecision.structured("[[ASK: 是否继续？ | \(verb) | 不\(verb)]]"))
            #expect(d.requiresWriteConsent(for:0))
            #expect(!d.declinesWrite(for:0))
            #expect(!d.requiresWriteConsent(for:1))
            #expect(d.declinesWrite(for:1))
        }
    }

    @Test func declinedWriteActionsCannotTravelAsApproval() throws {
        for negative in ["不直接写入", "先别直接写入", "这次不开放写权限", "不批准写入", "不予开放本轮写权限",
                         "不要开启本轮写权限", "暂缓落盘", "拒绝授权修改文件", "暂不授予写权限", "禁止覆盖文件"] {
            let d = try #require(ReplyDecision.structured("[[ASK: 下一步？ | 允许写入 | \(negative)]]"))
            #expect(d.requiresWriteConsent(for: 0))
            #expect(!d.declinesWrite(for: 0))
            #expect(!d.requiresWriteConsent(for: 1))
            #expect(d.declinesWrite(for: 1))
        }
    }

    @Test func declinedOrUnclearProseDoesNotInvitePermissions() {
        for text in ["你无需授权。","不用决定。","你不需要我排版吗？","是否允许写入仍未确认。无需回复。",
                     "是否允许我写入，还是只列出差异，还是先去重？","只读检查完成。","你确认一下数据就行。","示例：\n是否继续下一轮？"] {
            #expect(ReplyDecision.infer(from:text) == nil)
        }
    }
}

extension ReplyDecisionTests {
    @Test func longProseCompletionUsesTheActualBoundaryAndHonoursLiteralBlocks() {
        let paragraph = String(repeating: "请@beta核对这份资料。\n", count: 300)
        for (tail, result) in [
            ("请＠乙", "乙"), ("@Beta","beta"), ("a@beta",nil), ("@@alpha",nil),
            (" > @alpha",nil), ("    @beta",nil), ("@ALL",nil), ("  ＠", ""),
            ("`@beta",nil), ("~~~\n@alpha",nil), ("~~~\n@beta\n~~~\n@alpha","alpha"),
            ("a\u{301}@beta",nil), ("𠮷@Beta","beta"), ("陈述。@a_B-1","a_b-1")
        ] {
            #expect(MessageSyntax.completionQuery(in: paragraph + tail, maximumCandidateLength: 64) == result)
        }
    }
}
