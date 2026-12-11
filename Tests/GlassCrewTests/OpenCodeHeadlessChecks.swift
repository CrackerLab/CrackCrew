import Foundation
import Synchronization
import Testing
@testable import GlassCrewCore

@Suite(.serialized)
struct OpenCodeHeadlessChecks {
    @Test func headlessDefaultsHaveOrderedScopeAndNoAsks() throws {
        let root = try testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = root.appendingPathComponent("!workspace \"日本語\"")
        let room = workspace.appendingPathComponent("Tasks/current")
        try FileManager.default.createDirectory(at: room, withIntermediateDirectories: true)
        let canonicalWorkspace = workspace.resolvingSymlinksInPath().path
        let canonicalRoom = room.resolvingSymlinksInPath().path
        for mode in [ExecutionPermissionMode.safe, .auto, .turbo] {
            let json = try #require(CLIRunner.openCodePermissionEnvironmentValue(mode: mode, workingDirectory: room))
            let policy = try decoded(json)
            #expect(!containsAsk(policy))
            for interaction in ["question", "plan_enter", "plan_exit", "doom_loop"] {
                #expect(policy[interaction] as? String == "deny")
            }
            let read = try #require(policy["read"] as? [String: String])
            #expect(read == ["*": "allow", "*.env": "deny", "*.env.*": "deny", "*.env.example": "allow"])
            #expect(json.contains(#""read":{"*":"allow","*.env":"deny","*.env.*":"deny","*.env.example":"allow"}"#))
            if mode == .turbo {
                #expect(policy["external_directory"] as? String == "allow")
            } else {
                #expect(json.contains(#""external_directory":{"*":"deny","#))
                let external = try #require(policy["external_directory"] as? [String: String])
                #expect(external == ["*": "deny",
                                     "\(canonicalRoom)/*": "allow", "\(canonicalRoom)/**": "allow",
                                     "\(canonicalWorkspace)/*": "allow", "\(canonicalWorkspace)/**": "allow"])
            }
            if mode == .safe { #expect(policy["edit"] as? String == "deny") }
        }
    }

    @Test func customRulesKeepRestrictionsWithoutExtendingScope() throws {
        let root = try testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let room = root.appendingPathComponent("standalone")
        try FileManager.default.createDirectory(at: room, withIntermediateDirectories: true)
        let canonicalRoom = room.resolvingSymlinksInPath().path
        let existing = """
            {
              "external_directory": {"*": "ask", "\(canonicalRoom)/reference/*": "allow", "\(canonicalRoom)/reference/private/*": "ask", "/tmp/elsewhere/*": "allow"},
              "read": {"*": "allow", "*.env": "allow", "*.key": "ask", "local.env.example": "deny"},
              "bash": {"*": "allow", "blocked": "ask"},
              "question": "allow", "plan_enter": "ask", "plan_exit": "allow", "doom_loop": "ask"
            }
            """
        for mode in [ExecutionPermissionMode.safe, .auto, .turbo] {
            let json = try #require(CLIRunner.openCodePermissionEnvironmentValue(mode: mode, workingDirectory: room, existingValue: existing))
            let policy = try decoded(json)
            #expect(!containsAsk(policy))
            #expect(json.contains(#""external_directory":{"*":"deny","#))
            let external = try #require(policy["external_directory"] as? [String: String])
            #expect(external["\(canonicalRoom)/reference/*"] == "allow")
            #expect(external["\(canonicalRoom)/reference/private/*"] == "deny")
            #expect(external["\(canonicalRoom)/**"] == nil)
            #expect(external["/tmp/elsewhere/*"] == (mode == .turbo ? "allow" : nil))
            let read = try #require(policy["read"] as? [String: String])
            #expect(read["*.env"] == "deny")
            #expect(read["*.key"] == "deny")
            #expect(read["local.env.example"] == "deny")
            #expect(json.contains(#""bash":{"*":"allow","blocked":"deny"}"#))
            for interaction in ["question", "plan_enter", "plan_exit", "doom_loop"] {
                #expect(policy[interaction] as? String == "deny")
            }
        }
    }

    @Test func serializationKeepsCustomExceptionsAndDoesNotReviveShadowedAllows() throws {
        let root = try testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let canonical = root.resolvingSymlinksInPath().path
        let existing = """
            {"external_directory":{"\(canonical)/private/*":"allow","*":"deny"},
             "bash":{"*":"allow","restricted wildcard":"deny","restricted exception":"allow"}}
            """
        let json = try #require(CLIRunner.openCodePermissionEnvironmentValue(mode: .auto, workingDirectory: root, existingValue: existing))
        let policy = try decoded(json)
        #expect(policy["external_directory"] as? [String: String] == ["*": "deny"])
        #expect(json.contains(#""bash":{"*":"allow","restricted wildcard":"deny","restricted exception":"allow"}"#))
    }

    @Test(arguments: [false, true])
    func onlyValidFirstEventSuppressesSilenceNotice(_ firstEvent: Bool) async throws {
        let root = try testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        // Leave time for the fixture process to start under CI load before counting a late event.
        let startup = firstEvent ? #"{"type":"step_start"}"# : #"{"log":"not an event"}"#
        let agent = try fixtureAgent(in: root, script: """
            printf '%s\\n' '\(startup)'
            /bin/sleep 4.5
            printf '%s\\n' '{"type":"text","part":{"type":"text","text":"hello"}}'
            printf '%s\\n' '{"type":"step_finish","part":{"reason":"stop"}}'
            """)
        let handle = ActiveRunHandle(agentId: agent.id, roomId: UUID())
        let activities = Mutex<[String]>([])
        let result = await CLIRunner(openCodeFirstEventDelay: .seconds(3)).run(
            agent: agent, prompt: "fixture", workingDirectory: root, sessionId: nil, permissionMode: .turbo,
            handle: handle, onStreamDelta: { _ in }, onActivity: { activity in activities.withLock { $0.append(activity) } }
        )
        let notices = activities.withLock { $0.filter { $0 == CLIRunner.openCodeFirstEventNotice } }
        #expect(result.errorKind == .none)
        #expect(result.finalText == "hello")
        #expect(notices.count == (firstEvent ? 0 : 1))
    }

    @Test func cancellationKeepsOnlyClassifiedOpenCodeStderr() async throws {
        let root = try testDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let sentinel = "fixture-private-value"
        let agent = try fixtureAgent(in: root, script: """
            printf '%s\\n' 'permission denied: \(sentinel)' >&2
            /bin/sleep 6
            """)
        let handle = ActiveRunHandle(agentId: agent.id, roomId: UUID())
        let run = Task {
            await CLIRunner().run(
                agent: agent, prompt: "fixture", workingDirectory: root, sessionId: nil, permissionMode: .turbo,
                handle: handle, onStreamDelta: { _ in }, onActivity: { _ in }
            )
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while handle.telemetrySnapshot().stderrTail.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        handle.cancel()
        let result = await run.value
        #expect(result.errorKind == .cancelled)
        #expect(result.errorMessage?.contains("权限类") == true)
        #expect(result.errorMessage?.contains(sentinel) == false)
        let telemetry = handle.telemetrySnapshot().stderrTail
        #expect(telemetry.contains("权限类"))
        #expect(!telemetry.contains(sentinel))
    }

    private func fixtureAgent(in root: URL, script: String) throws -> AgentConfig {
        let executable = root.appendingPathComponent("fixture-opencode")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var agent = AgentConfig.defaultRoster()[0]
        agent.driver = .opencodeCLI
        agent.binaryPath = executable.path
        return agent
    }

    private func decoded(_ json: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func containsAsk(_ rule: Any) -> Bool {
        if let action = rule as? String { return action == "ask" }
        return (rule as? [String: Any])?.values.contains(where: containsAsk) ?? false
    }
}
