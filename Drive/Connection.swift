import Foundation
import Security

struct Connection: Codable, Equatable {
    let host: String
    var source: Source
    var token: String?
    var expires: Date?
    var summary: Snapshot?
    var checkedAt: Date?
    var historyKey: Data?
    // A non-authorizing marker for scheduled reminders, retained across sign-in expiry.
    var reportScope: String?

    var validToken: String? {
        if let expires, expires <= .now { return nil }
        return token
    }

    mutating func update(with snapshot: Snapshot, at date: Date) {
        checkedAt = date
        summary = snapshot.summary
        reportScope = source == .history && snapshot.hasArchive == true ? snapshot.archiveScope : nil
    }
}

struct Vault {
    var account = "connection"

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Bundle.main.bundleIdentifier ?? "Drive",
         kSecAttrAccount as String: account,
         kSecAttrSynchronizable as String: false]
    }

    func load() throws -> Connection? {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw StorageError.unavailable }
        return try JSONDecoder().decode(Connection.self, from: data)
    }

    func save(_ connection: Connection) throws {
        var safe = connection
        safe.summary = connection.summary?.summary
        safe.token = connection.expires == nil ? nil : connection.validToken
        if safe.token == nil || safe.source != .history { safe.historyKey = nil }
        let deviceLogin = safe.token?.hasPrefix(AtriumLogin.prefix) == true
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(safe),
            kSecAttrAccessible as String: deviceLogin ? kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly : kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, rhs in rhs } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw StorageError.unavailable }
    }

    func delete() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StorageError.unavailable }
    }

    enum StorageError: Error { case unavailable }
}
