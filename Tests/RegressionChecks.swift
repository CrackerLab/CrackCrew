import Foundation
import SQLite3

@main
@MainActor
final class StabilityTests {
    private var roots: [URL] = []

    static func main() async throws {
        let tests = StabilityTests()
        defer { tests.roots.forEach { try? FileManager.default.removeItem(at: $0) } }
        try tests.run("subprocess output and input", tests.testSubprocessDrainsOutputAndInputBeforeReturning)
        try tests.run("subprocess timeout", tests.testSubprocessTimeout)
        try tests.run("environment probe returns at the closing marker without stopping a background job",
                      tests.testShellEnvironmentReturnsAfterCompleteOutput)
        try tests.run("environment probe deadline includes termination and pipe cleanup",
                      tests.testShellEnvironmentHasTotalDeadline)
        try tests.run("host agent environment stays out of child processes",
                      tests.testHostAgentEnvironmentIsRemovedFromChildProcesses)
        try tests.run("round undo and preserving drafts", tests.testUndoDeletionAndPreserveUserDraft)
        try tests.run("overlapping edit conflict", tests.testUndoRefusesOverlappingEdit)
        try tests.run("manual Git history and one-time legacy undo import", tests.testUndoHistoryOwnership)
        try tests.run("checkpoint preserves Git stage and recovers stale and interrupted operations", tests.testCheckpointGitIsolationAndRecovery)
        try tests.run("checkpoint restores file types and preflights write permissions", tests.testCheckpointPathTypeAndPartialRecovery)
        try tests.run("checkpoint preserves case-only path renames", tests.testCheckpointPreservesCaseOnlyRenames)
        try tests.run("local skills and instructions", tests.testInfrastructureKeepsLocalSkillAndCustomInstructions)
        try tests.run("legacy import and incremental writes", tests.testRepositoryImportsLegacyAndPersistsIncrementalUpdates)
        try await tests.testGalaxyIncrementalDeleteAndRollback()
        print("PASS galaxy incremental delete and SQLite rollback")
        try await tests.testIncrementalEdgesMatchRebuild()
        print("PASS incremental graph matches full rebuild across token frequency change")
        try await tests.testGalaxyIndexesAndSearchesLongText()
        print("PASS galaxy startup rebuild, incremental update, and lexical search with long text")
        try await tests.testSameTimestampGalaxyEdit()
        print("PASS Galaxy reads changed files with unchanged timestamps")
        try await tests.testWorkspaceInventoryAndGalaxyLinks()
        print("PASS cached inventory tracks nested path changes and Galaxy resolves related rooms")
        tests.testWatchdogProgressGuard()
        print("PASS new progress supersedes an earlier Watchdog verdict")
        tests.testReviewDoesNotInterceptWorkspaceActions()
        print("PASS mixed review and workspace actions use the normal execution route")
        try await tests.testReviewEvidenceUsesActualChangedPaths()
        print("PASS review evidence uses exact change paths and scopes follow-up to the same subject")
        tests.testGalaxyEdgeIndexKeepsVisibleOrder()
        print("PASS galaxy edge selection order")
        tests.testGalaxyQuadtreeBuildsCoincidentStars()
        print("PASS immutable galaxy quadtree handles coincident and boundary stars")
        try await tests.testPartialCLIFailure()
        print("PASS CLI preserves partial output and reports failure")
        try await tests.testDriverEventContracts()
        print("PASS synthesized agy, Codex and OpenCode event contracts")
        try await tests.testFastCatalogIsPublishedWhileAnotherDriverIsBusy()
        print("PASS batch model discovery publishes ready catalogs before a slow driver")
        try tests.testWorkspacePermissions()
        print("PASS workspace sandbox read-only and automatic")
        try tests.testUsageAppendAndMigration()
        print("PASS usage imports old rows and retains more than 10,000 entries")
        try await tests.testRoomWorkflow()
        try await tests.testCheckpointCorrectConversation()
        print("PASS checkpoint rewinds the exact deletion-only conversation and preserves later messages")
        try await HandoffRegressionChecks.run()
        try await StorageDriverChecks.run()
    }

    private func run(_ name: String, _ block: () throws -> Void) rethrows {
        try block()
        print("PASS \(name)")
    }

