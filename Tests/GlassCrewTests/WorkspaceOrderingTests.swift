import Foundation
import Testing
@testable import GlassCrewCore

@Suite
struct WorkspaceOrderingTests {
    @Test func queuedWritesAreVisibleToTheNextFlush() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = WorkspaceManager(rootOverride: root)
        let startup = await manager.loadStartupData()
        try #require(startup.readOnlyReason == nil)
        var room = TaskRoom(title: "Order", folderName: "order")
        var ids: [UUID] = []
        for i in 0..<60 {
            room.messages.append(ChatMessage(senderType: .user, senderName: "Test", content: "m\(i)"))
            manager.saveStateAsync(PersistedAppState(agents: [], activeOrchestratorId: "test",
                                                      maxAutoHops: 1, rooms: [room], selectedRoomId: room.id))
            let usage = UsageLedgerEntry(roomId: room.id, roomTitle: "Order", agentId: "test", agentName: "Test",
                                         driver: .customCLI, modelId: "stub", usage: .init(totalTokens: i + 1), durationSeconds: 0)
            if i % 20 == 0 {
                manager.saveUsageLedgerAsync([usage])
                ids = [usage.id]
            } else {
                manager.appendUsageAsync(usage)
                ids.append(usage.id)
            }
            async let safe = manager.flushChatBeforeRunning()
            async let errors = manager.flushPersistence()
            let check = await (safe, errors)
            try #require(check.0 && check.1.isEmpty)
            let db = try CrewRepository(root: root, readOnly: true)
            let recorded = try db.loadState()?.rooms.first?.messages
            #expect(recorded?.map(\.content) == room.messages.map(\.content))
            let usageIDs = try db.loadUsage().map(\.id)
            #expect(usageIDs == ids)
        }
    }

    @Test func concurrentReadersObserveFinishedRoomSetup() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let manager = WorkspaceManager(rootOverride: root)
        let startup = await manager.loadStartupData()
        try #require(startup.readOnlyReason == nil)
        for i in 0..<6 {
            let room = TaskRoom(title: "Room", folderName: "r\(i)")
            manager.initializeRoomFolderInBackground(folderName: room.folderName, agents: [])
            await withTaskGroup(of: Bool.self) { group in
                for _ in 0..<12 {
                    group.addTask {
                        let dir = await manager.ensureRoomReady(for: room, agents: [])
                        return ["notes", "attachments", "AGENTS.md", ".git/HEAD"].allSatisfy {
                            FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path)
                        }
                    }
                }
                for await ready in group { #expect(ready) }
            }
        }
    }
}
