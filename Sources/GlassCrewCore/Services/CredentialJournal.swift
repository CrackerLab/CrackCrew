import CryptoKit
import Foundation

/// SQLite and Keychain cannot commit together. Publish an encrypted undo record
/// before changing Keychain, then remove it in the same commit as the new header.
/// The random wrapping key lives only in the profile's recovery keychain service.
struct CredentialJournal {
    struct Change: Codable {
        let id: String
        let before: String?
        let after: String?
    }

    private let account = "credential-rollback-v1"
    private let failure = LocalSQLite.Failure(message: "无法核对上次凭据保存。请检查钥匙串权限并重新打开。")
    let database: LocalSQLite
    let credentials: any ProfileSecrets
    let recovery: any ProfileSecrets

    func pending() throws -> Data? {
        var data: Data?
        try database.rows("SELECT payload FROM metadata WHERE key='credential-journal-v1'") {
            data = LocalSQLite.data($0, 0)
        }
        return data
    }

    // Caller holds BEGIN IMMEDIATE. The revision binds the record to this header.
    func stage(_ changes: [Change], revision: Data?) throws -> Data {
        let key = SymmetricKey(size: .bits256)
        let encoded = key.withUnsafeBytes { Data($0).base64EncodedString() }
        let plain = try JSONEncoder().encode(changes)
        guard let sealed = try AES.GCM.seal(plain, using: key, authenticating: revision ?? Data()).combined else {
            throw failure
        }
        try recovery.writeKey(encoded, id: account)
        guard try recovery.readKey(account) == encoded else { throw failure }
        try database.run("INSERT INTO metadata(key,payload) VALUES ('credential-journal-v1',?)", [.blob(sealed)])
        return sealed
    }

    func finish() throws {
        try database.run("DELETE FROM metadata WHERE key='credential-journal-v1'")
    }

    // Never retire the key for an in-flight or later transaction.
    func discardUnusedKey() {
        try? database.transaction {
            if try pending() == nil { try recovery.removeKey(account) }
        }
    }

    func move(_ change: Change, restoring: Bool) throws {
        let source = restoring ? change.after : change.before
        let target = restoring ? change.before : change.after
        let current = try credentials.readKey(change.id)
        if current == target { return }
        guard current == source else { throw failure }
        if let target { try credentials.writeKey(target, id: change.id) }
        else { try credentials.removeKey(change.id) }
        guard try credentials.readKey(change.id) == target else { throw failure }
    }

    /// Retrying after a second interruption is safe. Refuse to overwrite values
    /// that no longer match either side of the original transaction.
    func recover(expected: Data? = nil, revision: () throws -> Data?) throws {
        try database.transaction {
            guard let sealed = try pending() else { return }
            guard expected == nil || sealed == expected,
                  let encoded = try recovery.readKey(account),
                  let bytes = Data(base64Encoded: encoded), bytes.count == 32 else { throw failure }
            let box = try AES.GCM.SealedBox(combined: sealed)
            let plain = try AES.GCM.open(box, using: SymmetricKey(data: bytes),
                                         authenticating: try revision() ?? Data())
            let changes = try JSONDecoder().decode([Change].self, from: plain)
            for change in changes.reversed() { try move(change, restoring: true) }
            try finish()
        }
        discardUnusedKey()
    }
}
