import Darwin
import Foundation
import Testing
@testable import GlassCrewCore

extension StabilityTests {
    @Test func workspaceOpenPolicyClassifiesInertLocalEntries() throws {
        let fm = FileManager.default
        let root = try fixture().resolvingSymlinksInPath()
        let room = root.appendingPathComponent("room")
        let folder = room.appendingPathComponent("notes")
        let appPackage = room.appendingPathComponent("Local.app")
        for directory in [folder, appPackage] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let notes = folder.appendingPathComponent("notes.md")
        let text = folder.appendingPathComponent("notes.txt")
        let localAlias = room.appendingPathComponent("local-reference")
        let otherRoom = root.appendingPathComponent("other.md")
        let foreignAlias = room.appendingPathComponent("other-reference")
        let launcher = room.appendingPathComponent("Launcher.command")
        let executable = room.appendingPathComponent("mode-check")
        for file in [notes, text, otherRoom, launcher, executable] {
            try Data("Fixture only".utf8).write(to: file)
        }
        try fm.createSymbolicLink(at: localAlias, withDestinationURL: notes)
        try fm.createSymbolicLink(at: foreignAlias, withDestinationURL: otherRoom)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        func canonical(_ url: URL) throws -> URL {
            let path = try #require(realpath(url.path, nil))
            defer { free(path) }
            return URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil)
        }

        func decision(_ target: URL) -> WorkspaceFileOpenPolicy.Decision {
            WorkspaceFileOpenPolicy.decision(for: target, confinedTo: room, in: root)
        }
        #expect(WorkspaceFileOpenPolicy.relativeTarget("../other.md", in: room) == nil)
        #expect(WorkspaceFileOpenPolicy.relativeTarget("notes/notes.md", in: room) == notes)
        #expect(decision(notes) == .open(try canonical(notes)))
        #expect(decision(text) == .open(try canonical(text)))
        #expect(decision(folder) == .open(try canonical(folder)))
        #expect(decision(localAlias) == .open(try canonical(notes)))
        #expect(decision(otherRoom) == .outsideWorkspace)
        #expect(decision(foreignAlias) == .outsideWorkspace)
        #expect(decision(room.appendingPathComponent("unavailable")) == .unavailable)
        #expect(decision(launcher) == .reveal(try canonical(launcher)))
        #expect(decision(appPackage) == .reveal(try canonical(appPackage)))
        #expect(decision(executable) == .reveal(try canonical(executable)))
    }

    @Test @MainActor
    func revealRoomRelativePathBlocksEscapeAndMissingTargets() async throws {
        let workspace = WorkspaceManager(rootOverride: try fixture())
        let store = OrchestratorStore(workspace: workspace, skipAutomaticDiscovery: true)
        defer {
            store.watchdog.stopAll()
            try? FileManager.default.removeItem(at: workspace.rootURL)
        }
        let deadline = ContinuousClock.now + .seconds(15)
        while store.isLoadingData {
            if ContinuousClock.now >= deadline { Issue.record("Timed out waiting for store load"); break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let room = store.createNewRoom(title: "Reveal Safety")
        let roomDir = workspace.roomDirectory(for: room)
        try FileManager.default.createDirectory(at: roomDir, withIntermediateDirectories: true)

        let external = workspace.rootURL.appendingPathComponent("outside.txt")
        try Data("secret".utf8).write(to: external)
        let escapeLink = roomDir.appendingPathComponent("escape-link")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: external)

        store.revealRoomRelativePath("../outside.txt", in: room)
        #expect(store.toastMessage == "已阻止定位工作区外路径")

        store.revealRoomRelativePath("escape-link", in: room)
        #expect(store.toastMessage == "已阻止定位工作区外路径：escape-link")

        store.revealRoomRelativePath("does-not-exist.md", in: room)
        #expect(store.toastMessage == "文件不存在或无法验证：does-not-exist.md")

        await store.prepareToQuit()
    }

    @Test func memoryEditorDoesNotOverwriteUnreadableOrStaleSnapshots() async throws {
        let workspace = WorkspaceManager(rootOverride: try fixture())
        let memory = workspace.globalMemoryURL
        let missing = try await workspace.readGlobalMemoryForEditing()
        #expect(missing.text.isEmpty)
        #expect(missing.contents == nil)

        try Data("Another editor".utf8).write(to: memory)
        await #expect(throws: GlobalMemoryEditError.changed) {
            try await workspace.saveGlobalMemory("", replacing: missing)
        }
        let loaded = try await workspace.readGlobalMemoryForEditing()
        #expect(loaded.text == "Another editor")

        let undecodable = Data([0xff])
        try undecodable.write(to: memory)
        await #expect(throws: GlobalMemoryEditError.invalidText) {
            try await workspace.readGlobalMemoryForEditing()
        }
        await #expect(throws: GlobalMemoryEditError.invalidText) {
            try await workspace.saveGlobalMemory("", replacing: loaded)
        }
        #expect(try Data(contentsOf: memory) == undecodable)

        try FileManager.default.removeItem(at: memory)
        let saved = try await workspace.saveGlobalMemory("New shared memory", replacing: missing)
        let reloaded = try await workspace.readGlobalMemoryForEditing()
        #expect(reloaded.text == saved.text)

        let empty = try await workspace.saveGlobalMemory("", replacing: reloaded)
        #expect(empty.contents == Data())
        #expect(FileManager.default.fileExists(atPath: memory.path))
    }
}
