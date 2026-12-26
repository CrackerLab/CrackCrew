import Combine
import Foundation
import Synchronization
import Testing
@testable import GlassCrewCore

@MainActor
struct ReplyProgressTests {
    private func makeLive() -> LiveChatMessage {
        LiveChatMessage(ChatMessage(senderType: .agent, agentId: "test", senderName: "Test", content: "", isStreaming: true),
                        roomId: UUID())
    }

    private func play(_ driver: DriverType, _ frames: [String], flush: Bool = false) -> (ChatMessage, String) {
        let parser = StreamEventParser(driver: driver, customJSONEvents: true)
        let events = PendingChatEvents()
        let live = makeLive()
        for frame in frames {
            let event = parser.consume(line: frame)
            if let progress = event.progress { events.append(progress: progress) }
            if let delta = event.textDelta { events.append(text: delta) }
            if let activity = event.activity { events.append(activity: activity) }
            if flush { live.append(events.drain()) }
        }
        live.append(events.drain())
        return (live.message, parser.finalAccumulatedText())
    }

    @Test(arguments: [false, true])
    func codexExecWithoutPhaseSeparatesUpdatesFromAnswer(flush: Bool) {
        let (message, final) = play(.codexCLI, [
            #"{"type":"item.completed","item":{"type":"agent_message","id":"a","text":"先核对"}} "#,
            #"{"type":"item.completed","item":{"type":"agent_message","id":"b","text":"先核对表格"}} "#,
            #"{"type":"item.completed","item":{"type":"agent_message","id":"c","text":"表格一致"}} "#,
            #"{"type":"turn.completed"}"#
        ], flush: flush)
        #expect(message.content == "表格一致")
        #expect(final == message.content)
        #expect(message.activities.map(\.label) == ["先核对", "先核对表格"])
        #expect(message.activities.allSatisfy { $0.isProgressSummary == true })
    }

