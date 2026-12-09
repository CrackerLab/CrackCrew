import Foundation
import SQLite3

@main
final class StabilityTests {
    private var roots: [URL] = []

    static func main() async throws {
        let tests = StabilityTests()
        defer { tests.roots.forEach { try? FileManager.default.removeItem(at: $0) } }
        try tests.run("subprocess output and input", tests.testSubprocessDrainsOutputAndInputBeforeReturning)
        try tests.run("subprocess timeout", tests.testSubprocessTimeout)
        try tests.run("round undo and preserving drafts", tests.testUndoDeletionAndPreserveUserDraft)
        try tests.run("overlapping edit conflict", tests.testUndoRefusesOverlappingEdit)
        try tests.run("local skills and instructions", tests.testInfrastructureKeepsLocalSkillAndCustomInstructions)
        try tests.run("legacy import and incremental writes", tests.testRepositoryImportsLegacyAndPersistsIncrementalUpdates)
        try await tests.testGalaxyIncrementalDeleteAndRollback()
        print("PASS galaxy incremental delete and SQLite rollback")
        try await tests.testIncrementalEdgesMatchRebuild()
        print("PASS incremental graph matches full rebuild across token frequency change")
        try await tests.testGalaxyIndexesAndSearchesLongText()
        print("PASS galaxy startup rebuild, incremental update, and lexical search with long text")
        tests.testGalaxyEdgeIndexKeepsVisibleOrder()
        print("PASS galaxy edge selection order")
        try await tests.testPartialCLIFailure()
        print("PASS CLI preserves partial output and reports failure")
        try tests.testWorkspacePermissions()
        print("PASS workspace sandbox read-only and automatic")
    }

    private func run(_ name: String, _ block: () throws -> Void) rethrows {
        try block()
        print("PASS \(name)")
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
        try Data("Conference circuit agenda commercial research".utf8)
            .write(to: directory.appendingPathComponent("report-81.md"), options: .atomic)
        let result = await incremental.rebuildIndexAsync(rooms: [room], changedRoomIDs: [room.id])
        let clean = GalaxyRAGEngine(workspace: workspace)
        let rebuilt = await clean.rebuildIndexAsync(rooms: [room])
        checkEqual(result.edges, rebuilt.edges)
    }

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("crackcrew-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        roots.append(root)
        return root
    }
}


private func check(_ condition: Bool, line: UInt = #line) {
    guard condition else {
        FileHandle.standardError.write(Data("Check failed at line \(line)\n".utf8))
        exit(1)
    }
}

private func checkFalse(_ condition: Bool, line: UInt = #line) {
    check(!condition, line: line)
}

private func checkEqual<T: Equatable>(_ actual: T, _ expected: T, line: UInt = #line) {
    guard actual == expected else {
        FileHandle.standardError.write(Data("Expected \(expected), got \(actual) at line \(line)\n".utf8))
        exit(1)
    }
}

private func require<T>(_ value: T?, line: UInt = #line) throws -> T {
    guard let value else { throw LocalSQLite.Failure(message: "Missing value at line \(line)") }
    return value
}
