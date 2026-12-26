import Foundation
import Testing
@testable import GlassCrewCore

private final class JournalFixtureSecrets: ProfileSecrets {
    enum Issue: Error { case denied }
    var blocked = false
    var items: [String: String] = [:]
    var writes = 0
    var reads = 0
    func readKey(_ id: String) throws -> String? {
        reads += 1
        if blocked { throw Issue.denied }
        return items[id]
    }
    func writeKey(_ key: String, id: String) throws {
        if blocked { throw Issue.denied }
        writes += 1
        items[id] = key
    }
    func removeKey(_ id: String) throws {
        if blocked { throw Issue.denied }
        writes += 1
        items[id] = nil
    }
}

struct CredentialJournalTests {
    private struct Fixture {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let credentials = JournalFixtureSecrets()
        let recovery = JournalFixtureSecrets()
        let db: LocalSQLite
        let repo: CrewRepository
        var journal: CredentialJournal { .init(database: db, credentials: credentials, recovery: recovery) }
        let state: PersistedAppState
        init() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            repo = try CrewRepository(root: directory, secrets: credentials, recoverySecrets: recovery)
            _ = try repo.loadState()
            db = try LocalSQLite(url: directory.appendingPathComponent("crew.sqlite3"))
            let agents = ["one", "two"].map { label in
                var agent = AgentConfig.defaultRoster()[0]
                agent.driver = .openAIAPI
                agent.id = label
                agent.apiBaseURL = "https://original.invalid/v1"
                agent.apiKey = "marker-old-" + label
                return agent
            }
            var room = TaskRoom(title: "Test", folderName: "fixture")
            room.messages = [ChatMessage(senderType: .user, senderName: "Me", content: "retained")]
            state = PersistedAppState(agents: agents, activeOrchestratorId: "one", maxAutoHops: 1,
                                      rooms: [room], selectedRoomId: room.id)
            try repo.saveState(state)
        }

        func open(_ readOnly: Bool = false) throws -> CrewRepository {
            try CrewRepository(root: directory, readOnly: readOnly, secrets: credentials, recoverySecrets: recovery)
        }

        // Leave the journal in its committed state just as if the process exited
        // between two Keychain writes or during recovery.
        func interrupt(completed: Int) throws {
            let changes: [CredentialJournal.Change] = [
                .init(id: "one", before: "marker-old-one", after: "marker-new-one"),
                .init(id: "two", before: "marker-old-two", after: nil),
                .init(id: "addition", before: nil, after: "marker-addition")
            ]
            try db.transaction {
                var revision: Data?
                try db.rows("SELECT payload FROM metadata WHERE key='state-revision'") { revision = LocalSQLite.data($0, 0) }
                _ = try journal.stage(changes, revision: revision)
            }
            for change in changes.prefix(completed) { try journal.move(change, restoring: false) }
        }
    }

    @Test func eachBoundaryRecoversAndDoesNotExposePlaintext() throws {
        for count in 0...3 {
            let f = try Fixture()
            defer { try? FileManager.default.removeItem(at: f.directory) }
            try f.interrupt(completed: count)
            for file in ["crew.sqlite3", "crew.sqlite3-wal"] {
                let data = try Data(contentsOf: f.directory.appendingPathComponent(file))
                #expect(data.range(of: Data("marker-".utf8)) == nil)
            }
            let repo = try f.open()
            #expect(try repo.loadState()?.agents.map(\.apiKey) == ["marker-old-one","marker-old-two"])
            #expect(repo.stateRecoveryMessage == nil)
            #expect(f.credentials.items == ["one":"marker-old-one","two":"marker-old-two"])
            #expect(try f.journal.pending() == nil)
            #expect(f.recovery.items.isEmpty)
        }
    }

    @Test func pendingWritesProtectReadOnlyAndLockedReadersUntilReopen() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        try f.interrupt(completed: 2)
        for readOnly in [true,false] {
            f.recovery.blocked = !readOnly
            let reader = try f.open(readOnly)
            let snapshot = try #require(try reader.loadState())
            #expect(snapshot.rooms.first?.messages.first?.content == "retained")
            #expect(snapshot.agents.allSatisfy { $0.apiKey.isEmpty })
            #expect(reader.stateRecoveryMessage != nil)
            #expect(throws: (any Error).self) { try reader.saveState(snapshot) }
            #expect(try f.journal.pending() != nil)
            #expect(f.credentials.items["one"] == "marker-new-one")
        }
        f.recovery.blocked = false
        #expect(try f.open().loadState()?.agents.map(\.apiKey) == f.state.agents.map(\.apiKey))
    }

    @Test func tamperedRecordNeverSuppliesAKeyOrReplacesTheOriginal() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        try f.interrupt(completed: 1)
        var damaged = try #require(try f.journal.pending())
        damaged[0] ^= 1
        try f.db.run("UPDATE metadata SET payload=? WHERE key='credential-journal-v1'", [.blob(damaged)])
        let reader = try f.open()
        let result = try #require(try reader.loadState())
        #expect(result.agents.allSatisfy { $0.apiKey.isEmpty })
        #expect(reader.stateRecoveryMessage != nil)
        #expect(f.credentials.items["one"] == "marker-new-one")
        #expect(try f.journal.pending() == damaged)
    }

    @Test func externalChangesArePreservedAndStaleWriterCannotCommit() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        try f.interrupt(completed: 1)
        f.credentials.items["one"] = "external"
        var edited = f.state
        edited.agents[0].apiKey = "different"
        #expect(throws: (any Error).self) { try f.repo.saveState(edited) }
        let reader = try f.open()
        #expect(try reader.loadState()?.agents.first?.apiKey == "")
        #expect(reader.stateRecoveryMessage != nil)
        #expect(f.credentials.items["one"] == "external")
        #expect(try f.journal.pending() != nil)
    }

    @Test func noCredentialTrafficForOrdinarySavesAndNoChangesIfStagingFails() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.directory) }
        let reads = f.credentials.reads + f.recovery.reads
        let writes = f.credentials.writes + f.recovery.writes
        var state = f.state
        for _ in 0..<16 {
            state.rooms[0].messages.append(ChatMessage(senderType: .user, senderName: "Me", content: "new"))
            try f.repo.saveState(state)
        }
        #expect(f.credentials.reads + f.recovery.reads == reads)
        #expect(f.credentials.writes + f.recovery.writes == writes)
        f.recovery.blocked = true
        state.agents[0].apiKey = "changed"
        #expect(throws: (any Error).self) { try f.repo.saveState(state) }
        #expect(f.credentials.items["one"] == "marker-old-one")
        #expect(try f.journal.pending() == nil)
        f.recovery.blocked = false
        try f.repo.saveState(state)
        #expect(try f.open().loadState()?.agents[0].apiKey == "changed")
    }
}
