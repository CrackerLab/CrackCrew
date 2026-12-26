import Foundation
import Testing
@testable import GlassCrewCore

struct TransportIntegrityTests {
    @Test func openCodePartIDsAreSnapshotsWithinOneStep() {
        let parser = StreamEventParser(driver: .opencodeCLI)
        for line in [
            #"{"type":"text","part":{"id":"A","text":"工具前的说明"}}"#,
            #"{"type":"step_finish","part":{"reason":"tool-calls"}}"#,
            #"{"type":"step_start"}"#,
            #"{"type":"text","part":{"id":"B","text":"初稿"}}"#,
            #"{"type":"text","part":{"id":"C","text":"结论"}}"#,
            #"{"type":"text","part":{"id":"B","text":"定稿"}}"#,
            #"{"type":"text","part":{"id":"C","text":"结论"}}"#,
            #"{"type":"step_finish","part":{"reason":"stop"}}"#
        ] { _ = parser.consume(line: line) }
        #expect(parser.finalAccumulatedText() == "定稿\n\n结论")
        #expect(parser.confirmedCompletion)
    }

    @Test func agyEmitsBothChannelsAndReconcilesFinalText() {
        let parser = StreamEventParser(driver: .agyCLI)
        let step = parser.consume(line: #"{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"第一段","thinking_delta":"样本"}}"#)
        #expect(step.textDelta == "第一段")
        #expect(step.progress == .thinking)
        let last = parser.consume(line: #"{"event":"result","result":{"status":"SUCCESS","response":"第一段第二段"}}"#)
        #expect(last.textDelta == "第二段")
        #expect(parser.finalAccumulatedText() == "第一段第二段")
    }

    @Test func rawTextAndEventJSONAreSeparateModes() {
        let plain = StreamEventParser(driver: .customCLI)
        let event = StreamEventParser(driver: .customCLI, customJSONEvents: true)
        let json = #"{"type":"message","text":"answer","session_id":"test"}"#
        var rest = Data(("\r\n    foo()  \r\n\r\n" + json + "\n").utf8)
        var cursor = 0
        for line in CLIRunner.drainLines(from: &rest, scanned: &cursor, verbatim: true) {
            _ = plain.consume(line: line)
        }
        #expect(plain.finalAccumulatedText() == "\n    foo()  \n\n" + json)
        #expect(plain.capturedSessionId == nil)
        #expect(event.consume(line: json).textDelta == "answer")
        #expect(event.capturedSessionId == "test")
    }

    @Test func rateLimitRequiresEvidence() {
        for text in ["HTTP 429", "HTTP/2 429", "rate limit exceeded", "resource_exhausted", "token quota exceeded"] {
            #expect(CLIRunner.classifyError(text) == .rateLimited)
        }
        for text in ["request id 14293 disk full", "disk quota exceeded", "resource pool exhausted", "id: 429a"] {
            #expect(CLIRunner.classifyError(text) == .generic)
        }
    }

    @Test func telemetryIsBoundedAndPreservesComplexCharacterTails() {
        let handle = ActiveRunHandle(agentId: "fixture", roomId: UUID())
        let unit = "测👨‍👩‍👧‍👧é"
        let value = String(repeating: unit, count: 16000)
        for _ in 0..<16000 { handle.appendOutput(unit); handle.appendStderr(unit) }
        let result = handle.telemetrySnapshot()
        #expect(result.outputTail == String(value.suffix(4000)))
        #expect(result.stderrTail == String(value.suffix(2000)))
        let unusual = "a" + String(repeating: "\u{0301}", count: 240000) + "END"
        handle.appendOutput(unusual)
        let limited = handle.telemetrySnapshot().outputTail
        #expect(limited.hasSuffix("END") && limited.utf8.count <= 262144 && !limited.contains("�"))
    }

    @Test func codexDoesNotGrantPersistentTrust() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fake = root.appendingPathComponent("local-fixture")
        let script = #"""
        #!/bin/sh
        for option in "$@"; do
          if [ "$option" = "--trust" ]; then exit 7; fi
        done
        /bin/cat >/dev/null
        printf '%s\n' '{"type":"item.completed","item":{"id":"1","type":"agent_message","text":"ok"}}' '{"type":"turn.completed"}'
        """#
        try Data(script.utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
        var agent = AgentConfig.defaultRoster()[0]
        agent.driver = .codexCLI
        agent.binaryPath = fake.path
        agent.modelId = "local-fixture"
        for session in [nil, "fixture-session"] as [String?] {
            let result = await CLIRunner().run(agent: agent, prompt: "synthetic", workingDirectory: root,
                sessionId: session, readOnly: true, permissionMode: .safe, handle: ActiveRunHandle(agentId: agent.id, roomId: UUID()),
                onStreamDelta: { _ in }, onActivity: { _ in })
            #expect(result.errorKind == .none && result.finalText == "ok")
        }
    }
}

extension TransportIntegrityTests {
    @Test func plainByteStreamMatchesLineProtocolAtEverySplit() {
        let texts = [
            "", "no newline", "\r", "\n", "\r\n", "\n\n", "\r\r\n", "\r\n  \r\n ",
            "\n A\r中\r\nB\r\n\n\n", "a\u{301}✍🏽👩‍🔬一行\r\n第二行\n", "1️⃣🇨🇳🧑🏻‍🤝‍🧑🏾",
            "  {\"type\":\"message\",\"text\":\"verbatim\"}  \n"
        ]
        let malformed = [[0xF0, 0x9F, 0x8D], [0xC3,0x41,0xA9,0x0A], [0xE0,0x80,0x80,0x0D,0x0A]]
        let fixtures = texts.map { Data($0.utf8) } + malformed.map { Data($0.map(UInt8.init)) }
        for bytes in fixtures {
            let legacy = StreamEventParser(driver: .customCLI)
            var buffer = bytes
            var scanned = 0
            for line in CLIRunner.drainLines(from: &buffer, scanned: &scanned, verbatim: true) {
                _ = legacy.consume(line: line)
            }
            if !buffer.isEmpty { _ = legacy.consume(line: String(decoding: buffer, as: UTF8.self)) }
            let expected = legacy.finalAccumulatedText()
            for split in 0...bytes.count {
                let parser = StreamEventParser(driver: .customCLI)
                let first = parser.consumePlainBytes(bytes.prefix(split)) ?? ""
                let second = parser.consumePlainBytes(bytes.dropFirst(split)) ?? ""
                let final = parser.consumePlainBytes(Data(), final:true) ?? ""
                #expect((first + second + final).utf8.elementsEqual(expected.utf8))
                #expect(parser.finalAccumulatedText().utf8.elementsEqual(expected.utf8))
            }
            var decoder = PlainTextStream()
            var all = ""
            for byte in bytes {
                all += decoder.consume(Data([byte]))
                #expect(decoder.carry.count <= 3)
            }
            all += decoder.consume(Data(), final:true)
            #expect(all.utf8.elementsEqual(expected.utf8))
        }
    }

    @Test func plainPathNeverDisplaysStructuredDriverFrames() {
        let data = Data(#"{"type":"trace","text":"internal"}"#.utf8)
        for driver in [DriverType.opencodeCLI, .codexCLI, .agyCLI, .customCLI] {
            let parser = StreamEventParser(driver:driver,customJSONEvents:true)
            #expect(parser.consumePlainBytes(data) == nil)
            #expect(parser.finalAccumulatedText().isEmpty)
        }
    }
}
