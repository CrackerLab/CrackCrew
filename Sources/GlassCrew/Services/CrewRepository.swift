import CryptoKit
import Foundation
import Security
import SQLite3

final class CrewRepository {
    private let database: LocalSQLite
    private let readOnly: Bool
    private let stateJSON: URL
    private let usageJSON: URL
    private let credentialNamespace: String
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var lastHeader: Data?
    private var lastStateRevision: Data?
    private var lastRooms: [TaskRoom] = []
    private var lastUsage: [UsageLedgerEntry] = []
    private var legacyUsage: [UsageLedgerEntry] = []
    private var keys: [String: String] = [:]
    private var legacyCredentials: Set<String> = []
    private var stateLoaded = false
    private var usageLoaded = false
    private(set) var stateRecoveryMessage: String?

    init(root: URL, readOnly: Bool = false) throws {
        self.readOnly = readOnly
        stateJSON = root.appendingPathComponent("state.json")
        usageJSON = root.appendingPathComponent("usage.json")
        credentialNamespace = SHA256.hash(data: Data(root.standardizedFileURL.path.utf8))
            .prefix(12).map { String(format: "%02x", $0) }.joined()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        decoder.dateDecodingStrategy = .millisecondsSince1970

        database = try LocalSQLite(url: root.appendingPathComponent("crew.sqlite3"), readOnly: readOnly)
        guard !readOnly else { return }
        try Self.enableWAL(database)
        try database.run("PRAGMA synchronous = FULL")
        try database.run("PRAGMA foreign_keys = ON")
        try database.transaction {
            try database.run("CREATE TABLE IF NOT EXISTS metadata (key TEXT PRIMARY KEY, payload BLOB NOT NULL)")
            try database.run("CREATE TABLE IF NOT EXISTS rooms (id TEXT PRIMARY KEY, position INTEGER NOT NULL, payload BLOB NOT NULL)")
            try database.run("""
                CREATE TABLE IF NOT EXISTS messages (room_id TEXT NOT NULL REFERENCES rooms(id) ON DELETE CASCADE,
                  position INTEGER NOT NULL, payload BLOB NOT NULL, PRIMARY KEY (room_id, position)) WITHOUT ROWID
                """)
            try database.run("CREATE TABLE IF NOT EXISTS usage (id TEXT PRIMARY KEY, payload BLOB NOT NULL)")
        }
    }

