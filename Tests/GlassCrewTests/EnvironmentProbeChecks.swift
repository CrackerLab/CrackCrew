import Darwin
import Foundation
import Testing
@testable import GlassCrewCore

extension StabilityTests {
    @Test func testHostAgentEnvironmentIsRemovedFromChildProcesses() throws {
        let root = try fixture()
        let hostKeys = [
            "ANTIGRAVITY_AGENT", "ANTIGRAVITY_CONVERSATION_ID", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT",
            "CODEX_THREAD_ID", "CODEX_CI", "CODEX_SANDBOX"
        ]
        var launchEnvironment = fixtureShellEnvironment(root)
        let codexHome = root.appendingPathComponent("codex-home").path
        launchEnvironment["CODEX_HOME"] = codexHome
        launchEnvironment["OPENAI_API_KEY"] = "fixture-key"
        launchEnvironment["HTTP_PROXY"] = "http://proxy.example.invalid:8080"
        for key in hostKeys { launchEnvironment[key] = "launcher-fixture" }

        for directory in [nil, root] {
            var output = Data()
            let result = try Subprocess.run(executable: URL(fileURLWithPath: "/usr/bin/env"), arguments: ["-0"],
                                            directory: directory, environment: launchEnvironment,
                                            stdout: { output.append($0) })
            checkEqual(result.status, 0)
            let entries = String(decoding: output, as: UTF8.self).split(separator: "\0")
            for key in hostKeys { checkFalse(entries.contains { $0.hasPrefix("\(key)=") }) }
            check(entries.contains("CODEX_HOME=\(codexHome)"))
        }

        var profile = [
            "export CODEX_PROFILE_INHERITED=\"${CODEX_THREAD_ID-unset}\"",
            "export PATH=\"/crackcrew-fixture-bin:/usr/bin:/bin\"",
            "export OPENAI_API_KEY=profile-fixture-key"
        ]
        profile += hostKeys.map { "export \($0)=profile-fixture" }
        try profile.joined(separator: "\n").write(to: root.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)

        let resolved = EnvironmentResolver.buildEnvironment(launchEnvironment: launchEnvironment)
        for key in hostKeys { checkEqual(resolved[key], nil) }
        checkEqual(resolved["CODEX_PROFILE_INHERITED"], "unset")
        checkEqual(resolved["CODEX_HOME"], codexHome)
        checkEqual(resolved["HTTP_PROXY"], launchEnvironment["HTTP_PROXY"])
        checkEqual(resolved["OPENAI_API_KEY"], "profile-fixture-key")
        check(resolved["PATH"]?.split(separator: ":").contains("/crackcrew-fixture-bin") == true)
    }

    @Test func testShellEnvironmentReturnsAfterCompleteOutput() throws {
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

    @Test func testShellEnvironmentHasTotalDeadline() throws {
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
