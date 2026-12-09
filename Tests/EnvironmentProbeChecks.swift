import Darwin
import Foundation

extension StabilityTests {
    func testShellEnvironmentReturnsAfterCompleteOutput() throws {
        let root = try fixture()
        let dotProfile = root.appendingPathComponent(".zprofile")
        let script = """
            export PATH="/crackcrew-fixture-bin:/usr/bin:/bin"
            /bin/sleep 5 &
            print -r -- "$!" > "$ZDOTDIR/fixture.pid"
            """
        try script.write(to: dotProfile, atomically: true, encoding: .utf8)

        let start = ContinuousClock.now
        let captured = EnvironmentResolver.captureShellEnvironment(environment: fixtureShellEnvironment(root))
        let elapsed = start.duration(to: .now)
        let pidFile = root.appendingPathComponent("fixture.pid")
        let pid = try require(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        check(pid > 1)
        defer { Darwin.kill(pid, SIGTERM) }
        checkEqual(captured["PATH"], "/crackcrew-fixture-bin:/usr/bin:/bin")
        checkEqual(Darwin.kill(pid, 0), 0)
        check(elapsed < .milliseconds(500))
    }

    func testShellEnvironmentHasTotalDeadline() throws {
        let root = try fixture()
        let dotProfile = root.appendingPathComponent(".zprofile")
        let script = """
            trap '' TERM
            export PATH="/crackcrew-incomplete-profile:$PATH"
            /bin/sleep 5
            """
        try script.write(to: dotProfile, atomically: true, encoding: .utf8)

        let start = ContinuousClock.now
        let captured = EnvironmentResolver.captureShellEnvironment(environment: fixtureShellEnvironment(root))
        let elapsed = start.duration(to: .now)
        check(captured.isEmpty)
        check(elapsed < .milliseconds(2_200))
    }

    private func fixtureShellEnvironment(_ root: URL) -> [String: String] {
        ["HOME": root.path, "ZDOTDIR": root.path, "PATH": "/usr/bin:/bin",
         "TERM": "dumb", "LANG": "en_US.UTF-8"]
    }
}
