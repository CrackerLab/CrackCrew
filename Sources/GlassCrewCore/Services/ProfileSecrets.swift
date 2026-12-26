import Foundation
import Security

protocol ProfileSecrets {
    func readKey(_ id: String) throws -> String?
    func writeKey(_ key: String, id: String) throws
    func removeKey(_ id: String) throws
}

struct ProfileKeychain: ProfileSecrets {
    let credentialNamespace: String

    private func keyQuery(_ id: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.cracker.crackcrew.providers." + credentialNamespace,
         kSecAttrAccount as String: id]
    }

    func readKey(_ id: String) throws -> String? {
        var query = keyQuery(id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var data: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &data)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = data as? Data else { throw credentialError(status) }
        guard let decoded = String(data: data, encoding: .utf8) else { throw credentialError(errSecDecode) }
        return decoded
    }

    func writeKey(_ key: String, id: String) throws {
        var query = keyQuery(id)
        let values = [kSecValueData as String: Data(key.utf8)]
        let updated = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw credentialError(updated) }
        query[kSecValueData as String] = Data(key.utf8)
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw credentialError(status) }
    }

    func removeKey(_ id: String) throws {
        let status = SecItemDelete(keyQuery(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw credentialError(status) }
    }

    private func credentialError(_ status: OSStatus) -> LocalSQLite.Failure {
        LocalSQLite.Failure(message: "无法访问成员的钥匙串凭证（\(status)）。")
    }
}
