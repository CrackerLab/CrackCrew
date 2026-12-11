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

    @Test func nonPrefixSnapshotStartsNewParagraph() {
        let parser = StreamEventParser(driver: .codexCLI)
        _ = parser.consume(line: line(["type": "item.completed", "item": ["id": "a", "type": "agent_message", "text": "第一段"]]))
        let delta = parser.consume(line: line(["type": "item.completed", "item": ["id": "b", "type": "agent_message", "text": "第二段"]])).textDelta
        #expect(delta == "\n\n第二段")
    }

    @Test func reasoningSnapshotsYieldSuffixes() {
        let parser = StreamEventParser(driver: .opencodeCLI)
        let a = parser.consume(line: line(["type": "reasoning", "part": ["type": "reasoning", "id": "r1", "text": "思考🧠"]])).thinkingDelta
        let b = parser.consume(line: line(["type": "reasoning", "part": ["type": "reasoning", "id": "r1", "text": "思考🧠中"]])).thinkingDelta
        let c = parser.consume(line: line(["type": "reasoning", "part": ["type": "reasoning", "id": "r1", "text": "思考🧠中"]])).thinkingDelta
        #expect(a == "思考🧠")
        #expect(b == "中")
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

    @Test func toolNarrationDetectionMatchesOriginalRule() {
        #expect(StreamEventParser.looksLikeEnglishToolNarration("  \n Let me check the files."))
        #expect(!StreamEventParser.looksLikeEnglishToolNarration("Let me " + String(repeating: "x", count: 300)))
        #expect(StreamEventParser.looksLikeEnglishToolNarration("Let me " + String(repeating: "x", count: 252)))
        #expect(!StreamEventParser.looksLikeEnglishToolNarration("Let me " + String(repeating: "x", count: 253)))
        #expect(!StreamEventParser.looksLikeEnglishToolNarration("这里是最终答案"))
        #expect(!StreamEventParser.looksLikeEnglishToolNarration("   "))
    }
}
