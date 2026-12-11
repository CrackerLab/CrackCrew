import Darwin
import Foundation
import Testing
@testable import GlassCrewCore

@Suite(.serialized)
struct SubprocessLifecycleChecks {
    @Test func timeoutCleansUpChildAfterLeaderExitsOnTERM() async throws {
        let root = try testDirectory()
        defer { cleanFixture(root) }
        let script = """
            trap 'exit 0' TERM
            \(startChild)
            /bin/sleep 10
            exit 0
            """
        let run = try Subprocess.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                     arguments: ["-c", script], directory: root,
                                     timeout: .milliseconds(750), stdout: { _ in })
        #expect(run.timedOut)
        #expect(run.status == 0)
        let child = try #require(childPID(in: root))
        #expect(try await waitForExit(child))
    }

    @Test func cancellingCLIStopsChildBeforeReturning() async throws {
        let root = try testDirectory()
        defer { cleanFixture(root) }
        let agent = try fixtureAgent(in: root, script: """
            trap 'exit 0' TERM
            \(startChild)
            /bin/sleep 10
            exit 0
            """)
        let handle = ActiveRunHandle(agentId: agent.id, roomId: UUID())
        let run = Task { await runFixture(agent, in: root, handle: handle) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while childPID(in: root) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        handle.cancel()
        let outcome = await run.value
        #expect(outcome.errorKind == .cancelled)
        let child = try #require(childPID(in: root))
        #expect(try await waitForExit(child))
    }

    @Test func cancellationDuringPipeDrainTargetsGroupWithoutLeader() async throws {
        let root = try testDirectory()
        defer { cleanFixture(root) }
        let script = """
            \(startChild)
            printf '%s\\n' "$$"
            exit 0
            """
        var leaderOutput = Data()
        var stoppedAfterLeaderExited = false
        let run = try Subprocess.run(executable: URL(fileURLWithPath: "/bin/sh"),
                                     arguments: ["-c", script], directory: root,
                                     isCancelled: {
            guard let leader = pid(in: leaderOutput), hasExited(leader) else { return false }
            stoppedAfterLeaderExited = true
            return true
        }, stdout: { leaderOutput.append($0) })
        #expect(stoppedAfterLeaderExited)
        #expect(!run.timedOut)
        let child = try #require(childPID(in: root))
        #expect(try await waitForExit(child))
    }

    struct DriverExit: Sendable {
        let completed: Bool
        let status: Int
        var reportsError = false
        var succeeded: Bool { completed && status == 0 && !reportsError }
    }

    @Test(arguments: [DriverExit(completed: true, status: 0), DriverExit(completed: false, status: 0),
                      DriverExit(completed: true, status: 42), DriverExit(completed: true, status: 0, reportsError: true)])
    func heldPipesOnlyAllowSuccessfulCompletedProtocol(_ fixture: DriverExit) async throws {
        let root = try testDirectory()
        defer { cleanFixture(root) }
        let completion = fixture.completed ? """
            printf '%s\\n' '{"event":"result","result":{"status":"OK"}}'
            """ : ""
        let error = fixture.reportsError ? """
            printf '%s\\n' '{"event":"error","message":"fixture error"}'
            """ : ""
        let agent = try fixtureAgent(in: root, script: """
            \(startChild)
            printf '%s\\n' '{"event":"step_update","step_update":{"step_type":"agent_response","text_delta":"hello"}}'
            \(completion)
            \(error)
            exit \(fixture.status)
            """)
        let handle = ActiveRunHandle(agentId: agent.id, roomId: UUID())
        let outcome = await runFixture(agent, in: root, handle: handle)
        #expect(outcome.finalText == "hello")
        #expect((outcome.errorKind == .none) == fixture.succeeded)
        let child = try #require(childPID(in: root))
        #expect(!hasExited(child))
        if fixture.succeeded {
            handle.cancel()
            try await Task.sleep(for: .milliseconds(1_400))
            #expect(!hasExited(child))
        }
    }

    private let startChild = """
        /bin/sh -c 'trap "" TERM; printf "%s\\n" "$$" > child.pid; exec /bin/sleep 12' &
        while [ ! -s child.pid ]; do /bin/sleep 0.01; done
        """

    private func fixtureAgent(in root: URL, script: String) throws -> AgentConfig {
        let executable = root.appendingPathComponent("fixture-agent")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var agent = AgentConfig.defaultRoster()[0]
        agent.driver = .agyCLI
        agent.binaryPath = executable.path
        return agent
    }

    private func runFixture(_ agent: AgentConfig, in root: URL, handle: ActiveRunHandle) async -> RunnerResult {
        await CLIRunner().run(agent: agent, prompt: "fixture", workingDirectory: root, sessionId: nil,
                              permissionMode: .turbo, handle: handle, onStreamDelta: { _ in }, onActivity: { _ in })
    }

    private func childPID(in root: URL) -> pid_t? {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("child.pid")) else { return nil }
        return pid(in: data)
    }

    private func pid(in data: Data) -> pid_t? {
        guard let pid = pid_t(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 1 else { return nil }
        return pid
    }

    private func hasExited(_ pid: pid_t) -> Bool {
        Darwin.kill(pid, 0) == -1 && errno == ESRCH
    }

    private func waitForExit(_ pid: pid_t) async throws -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(1))
        while !hasExited(pid), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return hasExited(pid)
    }

    private func cleanFixture(_ root: URL) {
        if let child = childPID(in: root), !hasExited(child) { Darwin.kill(child, SIGKILL) }
        try? FileManager.default.removeItem(at: root)
    }
}