    func testUndoHistoryOwnership() throws {
        for legacy in [false, true] {
            let root = try fixture()
            func git(_ arguments: [String]) throws {
                let command = try Subprocess.run(
                    executable: URL(fileURLWithPath: "/usr/bin/git"),
                    arguments: ["-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false"] + arguments,
                    directory: root, stdout: { _ in }
                )
                checkEqual(command.status, 0)
            }
            try git(["init", "-q"])
            try git(["config", "--local", "user.name", legacy ? "GlassCrew" : "Fixture"])
            try git(["config", "--local", "user.email", legacy ? "local@glasscrew.app" : "demo@example.invalid"])
            let file = root.appendingPathComponent("example.txt")
            for (body, label) in [("one", "init"), ("two", "after-demo"), ("three", "after-demo")] {
                try Data(body.utf8).write(to: file)
                try git(["add", "--", "example.txt"])
                try git(["commit", "-q", "-m", label])
            }
            let history = WorkspaceHistory(directory: root)
            checkEqual(history.hasUndo(), legacy)
            if legacy {
                try history.undo()
                checkEqual(try String(contentsOf: file, encoding: .utf8), "two")
                try history.undo()
                checkEqual(try String(contentsOf: file, encoding: .utf8), "one")
            }
            checkFalse(history.hasUndo())
            do {
                try history.undo()
                check(false)
            } catch WorkspaceHistory.Failure.noRound {}
            checkEqual(try String(contentsOf: file, encoding: .utf8), legacy ? "one" : "three")
        }
    }

