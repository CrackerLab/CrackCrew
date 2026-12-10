import Foundation
import Testing
@testable import GlassCrewCore

@Test func defaultWorkspaceRootIsIsolatedDuringSwiftTest() throws {
    let fm = FileManager.default
    let fallback = try #require(WorkspaceManager.testRoot())
    #expect(WorkspaceManager.relativePath(of: fallback, inside: fm.temporaryDirectory) != nil)

    if ProcessInfo.processInfo.environment["CRACKCREW_DATA_ROOT"]?.hasPrefix("/") == true { return }
    let workspace = WorkspaceManager()
    let relative = try #require(WorkspaceManager.relativePath(of: workspace.rootURL, inside: fm.temporaryDirectory))
    try #require(relative.hasPrefix("crackcrew-test-"))
    defer { try? fm.removeItem(at: workspace.rootURL) }
    #expect(fm.fileExists(atPath: workspace.rootURL.path))
}

@Test func concurrentRoomSetupAndAttachmentsShareTheSameRoomCoordinator() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("crackcrew-room-test-" + UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let workspace = WorkspaceManager(rootOverride: root)
    let startup = await workspace.loadStartupData()
    try #require(startup.readOnlyReason == nil)
    let room = TaskRoom(title: "Shared room fixture", folderName: "room")
    let source = root.appendingPathComponent("shared.txt")
    let attachment = Data("Shared fixture".utf8)
    try attachment.write(to: source)
    let directory = workspace.roomDirectory(for: room)

    workspace.initializeRoomFolderInBackground(folderName: room.folderName, agents: [])
    workspace.initializeRoomFolderInBackground(folderName: room.folderName, agents: [])
    let readiness = Task { await workspace.ensureRoomReady(for: room, agents: []) }
    async let infrastructure: Void = workspace.syncRoomInfrastructureAsync(at: directory, agents: [])
    let installed = await withTaskGroup(of: FileCardItem?.self, returning: [FileCardItem].self) { group in
        for _ in 0..<8 {
            group.addTask { await workspace.copyAttachmentAsync(source, into: room) }
        }
        group.addTask { workspace.copyAttachment(source, into: room) }
        var cards: [FileCardItem] = []
        for await card in group {
            if let card { cards.append(card) }
        }
        return cards
    }
    _ = await infrastructure
    #expect(await readiness.value == directory)
    let head = try Subprocess.run(
        executable: URL(fileURLWithPath: "/usr/bin/git"),
        arguments: ["rev-parse", "--verify", "HEAD"], directory: directory, stdout: { _ in }
    )
    #expect(head.status == 0)

    let ruleFile = directory.appendingPathComponent("AGENTS.md")
    #expect(try String(contentsOf: ruleFile, encoding: .utf8).hasPrefix("# CrackCrew 协作规范"))
    for path in ["GEMINI.md", "CLAUDE.md"] {
        let link = directory.appendingPathComponent(path)
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == ruleFile.path)
    }

    let expected = Set((2...9).map { "attachments/shared-\($0).txt" } + ["attachments/shared.txt"])
    #expect(installed.count == expected.count)
    #expect(Set(installed.map(\.relativePath)) == expected)
    #expect(Set(await workspace.listVisibleFilesAsync(in: room)) == expected)
    for card in installed {
        #expect(try Data(contentsOf: directory.appendingPathComponent(card.relativePath)) == attachment)
    }
}
