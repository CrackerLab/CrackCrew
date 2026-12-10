import Foundation
import Testing
@testable import GlassCrewCore

extension StabilityTests {
    @Test func testGalaxyPublicationDiscardsOvertakenPreparations() async throws {
        let workspace = WorkspaceManager(rootOverride: try fixture())
        let dbURL = workspace.rootURL.appendingPathComponent("galaxy.db")
        let preparer = GalaxyPreparer(workspace: workspace)
        let store = GalaxyIndexStore(dbURL: dbURL)
        let oldRoom = TaskRoom(title: "Old snapshot", folderName: "old")
        let currentRoom = TaskRoom(title: "Committed snapshot", folderName: "committed")
        let finalRoom = TaskRoom(title: "Final snapshot", folderName: "final")

        let old = await preparer.prepareGraph(rooms: [oldRoom], changedRoomIDs: nil,
                                               invalidatedPaths: [], forceFileRefresh: false)
        let current = await preparer.prepareGraph(rooms: [currentRoom], changedRoomIDs: nil,
                                                   invalidatedPaths: [], forceFileRefresh: false)
        let committed = await store.publish(current)
        #expect(committed.nodes.filter { $0.kind == .task }.map(\.title) == [currentRoom.title])
        let overtaken = await store.publish(old)
        #expect(overtaken.nodes == committed.nodes)
        #expect(overtaken.indexedAt == committed.indexedAt)

        let olderPending = await preparer.prepareGraph(rooms: [oldRoom], changedRoomIDs: nil,
                                                       invalidatedPaths: [], forceFileRefresh: false)
        let latestPending = await preparer.prepareGraph(rooms: [finalRoom], changedRoomIDs: nil,
                                                        invalidatedPaths: [], forceFileRefresh: false)
        let beforePublication = await store.search(query: "committed", limit: 4, excludingRoomId: nil)
        #expect(beforePublication.first?.node.title == currentRoom.title)

        let db = try LocalSQLite(url: dbURL)
        try db.run("CREATE TRIGGER test_actor_publish BEFORE INSERT ON nodes BEGIN SELECT RAISE(ABORT, 'test write'); END")
        let failed = await store.publish(latestPending)
        #expect(failed.nodes == committed.nodes)
        try db.run("DROP TRIGGER test_actor_publish")
        let overtakenAfterFailure = await store.publish(olderPending)
        #expect(overtakenAfterFailure.nodes == committed.nodes)
        #expect(overtakenAfterFailure.indexedAt == committed.indexedAt)

        let reopened = GalaxyIndexStore(dbURL: dbURL)
        let persisted = await reopened.currentSnapshot()
        #expect(persisted.nodes.filter { $0.kind == .task }.map(\.title) == [currentRoom.title])
        let persistedHits = await reopened.search(query: "committed", limit: 4, excludingRoomId: nil)
        #expect(persistedHits.first?.node.title == currentRoom.title)

        let retry = await preparer.prepareGraph(rooms: [finalRoom], changedRoomIDs: nil,
                                                 invalidatedPaths: [], forceFileRefresh: false)
        let updated = await store.publish(retry)
        #expect(updated.nodes.filter { $0.kind == .task }.map(\.title) == [finalRoom.title])
    }
}
