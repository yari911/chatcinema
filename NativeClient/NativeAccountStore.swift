import Foundation
import Security

struct NativeAPIConfiguration: Codable {
    let apiID: Int
    let apiHash: String
    var valid: Bool { apiID > 0 && apiHash.range(of: "^[a-fA-F0-9]{32}$", options: .regularExpression) != nil }
}

enum NativeAccountStore {
    private static let service = "local.prototype.ChatCinema.native"
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
    private static func read(_ account: String) throws -> Data? {
        var q = query(account); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = value as? Data else { throw TelegramClientFailure.notReady }
        return data
    }
    private static func write(_ account: String, data: Data) throws {
        let q = query(account)
        let status = SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var insert = q; insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw TelegramClientFailure.notReady }
        } else if status != errSecSuccess { throw TelegramClientFailure.notReady }
    }
    static func configuration() throws -> NativeAPIConfiguration? {
        guard let data = try read("api-configuration") else { return nil }
        let value = try JSONDecoder().decode(NativeAPIConfiguration.self, from: data)
        guard value.valid else { throw TelegramClientFailure.invalidConfiguration }
        return value
    }
    static func save(_ value: NativeAPIConfiguration) throws {
        guard value.valid else { throw TelegramClientFailure.invalidConfiguration }
        try write("api-configuration", data: JSONEncoder().encode(value))
    }
    // Own key, generated only when the person starts this app's account setup.
    static func databaseKey() throws -> String {
        if let data = try read("database-key") {
            guard data.count == 32 else { throw TelegramClientFailure.invalidConfiguration }
            return data.base64EncodedString()
        }
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { bytes in SecRandomCopyBytes(kSecRandomDefault, 32, bytes.baseAddress!) }
        guard status == errSecSuccess else { throw TelegramClientFailure.notReady }
        try write("database-key", data: key)
        return key.base64EncodedString()
    }
    static func directories() throws -> (URL, URL) {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            throw TelegramClientFailure.notReady
        }
        let base = caches.appendingPathComponent("ChatCinema-TDLib", isDirectory: true)
        let db = base.appendingPathComponent("database", isDirectory: true)
        let files = base.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: db, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        return (db, files)
    }
}
