import Foundation
import Testing
@testable import GlassCrewCore

struct RecallScopeTests {
    @Test func onlyExplicitSourcesCanContributeToAConversation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ws = WorkspaceManager(rootOverride: root)
        let engine = GalaxyRAGEngine(workspace: ws)
        let rooms = (1...43).map { TaskRoom(title: "样本 \($0)", folderName: "test-\($0)") }
        for (i, room) in rooms.enumerated() {
            let directory = ws.roomDirectory(for: room)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let name = i == 0 ? "索引A-013.md" : "同名文件.md"
            let text = i == 0 ? "ALLOWED-HISTORY" : "UNRELATED-HISTORY"
            try Data("scopetest1704 \(text) \(i)".utf8).write(to: directory.appendingPathComponent(name))
        }
        _ = await engine.rebuildIndexAsync(rooms: rooms)
        let target = rooms[1].id
        let denied = await engine.recallContextBlockAsync(for: "scopetest1704", currentRoomId: target)
        #expect(denied == nil)
        let sameRoom = await engine.recallContextBlockAsync(for: "scopetest1704", currentRoomId: target, allowedRoomIDs: [target])
        #expect(sameRoom == nil)
        let text = await engine.recallContextBlockAsync(for: "scopetest1704", currentRoomId: target,
                                                        allowedRoomIDs: [rooms[0].id, target])
        let allowed = try #require(text)
        #expect(allowed.contains("ALLOWED-HISTORY"))
        #expect(!allowed.contains("UNRELATED-HISTORY") && !allowed.contains(root.path))
        let titleHits = await engine.searchAsync(query: "索引a-013.md", limit: 1)
        #expect(titleHits.first?.node.title == "索引A-013.md")
        let hidden = await engine.searchAsync(query: "索引a-013.md", limit: 20, excludingRoomId: rooms[0].id.uuidString)
        #expect(!hidden.contains { $0.node.roomId == rooms[0].id.uuidString })
        let fresh = GalaxyRAGEngine(workspace: ws)
        #expect(await fresh.searchAsync(query: "索引a-013.md", limit: 1).first?.node.title == "索引A-013.md")
    }

    @MainActor @Test func revocationClearsOldSessionsAndDeletedRoomGrants() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = OrchestratorStore(workspace: WorkspaceManager(rootOverride: root), skipAutomaticDiscovery: true)
        let limit = ContinuousClock.now + .seconds(12)
        while store.isLoadingData {
            if ContinuousClock.now > limit { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
        let a = try #require(store.currentRoom)
        store.toastMessage = "仅属于上一群的拒发提示"
        let b = store.createNewRoom(title: "资料接收方")
        #expect(store.toastMessage == nil)
        #expect(b.recallSourceIDs == nil)
        store.setRecallSource(a.id, for: b.id, enabled: true)
        #expect(store.currentRoom?.recallSourceIDs == [a.id])
        let snapshot = try JSONDecoder().decode(TaskRoom.self, from: JSONEncoder().encode(store.currentRoom))
        #expect(snapshot.recallSourceIDs == [a.id])
        store.rooms[0].agentSessions = ["alpha":"synthetic"]
        store.setRecallSource(a.id, for: b.id, enabled: false)
        #expect(store.currentRoom?.agentSessions.isEmpty == true)
        #expect(store.currentRoom?.recallSourceIDs == nil)
        store.setRecallSource(a.id, for: b.id, enabled: true)
        store.deleteRoom(a)
        #expect(store.currentRoom?.recallSourceIDs == nil)
        store.refreshGalaxyIndexInBackground()
        _ = await store.prepareToQuit()
        #expect(!store.isGalaxyRefreshing)
        store.refreshGalaxyIndexInBackground()
        #expect(!store.isGalaxyRefreshing)
        store.cancelQuit()
        #expect(store.isGalaxyRefreshing)
        _ = await store.prepareToQuit()
        #expect(!store.isGalaxyRefreshing)
    }
}
