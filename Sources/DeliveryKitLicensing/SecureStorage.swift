import Foundation
import Security

/// Where the license, device ID and clock floor are kept. ``KeychainStorage`` in an app;
/// ``InMemoryStorage`` in tests and SwiftUI previews.
public protocol SecureStorage: Sendable {
    func read(_ account: String) -> String?
    /// Returns nil only for a missing item. Throw if storage is inaccessible.
    func readChecked(_ account: String) throws -> String?
    func write(_ value: String, for account: String)
    func delete(_ account: String)
}

public extension SecureStorage {
    func readChecked(_ account: String) throws -> String? { read(account) }
}

/// Generic-password items in the login Keychain, one per account, under one service name.
///
/// The Keychain rather than `UserDefaults`: a preferences file is easy to copy to another Mac
/// and easy to delete, and deleting it would hand out a fresh free trial.
public struct KeychainStorage: SecureStorage {
    public let service: String

    /// - Parameter service: The Keychain service name, such as `com.example.kite.license`.
    public init(service: String) {
        self.service = service
    }

    private func query(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    public func read(_ account: String) -> String? {
        try? readChecked(account)
    }

    public func readChecked(_ account: String) throws -> String? {
        var query = query(account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return String(data: data, encoding: .utf8)
    }

    public func write(_ value: String, for account: String) {
        let data = Data(value.utf8)
        let query = query(account)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    public func delete(_ account: String) {
        SecItemDelete(query(account) as CFDictionary)
    }
}

/// Storage that lives only as long as the object. For tests and previews.
public final class InMemoryStorage: SecureStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String]

    public init(_ values: [String: String] = [:]) {
        self.values = values
    }

    public func read(_ account: String) -> String? {
        lock.withLock { values[account] }
    }

    public func write(_ value: String, for account: String) {
        lock.withLock { values[account] = value }
    }

    public func delete(_ account: String) {
        _ = lock.withLock { values.removeValue(forKey: account) }
    }
}

/// The accounts the package keeps under its Keychain service.
enum StorageKey {
    static let license = "license"
    static let deviceID = "deviceID"
    static let lastSeen = "lastSeen"
    static let lockReason = "lockReason"
    static let refreshFailures = "refreshFailures"
    static let refreshNotBefore = "refreshNotBefore"
    static let offer = "offer"
    static let activatedAt = "activatedAt"
    static let legacyImported = "legacyImported"
}
