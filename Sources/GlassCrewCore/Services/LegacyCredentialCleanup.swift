import CryptoKit
import Darwin
import Foundation

/// Only counts and change tokens leave the persistence actor.
public struct CredentialPreview: Equatable, Sendable {
    public let count: Int
    public let canRestore: Bool
    fileprivate let fingerprint: Data
    fileprivate let backupFingerprint: Data?
}

/// Operates on the fixed legacy file only. The current SQLite profile is authoritative.
struct LegacyCredentialCleanup {
    let file: URL
    let recoveryKeys: any ProfileSecrets
    private var archive: URL { file.deletingLastPathComponent().appendingPathComponent(".legacy-state.sealed") }
    private let account = "state-json-v1"
    private let changed = LocalSQLite.Failure(message: "旧配置或恢复副本已改变，请重新检查。")
    private let unavailable = LocalSQLite.Failure(message: "无法验证加密恢复副本，已保留原文件。")

    private func read(_ url: URL) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw unavailable
        }
        let stream = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? stream.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
              info.st_uid == getuid(), info.st_size <= 128 * 1024 * 1024 else {
            throw LocalSQLite.Failure(message: "旧文件类型、所有者或大小不符合清理条件，未修改文件。")
        }
        return try stream.readToEnd() ?? Data()
    }

    private func sanitized(_ raw: Data) throws -> (bytes: Data, count: Int) {
        guard var record = try JSONSerialization.jsonObject(with: raw) as? [String: Any],
              var agents = record["agents"] as? [[String: Any]] else { throw changed }
        var count = 0
        for i in agents.indices {
            guard let value = agents[i]["apiKey"], !(value is NSNull) else { continue }
            guard let key = value as? String else { throw changed }
            if !key.isEmpty {
                agents[i]["apiKey"] = ""
                count += 1
            }
        }
        guard count > 0 else { return (raw, 0) }
        record["agents"] = agents
        let bytes = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
        guard let roundTrip = try JSONSerialization.jsonObject(with: bytes) as? NSDictionary,
              roundTrip.isEqual(record as NSDictionary) else { throw changed }
        return (bytes, count)
    }

    private func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    func preview() throws -> CredentialPreview {
        let original = try read(file)
        let count = try original.map { try sanitized($0).count } ?? 0
        let backup = try read(archive)
        let fingerprint = digest(original ?? Data())
        return CredentialPreview(count: count, canRestore: original != nil && count == 0 &&
                                 backup?.prefix(32) == fingerprint, fingerprint: fingerprint,
                                 backupFingerprint: backup.map(digest))
    }

    private func recoveryKey(create: Bool) throws -> SymmetricKey {
        var encoded = try recoveryKeys.readKey(account)
        if encoded == nil && create {
            let key = SymmetricKey(size: .bits256)
            let value = key.withUnsafeBytes { Data($0).base64EncodedString() }
            try recoveryKeys.writeKey(value, id: account)
            encoded = try recoveryKeys.readKey(account)
            guard encoded == value else { throw unavailable }
        }
        guard let encoded, let bytes = Data(base64Encoded: encoded), bytes.count == 32 else { throw unavailable }
        return SymmetricKey(data: bytes)
    }

    private func decrypt(_ data: Data, using key: SymmetricKey) throws -> Data {
        guard data.count > 32 else { throw unavailable }
        let box = try AES.GCM.SealedBox(combined: data.dropFirst(32))
        return try AES.GCM.open(box, using: key, authenticating: data.prefix(32))
    }

    func apply(_ plan: CredentialPreview, restore: Bool) throws {
        guard try preview() == plan, let original = try read(file), digest(original) == plan.fingerprint else { throw changed }
        let output: Data
        let backup = try read(archive)
        guard backup.map(digest) == plan.backupFingerprint else { throw changed }
        if restore {
            guard plan.canRestore, let backup else { throw changed }
            output = try decrypt(backup, using: recoveryKey(create: false))
            guard try sanitized(output).bytes == original else { throw changed }
        } else {
            guard plan.count > 0 else { throw changed }
            output = try sanitized(original).bytes
            let key = try recoveryKey(create: backup == nil)
            let fingerprint = digest(output)
            if let backup {
                // A previous attempt may have stopped between publishing the backup and the clean file.
                guard backup.prefix(32) == fingerprint, try decrypt(backup, using: key) == original else { throw changed }
            } else {
                guard let sealed = try AES.GCM.seal(original, using: key, authenticating: fingerprint).combined else { throw unavailable }
                try publish(fingerprint + sealed, to: archive, replacing: nil)
            }
            guard let saved = try read(archive), saved.prefix(32) == fingerprint,
                  try decrypt(saved, using: key) == original else { throw unavailable }
        }
        try publish(output, to: file, replacing: original)
    }

    private func publish(_ bytes: Data, to url: URL, replacing old: Data?) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".crew-" + UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close(); try? FileManager.default.removeItem(at: temp) }
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
        guard try read(url) == old else { throw changed }
        if old == nil {
            guard link(temp.path, url.path) == 0 else { throw unavailable }
        } else {
            guard rename(temp.path, url.path) == 0 else { throw unavailable }
        }
    }
}