    private static func enableWAL(_ database: LocalSQLite) throws {
        // SQLite may return BUSY immediately when the first journal-mode change races
        // a reader. Keep the profile writable if that short-lived reader releases it.
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while true {
            do {
                try database.run("PRAGMA journal_mode = WAL")
                return
            } catch {
                let code = sqlite3_errcode(database.handle)
                guard (code == SQLITE_BUSY || code == SQLITE_LOCKED), ContinuousClock.now < deadline else { throw error }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }

    func loadState() throws -> PersistedAppState? {
        stateLoaded = false
        stateRecoveryMessage = nil
        let state = try database.transaction(immediate: false) {
            lastStateRevision = try metadata("state-revision")
            return try readState()
        }
        stateLoaded = stateRecoveryMessage == nil
        return state
    }

    private func readState() throws -> PersistedAppState? {
        let header = try metadata("state")
        if let header {
            var state = try decoder.decode(PersistedAppState.self, from: header)
            var messages: [String: [ChatMessage]] = [:]
            var unreadableRows = 0
            try database.rows("SELECT room_id, payload FROM messages ORDER BY room_id, position") { row in
                guard let id = sqlite3_column_text(row, 0) else { return }
                do {
                    messages[String(cString: id), default: []].append(try decoder.decode(ChatMessage.self, from: LocalSQLite.data(row, 1)))
                } catch {
                    unreadableRows += 1
                }
            }
            try database.rows("SELECT id, payload FROM rooms ORDER BY position") { row in
                do {
                    guard let rawID = sqlite3_column_text(row, 0),
                          let id = UUID(uuidString: String(cString: rawID)) else {
                        unreadableRows += 1
                        return
                    }
                    var room = try decoder.decode(TaskRoom.self, from: LocalSQLite.data(row, 1))
                    room.id = id
                    room.messages = messages.removeValue(forKey: String(cString: rawID)) ?? []
                    state.rooms.append(room)
                } catch {
                    unreadableRows += 1
                }
            }
            if unreadableRows > 0 {
                stateRecoveryMessage = "有 \(unreadableRows) 条本地任务或消息记录无法读取，已保留原始数据。"
            }
            let legacy = try? readLegacy(PersistedAppState.self, file: stateJSON)
            let legacyKeys = Dictionary((legacy?.agents ?? []).map { ($0.id, $0.apiKey) }, uniquingKeysWith: { first, _ in first })
            for index in state.agents.indices where state.agents[index].driver == .openAIAPI {
                let id = state.agents[index].id
                let saved = try? readKey(id)
                state.agents[index].apiKey = saved ?? ""
                if let saved { keys[id] = saved }
                // A legacy key remains accessible while migrating a profile made by the earlier app.
                if saved == nil, let legacyKey = legacyKeys[id], !legacyKey.isEmpty,
                   try metadata("credential-deleted-" + id) == nil {
                    state.agents[index].apiKey = legacyKey
                    legacyCredentials.insert(id)
                }
            }
            lastHeader = header
            lastRooms = state.rooms
            return state
        }

        let legacy = try readLegacy(PersistedAppState.self, file: stateJSON)
        legacyCredentials = Set((legacy?.agents ?? []).filter { !$0.apiKey.isEmpty }.map(\.id))
        return legacy
    }

    func saveState(_ state: PersistedAppState) throws {
        guard !readOnly, stateLoaded else { throw LocalSQLite.Failure(message: "历史数据尚未读取或只读，保存已暂停。") }
        var header = state
        header.rooms = []
        for index in header.agents.indices where header.agents[index].driver == .openAIAPI {
            header.agents[index].apiKey = ""
        }
        let headerBytes = try encoder.encode(header)
        let previous = Dictionary(lastRooms.enumerated().map { ($0.element.id, ($0.offset, $0.element)) },
                                  uniquingKeysWith: { first, _ in first })
        let kept = Set(state.rooms.map(\.id))
        let deleted = previous.keys.filter { !kept.contains($0) }
        var nextKeys = keys
        var clearedKeys: [String] = []

        let revision = try database.transaction { () -> Data? in
            guard try metadata("state-revision") == lastStateRevision else {
                throw LocalSQLite.Failure(message: "任务记录已由其他实例更新。本次未覆盖。请退出其他实例后重新打开。")
            }
            var changed = lastHeader != headerBytes || !deleted.isEmpty
            if lastHeader != headerBytes { try setMetadata("state", data: headerBytes) }
            try database.changes("DELETE FROM rooms WHERE id = ?", deleted.map { [.text($0.uuidString)] })
            for (position, room) in state.rooms.enumerated() {
                let former = previous[room.id]
                var summary = room
                summary.messages = []
                var previousSummary = former?.1
                previousSummary?.messages = []
                if position != former?.0 || summary != previousSummary {
                    try database.run("""
                        INSERT INTO rooms (id, position, payload) VALUES (?, ?, ?)
                        ON CONFLICT(id) DO UPDATE SET position = excluded.position, payload = excluded.payload
                        """, [.text(room.id.uuidString), .integer(Int64(position)), .blob(try encoder.encode(summary))])
                    changed = true
                }
                if try saveMessages(room.messages, previous: former?.1.messages ?? [], roomId: room.id.uuidString) {
                    changed = true
                }
            }
            // Change secrets after validating the revision and executing all room/message writes.
            for agent in state.agents where agent.driver == .openAIAPI {
                if !agent.apiKey.isEmpty, keys[agent.id] != agent.apiKey {
                    try writeKey(agent.apiKey, id: agent.id)
                    nextKeys[agent.id] = agent.apiKey
                    changed = true
                } else if agent.apiKey.isEmpty, keys[agent.id] != nil || legacyCredentials.contains(agent.id) {
                    try removeKey(agent.id)
                    nextKeys.removeValue(forKey: agent.id)
                    clearedKeys.append(agent.id)
                    try setMetadata("credential-deleted-" + agent.id, data: Data([1]))
                    changed = true
                }
            }
            if changed {
                let revision = Data(UUID().uuidString.utf8)
                try setMetadata("state-revision", data: revision)
                return revision
            }
            return lastStateRevision
        }
        keys = nextKeys
        lastStateRevision = revision
        lastHeader = headerBytes
        lastRooms = state.rooms
        legacyCredentials.subtract(clearedKeys)
    }

    func loadUsage() throws -> [UsageLedgerEntry] {
        var result: [UsageLedgerEntry] = []
        if try metadata("usage") == nil {
            result = try readLegacy([UsageLedgerEntry].self, file: usageJSON) ?? []
            legacyUsage = result
        } else {
            try database.rows("SELECT payload FROM usage ORDER BY rowid") { row in
                result.append(try decoder.decode(UsageLedgerEntry.self, from: LocalSQLite.data(row, 0)))
            }
            lastUsage = result
        }
        usageLoaded = true
        return result
    }

    func saveUsage(_ usage: [UsageLedgerEntry]) throws {
        guard !readOnly, usageLoaded else { throw LocalSQLite.Failure(message: "原用量数据尚未读取或只读，保存已暂停。") }
        let old = Dictionary(lastUsage.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let present = Set(usage.map(\.id))
        let changes = usage.filter { old[$0.id] != $0 }
        try database.transaction {
            if try metadata("usage") == nil { try setMetadata("usage", data: Data([1])) }
            try database.changes("DELETE FROM usage WHERE id = ?", old.keys.filter { !present.contains($0) }.map { [.text($0.uuidString)] })
            try database.changes("""
                INSERT INTO usage(id, payload) VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET payload = excluded.payload
                """, try changes.map { [.text($0.id.uuidString), .blob(try encoder.encode($0))] })
        }
        lastUsage = usage
        legacyUsage.removeAll()
    }

    func appendUsage(_ entry: UsageLedgerEntry) throws {
        guard !readOnly, usageLoaded else { throw LocalSQLite.Failure(message: "原用量数据尚未读取或只读，保存已暂停。") }
        if try metadata("usage") == nil {
            try saveUsage(legacyUsage + [entry])
            return
        }
        try database.run("INSERT OR IGNORE INTO usage(id, payload) VALUES (?, ?)",
                         [.text(entry.id.uuidString), .blob(try encoder.encode(entry))])
        if sqlite3_changes(database.handle) > 0 { lastUsage.append(entry) }
    }

    private func saveMessages(_ messages: [ChatMessage], previous: [ChatMessage], roomId: String) throws -> Bool {
        let sameStorage = messages.withUnsafeBufferPointer { new in
            previous.withUnsafeBufferPointer { old in new.count == old.count && new.baseAddress == old.baseAddress }
        }
        if sameStorage { return false }
        let commonCount = min(messages.count, previous.count)
        let different = messages.indices.filter { $0 >= commonCount || messages[$0] != previous[$0] }
        if messages.count < previous.count {
            try database.run("DELETE FROM messages WHERE room_id = ? AND position >= ?", [.text(roomId), .integer(Int64(messages.count))])
        }
        try database.changes("""
            INSERT INTO messages (room_id, position, payload) VALUES (?, ?, ?)
            ON CONFLICT(room_id, position) DO UPDATE SET payload = excluded.payload
            """, try different.map { [.text(roomId), .integer(Int64($0)), .blob(try encoder.encode(messages[$0]))] })
        return !different.isEmpty || messages.count < previous.count
    }

    private func metadata(_ key: String) throws -> Data? {
        var result: Data?
        try database.rows("SELECT payload FROM metadata WHERE key = ?", [.text(key)]) { result = LocalSQLite.data($0, 0) }
        return result
    }

    private func setMetadata(_ key: String, data: Data) throws {
        try database.run("INSERT OR REPLACE INTO metadata (key, payload) VALUES (?, ?)", [.text(key), .blob(data)])
    }

    private func readLegacy<T: Decodable>(_ type: T.Type, file: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let legacyDecoder = JSONDecoder()
        legacyDecoder.dateDecodingStrategy = .iso8601
        return try legacyDecoder.decode(type, from: Data(contentsOf: file))
    }

    private func keyQuery(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.cracker.crackcrew.providers." + credentialNamespace,
         kSecAttrAccount as String: id]
    }

    private func readKey(_ id: String) throws -> String? {
        var query = keyQuery(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var data: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &data)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = data as? Data else { throw credentialError(status) }
        return String(data: data, encoding: .utf8)
    }

    private func writeKey(_ key: String, id: String) throws {
        var query = keyQuery(id)
        let values = [kSecValueData as String: Data(key.utf8)]
        let updated = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw credentialError(updated) }
        query[kSecValueData as String] = Data(key.utf8)
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw credentialError(status) }
    }

    private func removeKey(_ id: String) throws {
        let status = SecItemDelete(keyQuery(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw credentialError(status) }
    }

    private func credentialError(_ status: OSStatus) -> LocalSQLite.Failure {
        LocalSQLite.Failure(message: "无法访问成员的钥匙串凭证（\(status)）。")
    }
}
