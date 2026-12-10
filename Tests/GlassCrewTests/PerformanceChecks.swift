import Foundation
import Testing
@testable import GlassCrewCore

extension StabilityTests {
    @Test func testWorkspaceInventoryAndGalaxyLinks() async throws {
        let workspace = WorkspaceManager(rootOverride: try fixture())
        let a = TaskRoom(title: "年度采购投标预算", folderName: "room-a")
        let b = TaskRoom(title: "年度采购投标预算", folderName: "room-b")
        let fm = FileManager.default
        for room in [a, b] {
            let notes = workspace.roomDirectory(for: room).appendingPathComponent("notes")
            try fm.createDirectory(at: notes, withIntermediateDirectories: true)
            try Data("采购预算 审核合同 procurement schedule common constraints".utf8)
                .write(to: notes.appendingPathComponent("BRIEF.md"))
        }
        let root = workspace.roomDirectory(for: a)
        let previous = root.appendingPathComponent("notes/初稿.md")
        let renamed = root.appendingPathComponent("notes/正式稿.md")
        try Data("hello".utf8).write(to: previous)
        try Data("hidden".utf8).write(to: root.appendingPathComponent(".hidden"))
        let expected = ["notes/BRIEF.md", "notes/初稿.md"]
        checkEqual(await workspace.listVisibleFilesAsync(in: a), expected)
        checkEqual(await workspace.listVisibleFilesAsync(in: a), expected)
        let notes = root.appendingPathComponent("notes")
        let stamp = try fm.attributesOfItem(atPath: notes.path)[.modificationDate]
        try fm.moveItem(at: previous, to: renamed)
        if let stamp { try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: notes.path) }
        checkEqual(await workspace.listVisibleFilesAsync(in: a), ["notes/BRIEF.md", "notes/正式稿.md"])
        try fm.removeItem(at: renamed)
        try fm.createDirectory(at: renamed, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: renamed.appendingPathComponent("产出.md"))
        checkEqual(await workspace.listVisibleFilesAsync(in: a), ["notes/BRIEF.md", "notes/正式稿.md/产出.md"])

        let galaxy = GalaxyRAGEngine(workspace: workspace)
        let snapshot = await galaxy.rebuildIndexAsync(rooms: [a, b])
        check(snapshot.nodes.contains { $0.id == GalaxyRAGEngine.roomNodeID(a.id) })
        let related = await galaxy.relatedRoomsAsync(to: a.id)
        checkEqual(related.map(\.0), [b.id])
    }

    @Test func testWatchdogProgressGuard() {
        let handle = ActiveRunHandle(agentId: "fixture", roomId: UUID())
        let old = handle.progressVersion
        handle.recordProgress()
        checkFalse(handle.cancelIfNoProgress(since: old, byWatchdog: true))
        checkFalse(handle.isCancelled)
        check(handle.cancelIfNoProgress(since: handle.progressVersion, byWatchdog: true))
        check(handle.killedByWatchdog)
    }
}