    func testUsageAppendAndMigration() throws {
        let root = try fixture()
        let roomId = UUID()
        let old = (0..<10_000).map { index in
            UsageLedgerEntry(timestamp: Date(timeIntervalSince1970: Double(index)), roomId: roomId, roomTitle: "room",
                             agentId: "agent", agentName: "agent", driver: .customCLI, modelId: "fixture",
                             usage: TokenUsageSnapshot(totalTokens: 1), durationSeconds: 1)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let json = try encoder.encode(old)
        let legacyFile = root.appendingPathComponent("usage.json")
        try json.write(to: legacyFile)
        let repo = try CrewRepository(root: root)
        checkEqual(try repo.loadUsage().count, 10_000)
        var next = old[0]
        next.id = UUID()
        next.purpose = .watchdog
        next.usageReported = false
        try repo.appendUsage(next)
        try repo.appendUsage(next)
        let saved = try CrewRepository(root: root).loadUsage()
        checkEqual(saved.count, 10_001)
        checkEqual(saved.first?.id, old[0].id)
        checkEqual(saved.last?.purpose, .watchdog)
        checkEqual(saved.last?.usageReported, false)
        checkEqual(try Data(contentsOf: legacyFile), json)
    }

    func testSameTimestampGalaxyEdit() async throws {
        let workspace = WorkspaceManager(rootOverride: try fixture())
        let room = TaskRoom(title: "draft", folderName: "draft")
        let directory = workspace.roomDirectory(for: room)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let document = directory.appendingPathComponent("draft.txt")
        let engine = GalaxyRAGEngine(workspace: workspace)
        for (text, paths) in [("alpha text", Set<String>()), ("bravo text", [directory.path as String])] {
            try Data(text.utf8).write(to: document, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                                  ofItemAtPath: document.path)
            let snapshot = await engine.rebuildIndexAsync(rooms: [room], changedRoomIDs: [room.id], invalidatedPaths: paths)
            checkEqual(snapshot.nodes.first(where: { $0.title == "draft.txt" })?.summary, text)
        }
    }

    func testFastCatalogIsPublishedWhileAnotherDriverIsBusy() async throws {
        let root = try fixture()
        let marker = root.appendingPathComponent("continue")
        let driver = root.appendingPathComponent("slow-agy")
        let quickDriver = root.appendingPathComponent("quick-opencode")
        let script = """
        #!/bin/sh
        while [ ! -f "$(dirname "$0")/continue" ]; do /bin/sleep 0.05; done
        printf '%s\\n' 'agy-catalog-fixture'
        """
        try Data(script.utf8).write(to: driver)
        try Data("#!/bin/sh\nprintf '%s\\n' 'fixture/catalog'\n".utf8).write(to: quickDriver)
        for executable in [driver, quickDriver] {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }
        defer { try? Data().write(to: marker) }

        let store = OrchestratorStore()
        try await waitUntil { !store.isLoadingData }
        var slow = AgentConfig.defaultRoster()[0]
        slow.driver = .agyCLI
        slow.binaryPath = driver.path
        var quick = slow
        quick.driver = .opencodeCLI
        quick.binaryPath = quickDriver.path
        store.agents = [slow, quick]

        store.refreshModelCatalogsInBackground(forceRefresh: true)
        try await waitUntil { store.modelCatalogs[.opencodeCLI]?.options.first?.id == "fixture/catalog" }
        checkEqual(store.modelCatalogs[.agyCLI]?.isLoading, true)
        try Data().write(to: marker)
        try await waitUntil { store.modelCatalogs[.agyCLI]?.options.first?.id == "agy-catalog-fixture" }
    }

    @MainActor func testRoomWorkflow() async throws {
        check(ProcessInfo.processInfo.environment["CRACKCREW_SKIP_AUTOMATIC_DISCOVERY"] == "1")
        let store = OrchestratorStore()
        try await waitUntil { !store.isLoadingData }
        var one = AgentConfig.defaultRoster()[0]
        one.id = "one"
        one.handle = "one"
        one.driver = .customCLI
        one.customCommandTemplate = "printf '%s\\n' 请补充资料"
        var two = one
        two.id = "two"
        two.handle = "two"
        store.agents = [one, two]
        store.activeOrchestratorId = one.id
        store.selectPermissionMode(.safe)
        let a = store.createNewRoom(title: "fixture A", customMemberIds: [one.id, two.id])
        store.rooms[0].hasAutoTitled = true
        store.sendUserMessage("@one 汇总材料，@two 每隔1小时定时巡检")
        let proposal = try require(store.pendingWatchdogProposal)
        store.stopCurrentRoomRuns()
        let b = store.createNewRoom(title: "fixture B", customMemberIds: [one.id, two.id])
        store.rooms[0].hasAutoTitled = true
        check(store.pendingWatchdogProposal == nil)
        store.confirmWatchdogProposal(proposal)
        check(store.rooms.first(where: { $0.id == a.id })?.watchdog?.isEnabled == true)
        check(store.currentRoom?.watchdog == nil)
        store.stopWatchdog(roomId: a.id)
        let step = TaskTodoItem(title: "提交完整报告", status: .inProgress, assigneeHandle: one.handle)
        store.rooms[0].todos = [step]
        store.sendUserMessage("@one 请先告诉我还有哪些资料需要提供")
        try await waitUntil { !store.anyAgentBusyInCurrentRoom }
        checkEqual(store.currentRoom?.todos, [step])
        store.agents[0].customCommandTemplate = "printf '%s\\n' '[[TODO-DONE: \(step.id.uuidString)]]'"
        store.dispatchTodoItem(step, in: b.id)
        try await waitUntil { !store.anyAgentBusyInCurrentRoom }
        checkEqual(store.currentRoom?.todos?.first?.id, step.id)
        checkEqual(store.currentRoom?.todos?.first?.status, .done)
        print("PASS room-bound Watchdog and Todo completion")

        let c = store.createNewRoom(title: "fixture C", customMemberIds: [one.id, two.id])
        store.rooms[0].hasAutoTitled = true
        store.agents[0].customCommandTemplate = "printf '%s\\n' 'step 1 done' '[[NEXT: @two | finish step 2]]'"
        store.sendUserMessage("请分两步完成：\n1. 让 @one 起草初稿\n2. 让 @two 审校定稿")
        checkEqual(store.currentRoom?.todos?.count, 2)
        let secondStep = try require(store.currentRoom?.todos?.last)
        store.agents[1].customCommandTemplate = "printf '%s\\n' 'step 2 done' '[[TODO-DONE: \(secondStep.id.uuidString)]]'"
        try await waitUntil { !store.anyAgentBusyInCurrentRoom }
        let twoReplies = (store.currentRoom?.messages ?? []).filter { $0.agentId == two.id }
        checkEqual(twoReplies.count, 1)
        // Dispatch starts step 1. Only step 2 has supplied an explicit completion.
        checkEqual(store.currentRoom?.todos?.map(\.status), [.inProgress, .done])
        store.dismissRoomTodos(in: c.id)
        try await Task.sleep(for: .milliseconds(150))
        let clearedDiskTodo = await WorkspaceManager.shared.readWorkspaceTodoAsync(in: try require(store.currentRoom))
        check(clearedDiskTodo == nil)
        store.deleteRoom(c)
        store.selectRoom(b.id)
        print("PASS multi-mention relay dedup, immediate Todo, and clean Todo dismissal")

        store.rooms[0].messages = (0..<24).map { index in
            ChatMessage(senderType: .user, senderName: "Tester",
                        content: (index == 0 ? "EARLIEST_CONSTRAINT" : "") + String(repeating: "文x", count: 800))
        }
        store.rooms[0].compressedUpToCount = -1
        let initialMetrics = store.currentRoomContextMetrics
        checkEqual(initialMetrics.activeMessageCount, 24)
        checkEqual(store.currentRoomContextMetrics, initialMetrics)
        store.rooms[0].messages[1].content += "补充了一个实际约束"
        check(store.currentRoomContextMetrics.estimatedTokens > initialMetrics.estimatedTokens)
        print("PASS context statistics cache and invalid legacy cursor")
        store.rooms[0].compressedUpToCount = 24
        store.rooms[0].agentSessions = [one.id: "previous-session"]
        store.agents[0].customCommandTemplate = "printf failed; exit 1"
        store.compressCurrentRoomContext()
        try await waitUntil { !store.anyAgentBusyInCurrentRoom }
        check(store.currentRoom?.verifiedCompressionThrough == nil)
        checkEqual(store.currentRoom?.agentSessions[one.id], "previous-session")
        store.agents[0].customCommandTemplate = "case {{prompt}} in *EARLIEST_CONSTRAINT*) printf EARLIEST_CONSTRAINT;; *) printf missing;; esac"
        store.compressCurrentRoomContext()
        try await waitUntil { !store.anyAgentBusyInCurrentRoom }
        let brief = await WorkspaceManager.shared.readWorkspaceBriefAsync(in: try require(store.currentRoom))
        checkEqual(brief, "EARLIEST_CONSTRAINT")
        checkEqual(store.currentRoom?.verifiedCompressionThrough, 24)
        check(store.currentRoom?.agentSessions.isEmpty == true)
        check(store.usageEntries.contains { $0.purpose == .compression && $0.usageReported == false })
        await store.prepareToQuit()
        print("PASS compaction covers early messages and preserves sessions on failure")
    }

    @MainActor private func waitUntil(_ predicate: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
        check(predicate())
    }

    func testPartialCLIFailure() async throws {
        let root = try fixture()
        var agent = AgentConfig.defaultRoster()[0]
        agent.driver = .customCLI
        agent.customCommandTemplate = "printf '%s\\n' partial; exit 42"
        let result = await CLIRunner.shared.run(agent: agent, prompt: "fixture", workingDirectory: root, sessionId: nil,
                                               permissionMode: .turbo, handle: ActiveRunHandle(agentId: agent.id, roomId: UUID()),
                                               onStreamDelta: { _ in }, onActivity: { _ in })
        checkEqual(result.finalText, "partial")
        check(result.errorKind != .none)
    }

    func testDriverEventContracts() async throws {
        let fixtures: [(DriverType, String)] = [
            (.agyCLI, """
                {"event":"step_update","step_update":{"conversation_id":"fixture-session","step_type":"agent_response","text_delta":"hello"}}
                {"event":"result","result":{"status":"OK","usage":{"input_tokens":12,"output_tokens":3}}}
                """),
            (.codexCLI, """
                {"type":"thread.started","thread_id":"fixture-session"}
                {"type":"item.completed","item":{"id":"message","type":"agent_message","text":"hello"}}
                {"type":"turn.completed","usage":{"input_tokens":12,"output_tokens":3}}
                """),
            (.opencodeCLI, """
                {"type":"step_start","sessionID":"fixture-session"}
                {"type":"text","part":{"type":"text","text":"hello"}}
                {"type":"step_finish","part":{"reason":"stop","tokens":{"input":10,"output":3,"cache":{"read":2}}}}
                """)
        ]
        let root = try fixture()
        for (driver, events) in fixtures {
            let executable = root.appendingPathComponent(driver.rawValue)
            let script = """
                #!/bin/sh
                printf '%s\\n' '\(events)'
                """
            try Data(script.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
            var agent = AgentConfig.defaultRoster()[0]
            agent.driver = driver
            agent.binaryPath = executable.path
            let result = await CLIRunner.shared.run(agent: agent, prompt: "fixture", workingDirectory: root, sessionId: nil,
                                                   permissionMode: .safe, handle: ActiveRunHandle(agentId: agent.id, roomId: UUID()),
                                                   onStreamDelta: { _ in }, onActivity: { _ in })
            if result.errorKind != .none {
                throw LocalSQLite.Failure(message: "\(driver.rawValue): \(result.errorMessage ?? "fixture failed")")
            }
            checkEqual(result.sessionId, "fixture-session")
            checkEqual(result.finalText, "hello")
            checkEqual(result.usage?.inputTokens, 12)
            checkEqual(result.usage?.outputTokens, 3)
        }

        // Verify Subprocess sets canonical PWD & strips OLDPWD/INIT_CWD/GIT_* hijacking env vars
        var pwdOutput = Data()
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let pwdRun = try Subprocess.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf '%s|%s|%s|%s' \"$PWD\" \"${OLDPWD:-unset}\" \"${INIT_CWD:-unset}\" \"${GIT_DIR:-unset}\""],
            directory: root,
            environment: [
                "PATH": "/bin:/usr/bin",
                "PWD": "/tmp/stale-dir",
                "OLDPWD": "/tmp/old-dir",
                "INIT_CWD": "/tmp/init-dir",
                "GIT_DIR": "/tmp/stale.git"
            ],
            stdout: { pwdOutput.append($0) }
        )
        checkEqual(pwdRun.status, 0)
        checkEqual(String(decoding: pwdOutput, as: UTF8.self), "\(canonicalRoot.path)|unset|unset|unset")

        // Verify OpenCode reasoning stream populates thinkingText
        let thinkExec = root.appendingPathComponent("opencode-thinking")
        let thinkEvents = """
            {"type":"step_start","sessionID":"think-session"}
            {"type":"reasoning","part":{"id":"r1","type":"reasoning","text":"checking files first"}}
            {"type":"text","part":{"type":"text","text":"all clear"}}
            {"type":"step_finish","part":{"reason":"stop","tokens":{"input":10,"output":2,"reasoning":6,"cache":{"read":0}}}}
            """
        try Data("#!/bin/sh\nprintf '%s\\n' '\(thinkEvents)'\n".utf8).write(to: thinkExec)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: thinkExec.path)
        var thinkAgent = AgentConfig.defaultRoster()[0]
        thinkAgent.driver = .opencodeCLI
        thinkAgent.binaryPath = thinkExec.path
        let thinkRes = await CLIRunner.shared.run(agent: thinkAgent, prompt: "fixture", workingDirectory: root, sessionId: nil,
                                                  permissionMode: .turbo, handle: ActiveRunHandle(agentId: thinkAgent.id, roomId: UUID()),
                                                  onStreamDelta: { _ in }, onActivity: { _ in })
        checkEqual(thinkRes.finalText, "all clear")
        checkEqual(thinkRes.thinkingText, "checking files first")
        checkEqual(thinkRes.usage?.thinkingTokens, 6)

