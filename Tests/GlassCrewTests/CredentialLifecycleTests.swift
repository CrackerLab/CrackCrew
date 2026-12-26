import Foundation
import Testing
@testable import GlassCrewCore

private final class MemorySecrets: ProfileSecrets {
    enum Fault: Error { case synthetic }
    var values: [String: String] = [:]
    var blocked = false
    func readKey(_ id: String) throws -> String? {
        if blocked { throw Fault.synthetic }
        return values[id]
    }
    func writeKey(_ key: String, id: String) throws {
        if blocked { throw Fault.synthetic }
        values[id] = key
    }
    func removeKey(_ id: String) throws {
        if blocked { throw Fault.synthetic }
        values[id] = nil
    }
}

struct CredentialLifecycleTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let vault = MemorySecrets()
        let recovery = MemorySecrets()
        var file: URL { root.appendingPathComponent("state.json") }
        var db: URL { root.appendingPathComponent("crew.sqlite3") }
        init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
        func open(_ readOnly: Bool = false) throws -> CrewRepository {
            try CrewRepository(root: root, readOnly: readOnly, secrets: vault, recoverySecrets: recovery)
        }
        func seed() throws -> Data {
            var a = AgentConfig.defaultRoster()[0]
            a.driver = .openAIAPI
            a.apiKey = "SYNTHETIC-ACTIVE"
            a.id = "fixture-one"
            var b = a
            b.id = "fixture-two"
            b.driver = .customCLI
            b.apiKey = "SYNTHETIC-HIDDEN"
            let app = PersistedAppState(agents: [a,b], activeOrchestratorId: a.id, maxAutoHops: 1,
                                        rooms: [], selectedRoomId: nil, defaultCrewIds: nil, permissionMode: .safe)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            var doc = try #require(try JSONSerialization.jsonObject(with: encoder.encode(app)) as? [String: Any])
            doc["future"] = ["name":"保留未知字段"]
            let bytes = try JSONSerialization.data(withJSONObject: doc, options: .prettyPrinted)
            try bytes.write(to: file)
            return bytes
        }
    }

    @Test func previewHasNoSideEffectsAndRecoveryIsExact() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let original = try f.seed()
        let repo = try f.open()
        let state = try #require(try repo.loadState())
        let plan = try repo.credentialPreview()
        #expect(plan.count == 2 && !plan.canRestore)
        #expect(try Data(contentsOf: f.file) == original)
        #expect(f.recovery.values.isEmpty && f.vault.values.isEmpty)
        #expect(throws: (any Error).self) { try repo.updateLegacyCredentials(plan, restore: false) }
        try repo.saveState(state)
        #expect(f.vault.values == ["fixture-one":"SYNTHETIC-ACTIVE"])
        try repo.updateLegacyCredentials(plan, restore: false)
        let clean = try Data(contentsOf: f.file)
        #expect(String(decoding: clean, as: UTF8.self).contains("保留未知字段"))
        for name in ["state.json",".legacy-state.sealed","crew.sqlite3","crew.sqlite3-wal"] {
            let url = f.root.appendingPathComponent(name)
            if let data = try? Data(contentsOf: url) {
                #expect(data.range(of: Data("SYNTHETIC-".utf8)) == nil)
            }
        }
        let reopened = try f.open()
        let after = try #require(try reopened.loadState())
        #expect(after.agents.map(\.apiKey) == ["SYNTHETIC-ACTIVE",""])
        let undo = try reopened.credentialPreview()
        #expect(undo.count == 0 && undo.canRestore)
        #expect(throws: (any Error).self) { try reopened.updateLegacyCredentials(plan, restore: false) }
        f.recovery.blocked = true
        #expect(throws: (any Error).self) { try reopened.updateLegacyCredentials(undo, restore: true) }
        #expect(try Data(contentsOf: f.file) == clean)
        f.recovery.blocked = false
        try reopened.updateLegacyCredentials(undo, restore: true)
        #expect(try Data(contentsOf: f.file) == original)
        try reopened.updateLegacyCredentials(reopened.credentialPreview(), restore: false)
        #expect(try Data(contentsOf: f.file) == clean)
    }

    @Test func stalePreviewAndUnavailableRecoveryLeaveOriginalAlone() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let original = try f.seed()
        let repo = try f.open()
        try repo.saveState(#require(try repo.loadState()))
        let plan = try repo.credentialPreview()
        let reader = try f.open(true)
        _ = try reader.loadState()
        #expect(throws: (any Error).self) { try reader.updateLegacyCredentials(plan, restore: false) }
        f.recovery.blocked = true
        #expect(throws: (any Error).self) { try repo.updateLegacyCredentials(plan, restore: false) }
        #expect(try Data(contentsOf: f.file) == original)
        f.recovery.blocked = false
        let modified = original + Data(" ".utf8)
        try modified.write(to: f.file)
        #expect(throws: (any Error).self) { try repo.updateLegacyCredentials(plan, restore: false) }
        #expect(try Data(contentsOf: f.file) == modified)
        #expect(f.recovery.values.isEmpty)
    }

    @Test func driverSwitchAndDeletionCannotReactivateOldKeys() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try f.seed()
        let repo = try f.open()
        var state = try #require(try repo.loadState())
        try repo.saveState(state)
        for driver in DriverType.allCases where driver != .openAIAPI {
            state.agents[0].driver = driver
            state.agents[0].apiKey = ""
            try repo.saveState(state)
            #expect(f.vault.values.isEmpty)
            #expect(try f.open().loadState()?.agents[0].apiKey == "")
            state.agents[0].driver = .openAIAPI
            try repo.saveState(state)
            #expect(try f.open().loadState()?.agents[0].apiKey == "")
            state.agents[0].apiKey = "SYNTHETIC-REPLACEMENT"
            try repo.saveState(state)
            #expect(try f.open().loadState()?.agents[0].apiKey == "SYNTHETIC-REPLACEMENT")
        }
        state.agents.removeFirst()
        try repo.saveState(state)
        #expect(f.vault.values.isEmpty)
    }

    @Test func failedCommitCompensatesVaultAndDeniedAccessDoesNotFallBack() throws {
        let f = try Fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        _ = try f.seed()
        let repo = try f.open()
        var state = try #require(try repo.loadState())
        try repo.saveState(state)
        let db = try LocalSQLite(url: f.db)
        try db.run("CREATE TRIGGER deny_revision BEFORE INSERT ON metadata WHEN NEW.key = 'state-revision' BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END")
        state.agents[0].apiKey = "SYNTHETIC-NEW"
        #expect(throws: (any Error).self) { try repo.saveState(state) }
        #expect(f.vault.values["fixture-one"] == "SYNTHETIC-ACTIVE")
        state.agents[0].driver = .agyCLI
        #expect(throws: (any Error).self) { try repo.saveState(state) }
        #expect(f.vault.values["fixture-one"] == "SYNTHETIC-ACTIVE")
        f.vault.blocked = true
        let blocked = try f.open()
        let loaded = try #require(try blocked.loadState())
        #expect(loaded.agents.first?.apiKey == "")
        #expect(blocked.stateRecoveryMessage != nil)
        #expect(throws: (any Error).self) { try blocked.saveState(loaded) }
    }
}
