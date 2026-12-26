import Darwin
import Foundation
import Testing
@testable import GlassCrewCore

extension StabilityTests {
    @Test func testCheckpointGitIsolationAndRecovery() throws {
        let root = try fixture()
        let history = WorkspaceHistory(directory: root)
        let manuscript = root.appendingPathComponent("manuscript.md")
        try Data("base".utf8).write(to: manuscript)
        try history.initializeIfNeeded()
        try Data("staged edits".utf8).write(to: manuscript)
        _ = try checkpointGit(["add", "--", "manuscript.md"], in: root)
        let index = root.appendingPathComponent(".git/index")
        let originalIndex = try Data(contentsOf: index)
        try Data("unstaged edits".utf8).write(to: manuscript)
        let round = try history.begin()
        checkEqual(try Data(contentsOf: index), originalIndex)
        try Data("AI revision".utf8).write(to: manuscript)
        _ = try history.finish(round)
        checkEqual(try Data(contentsOf: index), originalIndex)
        let first = try require(history.undoPreview())
        checkEqual(first.roundID, round.id)
        let second = try history.begin()
        let newFile = root.appendingPathComponent("second.md")
        try Data("later round".utf8).write(to: newFile)
        _ = try history.finish(second)
        do {
            _ = try history.startUndo(expectedAfter: first.after)
            check(false)
        } catch WorkspaceHistory.Failure.stalePreview {}
        check(FileManager.default.fileExists(atPath: newFile.path))
        _ = try history.undo()
        checkFalse(FileManager.default.fileExists(atPath: newFile.path))
        checkEqual(try String(contentsOf: manuscript, encoding: .utf8), "AI revision")

        try Data("later editor write".utf8).write(to: manuscript)
        do {
            _ = try history.startUndo(expectedAfter: first.after)
            check(false)
        } catch WorkspaceHistory.Failure.conflicts {}
        checkEqual(try Data(contentsOf: index), originalIndex)
        checkEqual(try String(contentsOf: manuscript, encoding: .utf8), "later editor write")

        try Data("AI revision".utf8).write(to: manuscript)
        _ = try history.startUndo(expectedAfter: first.after)
        checkEqual(try String(contentsOf: manuscript, encoding: .utf8), "unstaged edits")
        let reopened = WorkspaceHistory(directory: root)
        _ = try checkpointGit(["pack-refs", "--all"], in: root)
        checkFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(".git/refs/crackcrew/undo-in-progress").path))
        check(reopened.mayNeedUndoRecovery)
        do {
            _ = try reopened.begin()
            check(false)
        } catch WorkspaceHistory.Failure.pendingRecovery {}
        try reopened.recoverUndo(persistedAfter: nil)
        checkEqual(try String(contentsOf: manuscript, encoding: .utf8), "AI revision")
        checkEqual(try reopened.undoPreview()?.after, first.after)
        _ = try reopened.startUndo(expectedAfter: first.after)
        _ = try checkpointGit(["pack-refs", "--all"], in: root)
        check(reopened.mayNeedUndoRecovery)
        try WorkspaceHistory(directory: root).recoverUndo(persistedAfter: first.after)
        checkEqual(try String(contentsOf: manuscript, encoding: .utf8), "unstaged edits")
        checkFalse(reopened.hasUndo())
        checkEqual(try Data(contentsOf: index), originalIndex)
    }

    @Test func testCheckpointPathTypeAndPartialRecovery() throws {
        let root = try fixture()
        let history = WorkspaceHistory(directory: root)
        let fm = FileManager.default
        let sameName = root.appendingPathComponent("resource")
        let child = sameName.appendingPathComponent("content.md")
        try Data("original file".utf8).write(to: sameName)
        let toDirectory = try history.begin()
        try fm.removeItem(at: sameName)
        try fm.createDirectory(at: sameName, withIntermediateDirectories: true)
        try Data("directory child".utf8).write(to: child)
        _ = try history.finish(toDirectory)
        _ = try history.undo()
        checkEqual(try String(contentsOf: sameName, encoding: .utf8), "original file")

        try fm.removeItem(at: sameName)
        try fm.createDirectory(at: sameName, withIntermediateDirectories: true)
        try Data("directory child".utf8).write(to: child)
        let toFile = try history.begin()
        try fm.removeItem(at: sameName)
        try Data("replacement file".utf8).write(to: sameName)
        _ = try history.finish(toFile)
        _ = try history.undo()
        checkEqual(try String(contentsOf: child, encoding: .utf8), "directory child")

        let writable = root.appendingPathComponent("a.md")
        let restricted = root.appendingPathComponent("restricted", isDirectory: true)
        try fm.createDirectory(at: restricted, withIntermediateDirectories: true)
        let second = restricted.appendingPathComponent("b.md")
        try Data("old A".utf8).write(to: writable)
        try Data("old B".utf8).write(to: second)
        let round = try history.begin()
        try Data("new A".utf8).write(to: writable)
        try Data("new B".utf8).write(to: second)
        _ = try history.finish(round)

        let before = try fm.attributesOfItem(atPath: writable.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: restricted.path) }
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: restricted.path)
        do {
            _ = try history.undo()
            check(false)
        } catch WorkspaceHistory.Failure.notWritable(let paths) {
            checkEqual(paths, ["restricted/b.md"])
        }
        let after = try fm.attributesOfItem(atPath: writable.path)
        checkEqual(after[.systemFileNumber] as? NSNumber, before[.systemFileNumber] as? NSNumber)
        checkEqual(after[.modificationDate] as? Date, before[.modificationDate] as? Date)
        checkFalse(history.mayNeedUndoRecovery)
        checkEqual(try String(contentsOf: writable, encoding: .utf8), "new A")
        checkEqual(try String(contentsOf: second, encoding: .utf8), "new B")
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: restricted.path)
        _ = try history.undo()
        checkEqual(try String(contentsOf: writable, encoding: .utf8), "old A")
        checkEqual(try String(contentsOf: second, encoding: .utf8), "old B")

        let protectedRound = try history.begin()
        try Data("newer A".utf8).write(to: writable)
        try Data("newer B".utf8).write(to: second)
        _ = try history.finish(protectedRound)
        checkEqual(Darwin.chflags(second.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = Darwin.chflags(second.path, 0) }
        do {
            _ = try history.undo()
            check(false)
        } catch WorkspaceHistory.Failure.notWritable(let paths) {
            checkEqual(paths, ["restricted/b.md"])
        }
        checkEqual(try String(contentsOf: writable, encoding: .utf8), "newer A")
        checkFalse(history.mayNeedUndoRecovery)
        checkEqual(Darwin.chflags(second.path, 0), 0)
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: second.path)
        _ = try history.undo()
        checkEqual(try String(contentsOf: second, encoding: .utf8), "old B")
    }

    @Test func testCheckpointPreservesCaseOnlyRenames() throws {
        let root = try fixture()
        let fm = FileManager.default
        let history = WorkspaceHistory(directory: root)
        let original = root.appendingPathComponent("Folder", isDirectory: true)
        let renamed = root.appendingPathComponent("folder", isDirectory: true)
        let temporary = root.appendingPathComponent("staging-name")
        try fm.createDirectory(at: original, withIntermediateDirectories: true)
        try Data("draft".utf8).write(to: original.appendingPathComponent("Example.md"))
        let round = try history.begin()
        try fm.moveItem(at: original, to: temporary)
        try fm.moveItem(at: temporary, to: renamed)
        try fm.moveItem(at: renamed.appendingPathComponent("Example.md"), to: temporary)
        try fm.moveItem(at: temporary, to: renamed.appendingPathComponent("example.md"))
        try Data("revised".utf8).write(to: renamed.appendingPathComponent("example.md"))
        let changed = try history.finish(round)
        checkEqual(Set(changed.map(\.path)), ["Folder/Example.md", "folder/example.md"])
        _ = try history.undo()
        check(try fm.contentsOfDirectory(atPath: root.path).contains("Folder"))
        checkEqual(try fm.contentsOfDirectory(atPath: original.path), ["Example.md"])
        checkEqual(try String(contentsOf: original.appendingPathComponent("Example.md"), encoding: .utf8), "draft")
    }

    @Test func testCheckpointCorrectConversation() async throws {
        let workspace = WorkspaceManager(rootOverride: try fixture())
        let store = OrchestratorStore(workspace: workspace, galaxy: GalaxyRAGEngine(workspace: workspace),
                                      runner: CLIRunner(), skipAutomaticDiscovery: true)
        try await waitForCheckpoint("opening the profile", store: store) { !store.isLoadingData }
        var author = AgentConfig.defaultRoster()[0]
        author.id = "checkpoint-author"
        author.handle = "checkpoint-author"
        author.name = "Checkpoint Author"
        author.driver = .customCLI
        // A successful deletion-only round must preserve its ownership without a visible file card.
        author.customCommandTemplate = "/bin/rm report.md"
        var reviewer = author
        reviewer.id = "checkpoint-reviewer"
        reviewer.handle = "checkpoint-reviewer"
        reviewer.name = "Checkpoint Reviewer"
        reviewer.customCommandTemplate = "printf 'Independent read-only reply\n'"
        store.agents = [author, reviewer]
        store.defaultCrewIds = [author.id, reviewer.id]
        store.activeOrchestratorId = author.id
        store.selectPermissionMode(.auto)
        let room = store.createNewRoom(title: "Checkpoint ownership fixture", customMemberIds: [author.id, reviewer.id])
        store.rooms[0].hasAutoTitled = true
        let directory = await workspace.ensureRoomReady(for: room, agents: [author, reviewer])
        let file = directory.appendingPathComponent("report.md")
        try Data("original report".utf8).write(to: file)
        store.sendUserMessage("@checkpoint-author Delete this report")
        try await waitForCheckpoint("creating deletion checkpoint", store: store) {
            !store.anyAgentBusyInCurrentRoom && store.canUndoCurrentRoom
        }
        let preview = try require(store.currentCheckpointPreview)
        checkEqual(store.undoAttributionName(for: preview), author.name)
        checkEqual(store.currentRoom?.messages.last?.isError, false)
        checkFalse(FileManager.default.fileExists(atPath: file.path))

        store.selectPermissionMode(.safe)
        store.sendUserMessage("@checkpoint-reviewer Independent question")
        try await waitForCheckpoint("finishing read-only review", store: store) { !store.anyAgentBusyInCurrentRoom }
        store.undoLastRoundInCurrentRoom(preview: preview, includeChatTurn: true)
        try await waitForCheckpoint("finishing checkpoint recovery", store: store) { !store.isUndoingInCurrentRoom }
        checkEqual(try String(contentsOf: file, encoding: .utf8), "original report")
        let messages = try require(store.currentRoom).messages
        checkFalse(messages.contains { $0.agentId == author.id || $0.content.contains("Delete this report") })
        check(messages.contains { $0.agentId == reviewer.id && $0.content == "Independent read-only reply" })
        check(messages.contains { $0.content == "@checkpoint-reviewer Independent question" })

        let saved = await workspace.loadStartupData().state
        let savedRoom = try require(saved?.rooms.first(where: { $0.id == room.id }))
        checkEqual(savedRoom.lastAppliedUndo, preview.files.after)
        check(savedRoom.messages.contains { $0.agentId == reviewer.id })
        checkFalse(savedRoom.messages.contains { $0.agentId == author.id })
        await store.prepareToQuit()
    }

    @Test func testNoChangeDoesNotConsumeThePreviousUndo() throws {
        let root = try fixture()
        let history = WorkspaceHistory(directory: root)
        let file = root.appendingPathComponent("draft.txt")
        try Data("version A".utf8).write(to: file)
        let first = try history.begin()
        try Data("version B".utf8).write(to: file)
        let diff = try history.finish(first)
        checkEqual(diff.map(\.path), ["draft.txt"])
        let preview = try require(history.undoPreview())
        for _ in 0..<3 {
            let idle = try history.begin()
            check(try history.finish(idle).isEmpty)
        }
        checkEqual(try history.undoPreview(), preview)
        checkEqual(try checkpointGit(["for-each-ref", "refs/crackcrew/pending"], in: root), "")
        _ = try history.undo()
        checkEqual(try String(contentsOf: file, encoding: .utf8), "version A")
        checkFalse(history.hasUndo())
    }

    @Test func testAChangedPendingCheckpointCannotPartlyPublish() throws {
        let root = try fixture()
        let history = WorkspaceHistory(directory: root)
        let file = root.appendingPathComponent("status.txt")
        try Data("before".utf8).write(to: file)
        let round = try history.begin()
        try Data("after".utf8).write(to: file)
        // Simulate a competing update between the before and after snapshots.
        let ref = "refs/crackcrew/pending/\(round.id.uuidString)"
        _ = try checkpointGit(["update-ref", ref, "HEAD", round.before], in: root)
        do {
            _ = try history.finish(round)
            check(false)
        } catch WorkspaceHistory.Failure.git {}
        checkEqual(try checkpointGit(["for-each-ref", "refs/crackcrew/latest"], in: root), "")
        checkEqual(try checkpointGit(["rev-parse", ref], in: root), try checkpointGit(["rev-parse", "HEAD"], in: root))
        checkEqual(try String(contentsOf: file, encoding: .utf8), "after")
    }

    private func checkpointGit(_ args: [String], in directory: URL) throws -> String {
        var output = Data()
        let result = try Subprocess.run(executable: URL(fileURLWithPath: "/usr/bin/git"),
                                        arguments: args, directory: directory, timeout: .seconds(10),
                                        stdout: { output.append($0) })
        checkEqual(result.status, 0)
        return String(decoding: output, as: UTF8.self)
    }

    @MainActor private func waitForCheckpoint(_ step: String, store: OrchestratorStore,
                                            _ predicate: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(30))
        while !predicate() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        guard predicate() else {
            let messages = store.currentRoom?.messages.map(\.content).joined(separator: " | ") ?? "no room"
            throw LocalSQLite.Failure(message: "Timed out \(step). \(store.storageReadOnlyError ?? store.storageWriteError ?? store.toastMessage ?? messages)")
        }
    }
}
