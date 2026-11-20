import Foundation
import OmiFoundation
import Security
import Synchronization

/// Generic-password Keychain items: service `com.voicely.omi`, account = key name,
/// `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never synchronized to iCloud.
///
/// The data-protection keychain is tried first; if the binary lacks the entitlement for it
/// (`errSecMissingEntitlement`, common for locally signed SwiftPM builds) the store falls back to the
/// login keychain for the rest of the process lifetime.
public final class KeychainStore: SecretStore {
    public let service: String
    private let useDataProtection: Mutex<Bool>

    public init(service: String = OmiIdentifiers.keychainService, preferDataProtectionKeychain: Bool = true) {
        self.service = service
        useDataProtection = Mutex(preferDataProtectionKeychain)
    }

    public func get(_ key: String) throws -> String? {
        try withFallback { dataProtection in
            var query = baseQuery(key, dataProtection: dataProtection)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            switch status {
            case errSecSuccess:
                guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
                    throw OmiError(.keychainFailed, underlying: "undecodable item")
                }
                return value
            case errSecItemNotFound:
                return nil
            default:
                throw KeychainStatus(status)
            }
        }
    }

    public func set(_ key: String, _ value: String) throws {
        let data = Data(value.utf8)
        try withFallback { dataProtection in
            let query = baseQuery(key, dataProtection: dataProtection)
            let update: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
            switch status {
            case errSecSuccess:
                return
            case errSecItemNotFound:
                var add = query
                add[kSecValueData as String] = data
                add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                let addStatus = SecItemAdd(add as CFDictionary, nil)
                guard addStatus == errSecSuccess else { throw KeychainStatus(addStatus) }
            default:
                throw KeychainStatus(status)
            }
        }
    }

    public func delete(_ key: String) throws {
        try withFallback { dataProtection in
            let status = SecItemDelete(baseQuery(key, dataProtection: dataProtection) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainStatus(status) }
        }
    }

    // MARK: Private

    private struct KeychainStatus: Error {
        let status: OSStatus
        init(_ status: OSStatus) { self.status = status }
    }

    private func baseQuery(_ key: String, dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: false,
        ]
        if dataProtection { query[kSecUseDataProtectionKeychain as String] = true }
        return query
    }

    private func withFallback<T>(_ body: (Bool) throws -> T) throws -> T {
        let dataProtection = useDataProtection.withLock { $0 }
        do {
            return try body(dataProtection)
        } catch let error as KeychainStatus where dataProtection && error.status == errSecMissingEntitlement {
            useDataProtection.withLock { $0 = false }
            Log.event(.app, "keychain_fallback_login_keychain", level: .notice)
            return try mapped { try body(false) }
        } catch {
            return try mapped { throw error }
        }
    }

    private func mapped<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as KeychainStatus {
            let omi = OmiError(.keychainFailed, underlying: "OSStatus \(error.status)")
            Log.error(.app, omi, context: "keychain")
            throw omi
        }
    }
}
