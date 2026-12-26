import Foundation
import Testing
@testable import GlassCrewCore

@Suite
struct StreamParserChecks {
    private func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func openCodeText(_ text: String) -> String {
        line(["type": "text", "part": ["type": "text", "id": "p1", "text": text]])
    }

    @Test func snapshotDeltasStayIncremental() {
        let parser = StreamEventParser(driver: .opencodeCLI)
        var deltas: [String] = []
        for text in ["你好", "你好，世界", "你好，世界", "你好，世界！👍"] {
            if let delta = parser.consume(line: openCodeText(text)).textDelta { deltas.append(delta) }
        }
        #expect(deltas == ["你好", "，世界", "！👍"])
        #expect(parser.finalAccumulatedText() == "你好，世界！👍")
    }

    @Test func graphemeSplitAcrossSnapshotsIsNotDuplicated() {
        let parser = StreamEventParser(driver: .opencodeCLI)
        _ = parser.consume(line: openCodeText("家庭 👨"))
        let delta = parser.consume(line: openCodeText("家庭 👨\u{200D}👩")).textDelta
        #expect(delta == "\u{200D}👩")
        #expect(parser.finalAccumulatedText() == "家庭 👨\u{200D}👩")
    }

    @Test func distinctUnphasedCodexMessagePromotesPreviousUpdate() {
        let parser = StreamEventParser(driver: .codexCLI)
        _ = parser.consume(line: line(["type": "item.completed", "item": ["id": "a", "type": "agent_message", "text": "第一段"]]))
        let event = parser.consume(line: line(["type": "item.completed", "item": ["id": "b", "type": "agent_message", "text": "第二段"]]))
        #expect(event.textDelta == "第二段")
        if case let .step(step, clearsDraft) = event.progress {
            #expect(step.label == "第一段")
            #expect(clearsDraft)
        } else { Issue.record("Missing public progress step") }
        #expect(parser.finalAccumulatedText() == "第二段")
    }

    @Test func onlyAdvancingReasoningSnapshotsSignalProgress() {
        let parser = StreamEventParser(driver: .opencodeCLI)
        let a = parser.consume(line: line(["type": "reasoning", "part": ["type": "reasoning", "id": "r1", "text": "思考🧠"]])).progress
        let b = parser.consume(line: line(["type": "reasoning", "part": ["type": "reasoning", "id": "r1", "text": "思考🧠中"]])).progress
        let c = parser.consume(line: line(["type": "reasoning", "part": ["type": "reasoning", "id": "r1", "text": "思考🧠中"]])).progress
        #expect(a == .thinking)
        #expect(b == .thinking)
        #expect(c == nil)
    }

    @Test func lineSplitterHandlesChunkBoundaries() {
        let payload = Data("  first  \n\n{\"a\":\"你好\"}\r\n".utf8) + Data(repeating: UInt8(ascii: "x"), count: 200_000) + Data("\ntail".utf8)
        var buffer = Data()
        var scanned = 0
        var lines: [String] = []
        for start in stride(from: 0, to: payload.count, by: 7) {   // odd chunk size splits UTF-8 sequences
            buffer.append(payload[start..<min(start + 7, payload.count)])
            lines += CLIRunner.drainLines(from: &buffer, scanned: &scanned)
        }
        #expect(lines.count == 3)
        #expect(lines[0] == "first")
        #expect(lines[1] == "{\"a\":\"你好\"}")
        #expect(lines[2].utf8.count == 200_000)
        #expect(String(decoding: buffer, as: UTF8.self) == "tail")
    }

    @Test func englishPhrasingAloneDoesNotInventToolActivity() {
        let parser = StreamEventParser(driver: .opencodeCLI)
        let text = "Let me know if this helps."
        let event = parser.consume(line: openCodeText(text))
        #expect(event.activity == nil)
        #expect(event.textDelta == text)
        #expect(parser.finalAccumulatedText() == text)
    }
}