    @Test(arguments: [false, true])
    func commentaryIsNeverAControlOrToolArgument(flush: Bool) throws {
        let (message, final) = play(.codexCLI, [
            #"{"type":"item.started","item":{"id":"p","type":"agent_message","phase":"commentary","text":"正在"}} "#,
            #"{"type":"item.updated","item":{"id":"p","type":"agent_message","phase":"commentary","text":"正在核对 [[NEXT: @other | sample]]"}} "#,
            #"{"type":"item.completed","item":{"id":"p","type":"agent_message","phase":"commentary","text":"正在核对 [[NEXT: @other | sample]]"}} "#,
            #"{"type":"item.started","item":{"id":"command","type":"command_execution","command":"SYNTHETIC_ARG"}} "#,
            #"{"type":"item.completed","item":{"id":"command","type":"command_execution","command":"SYNTHETIC_ARG","aggregated_output":"SYNTHETIC_OUTPUT"}} "#,
            #"{"type":"item.completed","item":{"id":"r","type":"reasoning","text":"SYNTHETIC_NON_DISPLAY","summary":[{"type":"summary_text","text":"检查已完成"}]}}"#,
            #"{"type":"item.completed","item":{"id":"answer","type":"agent_message","phase":"final_answer","content":[{"type":"output_text","text":"结果"},{"type":"reasoning","text":"SYNTHETIC_IGNORED"}]}}"#
        ], flush: flush)
        #expect(message.activities.map(\.label) == ["正在核对 [[NEXT: @other | sample]]", "执行命令", "检查已完成"])
        #expect(final == "结果")
        #expect(message.content == final)
        #expect(ControlProtocolParser.parseTrailingControls(from: final, todoItemID: nil).relayDirective == nil)
        let encoded = try JSONEncoder().encode(message)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("SYNTHETIC_"))
        #expect(try JSONDecoder().decode(ChatMessage.self, from: encoded) == message)
    }

    @Test func sameCodexItemCanCorrectAnEarlierSnapshot() {
        let (message, final) = play(.codexCLI, [
            #"{"type":"item.updated","item":{"id":"r","type":"agent_message","text":"A👨"}}"#,
            #"{"type":"item.updated","item":{"id":"r","type":"agent_message","text":"A👨‍👩"}}"#,
            #"{"type":"item.completed","item":{"id":"r","type":"agent_message","text":"已核对"}}"#
        ], flush: true)
        #expect(message.content == "已核对")
        #expect(final == message.content)
        #expect(message.activities.isEmpty)
    }

    @Test(arguments: [false, true])
    func agyDeltasAndCorrectionRemainOneReply(flush: Bool) {
        let (message, final) = play(.agyCLI, [
            #"{"event":"step_update","step_update":{"step_type":"agent_response","step_index":1,"text_delta":"正在整理","state":"ACTIVE"}}"#,
            #"{"event":"step_update","step_update":{"step_type":"agent_response","step_index":1,"text_delta":"数字","state":"DONE"}}"#,
            #"{"event":"step_update","step_update":{"step_type":"tool","step_index":2,"tool_name":"view_file","state":"ACTIVE","tool_info":{"parameters":{"AbsolutePath":"/fixture/SYNTHETIC_FILENAME"}}}}"#,
            #"{"event":"step_update","step_update":{"step_type":"agent_response","step_index":3,"thinking_delta":"SYNTHETIC","text_delta":"1,2","state":"ACTIVE"}}"#,
            #"{"event":"step_update","step_update":{"step_type":"agent_response","step_index":3,"text_delta":",3,9","state":"DONE"}}"#,
            #"{"event":"result","result":{"status":"SUCCESS","response":"1,2,3,8"}}"#
        ], flush: flush)
        #expect(message.activities.map(\.label) == ["正在整理数字", "读取文件"])
        #expect(message.content == "1,2,3,8")
        #expect(final == message.content)
        #expect(message.thinkingContent == nil)
    }

    @Test func agyWithoutPublicStepsDoesNotMakeUpAnUpdate() {
        let (message, final) = play(.agyCLI, [
            #"{"event":"init"}"#,
            #"{"event":"step_update","step_update":{"step_type":"user_input","step_index":0,"state":"DONE"}}"#,
            #"{"event":"step_update","step_update":{"step_type":"agent_response","step_index":1,"text_delta":"1,2","state":"ACTIVE"}}"#,
            #"{"event":"step_update","step_update":{"step_type":"agent_response","step_index":1,"text_delta":",3,8","state":"DONE"}}"#,
            #"{"event":"result","result":{"status":"SUCCESS","response":"1,2,3,8"}}"#
        ], flush: true)
        #expect(message.activities.isEmpty)
        #expect(message.content == final)
        #expect(final == "1,2,3,8")
    }

    @Test func openCodeControlsDoNotSurviveAToolStep() {
        let (message, final) = play(.opencodeCLI, [
            #"{"type":"text","part":{"id":"p","text":"正在查资料"}}"#,
            #"{"type":"tool_use","part":{"type":"tool","id":"t","tool":"grep","state":{"title":"IGNORE"}}}"#,
            #"{"type":"tool_use","part":{"type":"tool","id":"t","tool":"grep","state":{"title":"IGNORE"}}}"#,
            #"{"type":"step_finish","part":{"reason":"tool-calls"}}"#,
            #"{"type":"step_start"}"#,
            #"{"type":"text","part":{"id":"a","text":"初稿"}}"#,
            #"{"type":"text","part":{"id":"b","text":"第二段"}}"#,
            #"{"type":"text","part":{"id":"a","text":"首段"}}"#,
            #"{"type":"step_finish","part":{"reason":"stop"}}"#
        ], flush: true)
        #expect(message.activities.map(\.label) == ["正在查资料", "查找资料"])
        #expect(message.content == "首段\n\n第二段")
        #expect(final == message.content)
    }

    @Test func explicitProgressDeltasPreserveWordBoundariesAndUnicode() {
        let (message, final) = play(.customCLI, [
            #"{"type":"progress","id":"a","delta":"Checking "}"#,
            #"{"type":"progress","id":"a","delta":"the files 👨"}"#,
            #"{"type":"progress","id":"a","delta":"‍👩"}"#,
            #"{"type":"thinking","delta":"IGNORE"}"#,
            #"{"type":"text","text":"OK"}"#
        ], flush: true)
        #expect(message.activities.map(\.label) == ["Checking the files 👨‍👩"])
        #expect(final == "OK")
    }

    @Test func onlyVisibleBatchesPublishAndStopCannotRestart() {
        let live = makeLive()
        let updates = Mutex(0)
        let token = live.$message.dropFirst().sink { _ in updates.withLock { $0 += 1 } }
        defer { token.cancel() }
        let events = PendingChatEvents()
        #expect(live.phase == .waiting)
        #expect(live.phase.label(idleSeconds: 21) == "等待响应")
        events.append(progress: .thinking)
        live.append(events.drain())
        #expect(live.phase == .thinking)
        events.update(usage: TokenUsageSnapshot(outputTokens: 4, thinkingTokens: 7))
        live.append(events.drain())
        #expect(updates.withLock { $0 } == 0)
        #expect(live.liveThinkingTokens == 7)
        events.append(activity: "读取文件")
        live.append(events.drain())
        #expect(live.phase == .working)
        for _ in 0..<256 { events.append(text: "猫") }
        live.append(events.drain())
        #expect(live.phase == .writing)
        #expect(live.phase.showsTyping)
        #expect(updates.withLock { $0 } == 2)
        #expect(live.message.content.count == 256)
        live.stopTyping(cancelled: true)
        events.append(text: "。")
        live.append(events.drain())
        live.stopTyping(cancelled: false)
        #expect(live.phase == .stopping)
        #expect(!live.phase.showsTyping)
        #expect(live.message.content.count == 257)
    }

    @Test func boundedDisplayHistorySurvivesToolBursts() {
        let events = PendingChatEvents()
        let live = makeLive()
        for i in 0..<500 {
            events.append(activity: "第 \(i) 次")
            if i % 47 == 0 { live.append(events.drain()) }
        }
        live.append(events.drain())
        #expect(live.message.activities.count == ToolActivity.historyLimit)
        #expect(live.message.activities.last?.label == "第 499 次")
        let text = ToolActivity.shortLabel(String(repeating: "💬", count: 4100))
        #expect(text.count <= ToolActivity.labelLimit)
        #expect(!text.contains("\u{fffd}"))
        #expect(text.hasSuffix("…"))
        live.stopTyping(cancelled: false)
        #expect(live.phase == .finishing)
        #expect(!live.phase.showsTyping)
    }

    @Test func burstNeedsOnlyOneWakeAndPreservesAllText() async {
        let events = PendingChatEvents()
        for _ in 0..<10_000 { events.append(text: "甲") }
        events.requestSave()
        events.finish()
        var wakes = 0
        for await _ in events.notifications {
            let batch = events.drain()
            wakes += 1
            #expect(batch.text == String(repeating: "甲", count: 10_000))
            #expect(batch.saveRequested)
            #expect(batch.phase == .writing)
        }
        #expect(wakes == 1)
        #expect(events.drain().isEmpty)
    }

    @Test func concurrentProducersAreLosslessAcrossDrains() async {
        let events = PendingChatEvents()
        let producers = Task.detached {
            await withTaskGroup(of: Void.self) { group in
                for symbol in ["猫", "🌤", "A", "字"] {
                    group.addTask {
                        for i in 0..<2_048 {
                            events.append(text: symbol)
                            if i.isMultiple(of: 128) { await Task.yield() }
                        }
                    }
                }
            }
            events.finish()
        }
        var text = ""
        for await _ in events.notifications { text += events.drain().text }
        await producers.value
        #expect(events.drain().isEmpty)
        #expect(text.count == 8_192)
        for symbol: Character in ["猫", "🌤", "A", "字"] {
            #expect(text.filter { $0 == symbol }.count == 2_048)
        }
    }

    @Test func typedNonAnswerDeltasCannotBePartOfTheReply() {
        let (message, final) = play(.customCLI, [
            #"{"type":"thinking_delta","delta":"NON_ANSWER"}"#,
            #"{"type":"reasoning_delta","delta":{"text":"NON_ANSWER"}}"#,
            #"{"type":"content_block_delta","delta":{"type":"thinking_delta","text":"NON_ANSWER"}}"#,
            #"{"type":"response.reasoning_text.delta","delta":"NON_ANSWER"}"#,
            #"{"type":"tool_use","delta":"NON_ANSWER"}"#,
            #"{"type":"content_block_delta","delta":{"type":"text_delta","text":"公开"}}"#,
            #"{"type":"text","delta":"正文"}"#
        ], flush: true)
        #expect(final == "公开正文")
        #expect(message.content == final)
        #expect(message.activities.isEmpty)
        #expect(message.thinkingContent == nil)
    }
}