        // Verify OpenCode permission-denied tool error with exit code 0 & empty text is NOT swallowed as success
        let deniedExec = root.appendingPathComponent("opencode-denied")
        let deniedEvents = """
            {"type":"step_start","sessionID":"denied-session"}
            {"type":"tool","part":{"type":"tool","tool":"read","state":{"status":"error","error":"The user rejected permission to use this specific tool call."}}}
            {"type":"step_finish","part":{"reason":"tool-calls"}}
            """
        try Data("#!/bin/sh\nprintf '%s\\n' '\(deniedEvents)'\n".utf8).write(to: deniedExec)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: deniedExec.path)
        var deniedAgent = AgentConfig.defaultRoster()[0]
        deniedAgent.driver = .opencodeCLI
        deniedAgent.binaryPath = deniedExec.path
        let deniedRes = await CLIRunner.shared.run(agent: deniedAgent, prompt: "fixture", workingDirectory: root, sessionId: nil,
                                                   permissionMode: .turbo, handle: ActiveRunHandle(agentId: deniedAgent.id, roomId: UUID()),
                                                   onStreamDelta: { _ in }, onActivity: { _ in })
        check(deniedRes.errorKind != .none)

        // Verify legacy minimal JSON blobs decode cleanly across schema evolution (never keyNotFound!)
        let legacyStateJSON = """
        {
          "agents": [{"id": "neon", "name": "Neon", "handle": "neon", "driver": "agy_cli"}],
          "activeOrchestratorId": "neon",
          "rooms": [{
            "id": "11111111-1111-1111-1111-111111111111",
            "title": "Legacy Room",
            "folderName": "legacy-room",
            "messages": [{
              "senderType": "agent",
              "senderName": "Neon",
              "content": "legacy hello"
            }]
          }]
        }
        """
        let decodedLegacy = try JSONDecoder().decode(PersistedAppState.self, from: Data(legacyStateJSON.utf8))
        checkEqual(decodedLegacy.rooms.count, 1)
        checkEqual(decodedLegacy.rooms[0].messages.first?.content, "legacy hello")
        checkEqual(decodedLegacy.maxAutoHops, 3)

        // Verify multi-step creation prompts containing "复核" are NOT hijacked as read-only explicit reviews
        let roster = AgentConfig.defaultRoster()
        let ds = try require(roster.first(where: { $0.handle == "deepseek" }))
        let neon = try require(roster.first(where: { $0.handle == "neon" }))
        let gpt = try require(roster.first(where: { $0.handle == "gpt" }))
        let multiStepReviewPrompt = "帮我分三步做一份方案：\n1. 让 @deepseek 起草 draft.md\n2. 由 @neon 合并 launch.md\n3. 让 @gpt 复核并直接修订 launch.md"
        let (multiMatch, pureReview) = await MainActor.run {
            (
                WatchdogService.detectExplicitReview(in: multiStepReviewPrompt, mentionedAgents: [ds, neon, gpt], allAgents: roster, recentMessages: []),
                WatchdogService.detectExplicitReview(in: "@gpt 请审查 @neon 刚才的方案", mentionedAgents: [gpt, neon], allAgents: roster, recentMessages: [])
            )
        }
        check(multiMatch == nil)
        checkEqual(pureReview?.supervisor.id, gpt.id)
        checkEqual(pureReview?.target?.id, neon.id)
    }

    func testWorkspacePermissions() throws {
        let root = try fixture()
        let room = root.appendingPathComponent("room")
        try FileManager.default.createDirectory(at: room, withIntermediateDirectories: true)
        for mode: ExecutionPermissionMode in [.safe, .auto] {
            let profile = try require(WorkspaceSandbox.profile(mode: mode, directory: room, driver: .customCLI, environment: [:]))
            let result = try Subprocess.run(executable: WorkspaceSandbox.executable,
                                           arguments: ["-p", profile, "/usr/bin/touch", room.appendingPathComponent("file").path],
                                           directory: room, stdout: { _ in })
            checkEqual(result.status == 0, mode == .auto)
        }
    }
    func testSubprocessDrainsOutputAndInputBeforeReturning() throws {
        let input = Data(repeating: 65, count: 700_000)
        var stdout = Data()
        var stderr = Data()
        let result = try Subprocess.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "head -c 850000 /dev/zero; head -c 600000 /dev/zero >&2; /bin/cat"],
            input: input, timeout: .seconds(8), stdout: { stdout.append($0) }, stderr: { stderr.append($0) }
        )
        checkEqual(result.status, 0)
        checkFalse(result.timedOut)
        checkFalse(result.outputTruncated)
        checkEqual(stdout.count, 1_550_000)
        checkEqual(stdout.suffix(input.count), input)
        checkEqual(stderr.count, 600_000)
    }

    func testSubprocessTimeout() throws {
        let result = try Subprocess.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["20"],
                                        timeout: .milliseconds(100), stdout: { _ in })
        check(result.timedOut)
        check(result.status != 0)
    }

    func testUndoDeletionAndPreserveUserDraft() throws {
        let root = try fixture()
        let tracked = root.appendingPathComponent("previous.txt")
        try Data("previous round".utf8).write(to: tracked)
        let history = WorkspaceHistory(directory: root)
        let round = try history.begin()
        try FileManager.default.removeItem(at: tracked)
        let created = root.appendingPathComponent("new.txt")
        try Data("new artifact".utf8).write(to: created)
        let changes = try history.finish(round)
        checkEqual(Set(changes.map(\.path)), ["previous.txt", "new.txt"])
        check(changes.contains { $0.path == "previous.txt" && $0.isDeletion })
        let preview = try history.previewUndo()
        check(preview.contains { $0.path == "previous.txt" && $0.kind == .deleted })
        check(preview.contains { $0.path == "new.txt" && $0.kind == .added })

        let personal = root.appendingPathComponent("personal.txt")
        try Data("draft".utf8).write(to: personal)
        check(history.hasUndo())
        try history.undo()
        checkEqual(try String(contentsOf: tracked, encoding: .utf8), "previous round")
        checkFalse(FileManager.default.fileExists(atPath: created.path))
        checkEqual(try String(contentsOf: personal, encoding: .utf8), "draft")
        checkFalse(history.hasUndo())
    }

    func testUndoRefusesOverlappingEdit() throws {
        let root = try fixture()
        let file = root.appendingPathComponent("work.txt")
        try Data("before".utf8).write(to: file)
        let history = WorkspaceHistory(directory: root)
        let round = try history.begin()
        try Data("agent".utf8).write(to: file)
        _ = try history.finish(round)
        try Data("user".utf8).write(to: file)
        do {
            try history.undo()
            fatalError("overlapping edit was restored")
        } catch WorkspaceHistory.Failure.conflicts {
            // The user's later edit takes precedence.
        }
        checkEqual(try String(contentsOf: file, encoding: .utf8), "user")
    }

    func testInfrastructureKeepsLocalSkillAndCustomInstructions() throws {
        let workspace = WorkspaceManager(rootOverride: try fixture())
        let room = TaskRoom(title: "本地技能", folderName: "room")
        let dir = workspace.roomDirectory(for: room)
        let skill = dir.appendingPathComponent(".agents/skills/local/SKILL.md")
        try FileManager.default.createDirectory(at: skill.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("local skill".utf8).write(to: skill)
        let agents = dir.appendingPathComponent("AGENTS.md")
        try Data("custom instructions".utf8).write(to: agents)
        workspace.syncRoomInfrastructure(at: dir, agents: [])
        workspace.syncRoomInfrastructure(at: dir, agents: [])
        checkEqual(try String(contentsOf: skill, encoding: .utf8), "local skill")
        checkEqual(try String(contentsOf: agents, encoding: .utf8), "custom instructions")
    }

    func testRepositoryImportsLegacyAndPersistsIncrementalUpdates() throws {
        let root = try fixture()
        var room = TaskRoom(title: "旧任务", folderName: "legacy-room")
        room.messages = [.init(senderType: .user, senderName: "我", content: "第一轮")]
        room.agentSessions["agent"] = "legacy-session"
        var state = PersistedAppState(agents: [], activeOrchestratorId: "agent", maxAutoHops: 5, rooms: [room],
                                      selectedRoomId: room.id, defaultCrewIds: nil, permissionMode: nil)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let legacy = try encoder.encode(state)
        let json = root.appendingPathComponent("state.json")
        try legacy.write(to: json)
        let repo = try CrewRepository(root: root)
        checkEqual(try repo.loadState()?.rooms.first?.agentSessions["agent"], "legacy-session")
        checkEqual(try repo.loadUsage().count, 0)
        try repo.saveState(state)
        state.rooms[0].messages.append(.init(senderType: .agent, agentId: "agent", senderName: "AI", content: "第二轮"))
        try repo.saveState(state)

        let reopened = try CrewRepository(root: root)
        let loaded = try require(reopened.loadState())
        checkEqual(loaded.rooms.map(\.id), [room.id])
        checkEqual(loaded.rooms[0].messages.map(\.content), ["第一轮", "第二轮"])
        checkEqual(try Data(contentsOf: json), legacy)
        try reopened.saveState(PersistedAppState(agents: [], activeOrchestratorId: "agent", maxAutoHops: 5,
                                                 rooms: [], selectedRoomId: nil, defaultCrewIds: nil, permissionMode: nil))
        check(try reopened.loadState()?.rooms.isEmpty == true)
    }

    func testGalaxyIncrementalDeleteAndRollback() async throws {
        let root = try fixture()
        let workspace = WorkspaceManager(rootOverride: root)
        let a = TaskRoom(title: "Room Alpha", folderName: "alpha")
        let b = TaskRoom(title: "Room Beta", folderName: "beta")
        let fm = FileManager.default
        for room in [a, b] {
            try fm.createDirectory(at: workspace.roomDirectory(for: room), withIntermediateDirectories: true)
        }
        let file = workspace.roomDirectory(for: a).appendingPathComponent("report.md")
        try Data("Solar project 阳光年度计划".utf8).write(to: file)
        let galaxy = GalaxyRAGEngine(workspace: workspace)
        let original = await galaxy.rebuildIndexAsync(rooms: [a, b])
        check(original.nodes.contains { $0.title == "report.md" })
        let db = try LocalSQLite(url: root.appendingPathComponent("galaxy.db"))
        try db.run("CREATE TRIGGER test_failure BEFORE INSERT ON nodes BEGIN SELECT RAISE(ABORT, 'test write'); END")
        let replacement = workspace.roomDirectory(for: a).appendingPathComponent("replacement.md")
        try Data("replacement".utf8).write(to: replacement)
        let failed = await galaxy.rebuildIndexAsync(rooms: [a, b], changedRoomIDs: [a.id])
        checkEqual(failed.nodes, original.nodes)
        checkEqual(failed.edges, original.edges)
        try db.run("DROP TRIGGER test_failure")
        try fm.removeItem(at: file)
        let next = await galaxy.rebuildIndexAsync(rooms: [a, b], changedRoomIDs: [a.id])
        checkFalse(next.nodes.contains { $0.title == "report.md" })
        check(next.nodes.contains { $0.title == "replacement.md" })
        check(next.nodes.contains { $0.title == b.title })
    }

    func testGalaxyEdgeIndexKeepsVisibleOrder() {
        let edges = [GalaxyEdge(sourceId: "b", targetId: "a", weight: 1, relation: "a"),
                     GalaxyEdge(sourceId: "b", targetId: "c", weight: 1, relation: "b"),
                     GalaxyEdge(sourceId: "a", targetId: "b", weight: 1, relation: "c")]
        let index = GalaxyEdgeIndex(edges: edges)
        checkEqual(index.visible(["a", "b"]), [edges[0], edges[2]])
        checkEqual(index.incident(to: "a"), [edges[0], edges[2]])
    }

    func testGalaxyQuadtreeBuildsCoincidentStars() {
        let bounds = GalaxyQuadtree.Rect(minX: -20, minY: -20, maxX: 20, maxY: 20)
        func node(_ id: String, x: Double, y: Double, importance: Double) -> GalaxyNode {
            GalaxyNode(id: id, kind: .doc, title: id, summary: "", roomId: nil, filePath: nil,
                       clusterId: "", clusterLabel: "", posX: x, posY: y, importance: importance,
                       updatedAt: .distantPast, degree: 0)
        }
        let overlapping = (0..<40).map { node("overlap-\($0)", x: 0, y: 0, importance: Double($0)) }
        let corner = node("corner", x: 20, y: 20, importance: 0)
        let outside = node("outside", x: 21, y: 21, importance: 100)
        let tree = GalaxyQuadtree(bounds: bounds, capacity: 4, nodes: overlapping + [corner, outside])
        let center = GalaxyQuadtree.Rect(minX: 0, minY: 0, maxX: 0, maxY: 0)
        checkEqual(tree.query(in: center, limit: 3).map(\.id), ["overlap-39", "overlap-38", "overlap-37"])
        checkEqual(Set(tree.query(in: bounds, limit: 100).map(\.id)), Set(overlapping.map(\.id) + ["corner"]))
        check(tree.query(in: bounds, limit: 0).isEmpty)
    }

    func testGalaxyIndexesAndSearchesLongText() async throws {
        let workspace = WorkspaceManager(rootOverride: try fixture())
        let room = TaskRoom(title: "历史项目", folderName: "history")
        let directory = workspace.roomDirectory(for: room)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let longWords = (0..<48).map { "archive\($0)term" }
        let richDocument = directory.appendingPathComponent("project-notes.md")
        try Data(("历史工作记录 " + longWords.joined(separator: " ")).utf8).write(to: richDocument)
        try Data("nebulafinder".utf8).write(to: directory.appendingPathComponent("before-limit.md"))
        try Data("taillexicon".utf8).write(to: directory.appendingPathComponent("after-limit.md"))

        let galaxy = GalaxyRAGEngine(workspace: workspace)
        let startup = await galaxy.rebuildIndexAsync(rooms: [room])
        check(startup.nodes.contains { $0.title == "project-notes.md" })
        let db = try LocalSQLite(url: workspace.rootURL.appendingPathComponent("galaxy.db"))
        var indexedTerms = 0
        try db.rows("SELECT tokens FROM nodes_fts WHERE title = ?", [.text("project-notes.md")]) { row in
            guard let value = sqlite3_column_text(row, 0) else { return }
            indexedTerms = Set(String(cString: value).split(separator: " ")).count
        }
        check(indexedTerms > 25)

        try Data(("变更后的工作记录 " + longWords.reversed().joined(separator: " ")).utf8)
            .write(to: richDocument, options: .atomic)
        let updated = await galaxy.rebuildIndexAsync(rooms: [room], changedRoomIDs: [room.id])
        check(updated.nodes.contains { $0.title == "project-notes.md" && $0.summary.contains("archive47term") })

        let repeated = Array(repeating: "conference", count: 32)
        let query = (repeated + ["amber", "garden", "budget", "coffee", "planet", "market", "nebulafinder", "taillexicon"] + longWords)
            .joined(separator: " ")
        let hits = await galaxy.searchAsync(query: query, limit: 20)
        let lexical = hits.filter { $0.matchSource == "精准+语义" || $0.matchSource == "关键词命中" }
        check(lexical.contains { $0.node.title == "before-limit.md" })
        checkFalse(lexical.contains { $0.node.title == "after-limit.md" })
    }

    func testIncrementalEdgesMatchRebuild() async throws {
        let workspace = WorkspaceManager(rootOverride: try fixture())
        let room = TaskRoom(title: "Operations", folderName: "operations")
        let directory = workspace.roomDirectory(for: room)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for index in 0..<330 {
            let content = index < 80 ? "Conference budget circuit annual planning \(index)" : "Expenses supply staff inventory \(index)"
            try Data(content.utf8).write(to: directory.appendingPathComponent("report-\(index).md"))
        }
        let incremental = GalaxyRAGEngine(workspace: workspace)
        _ = await incremental.rebuildIndexAsync(rooms: [room])
        let updatedFile = directory.appendingPathComponent("report-81.md")
        let updatedText = "Conference circuit agenda commercial research"
        try Data(updatedText.utf8).write(to: updatedFile, options: .atomic)
        let result = await incremental.rebuildIndexAsync(rooms: [room], changedRoomIDs: [room.id],
                                                         invalidatedPaths: [updatedFile.path])
        let clean = GalaxyRAGEngine(workspace: workspace)
        let rebuilt = await clean.rebuildIndexAsync(rooms: [room])
        checkEqual(result.nodes.first { $0.title == "report-81.md" }?.summary, updatedText)
        checkEqual(result.edges.count, rebuilt.edges.count)
        for (incrementalEdge, rebuiltEdge) in zip(result.edges, rebuilt.edges) {
            checkEqual(incrementalEdge.sourceId, rebuiltEdge.sourceId)
            checkEqual(incrementalEdge.targetId, rebuiltEdge.targetId)
            checkEqual(incrementalEdge.relation, rebuiltEdge.relation)
            // Accelerate computes weights in Float. Full and incremental rebuilds may differ by a few ULPs.
            guard abs(incrementalEdge.weight - rebuiltEdge.weight) <= 1e-6 else {
                throw LocalSQLite.Failure(
                    message: "Edge weight diverged for \(incrementalEdge.sourceId) → \(incrementalEdge.targetId): \(incrementalEdge.weight) vs \(rebuiltEdge.weight)"
                )
            }
        }
    }

    func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("crackcrew-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }
}


func check(_ condition: Bool, line: UInt = #line) {
    guard condition else {
        FileHandle.standardError.write(Data("Check failed at line \(line)\n".utf8))
        exit(1)
    }
}

func checkFalse(_ condition: Bool, line: UInt = #line) {
    check(!condition, line: line)
}

func checkEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
    guard actual == expected else {
        FileHandle.standardError.write(Data("Expected \(expected), got \(actual) at line \(line)\n".utf8))
        exit(1)
    }
}

func require<T>(_ value: T?, line: UInt = #line) throws -> T {
    guard let value else { throw LocalSQLite.Failure(message: "Missing value at line \(line)") }
    return value
}
