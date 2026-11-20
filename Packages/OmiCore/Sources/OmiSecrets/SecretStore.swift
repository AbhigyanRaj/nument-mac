import Foundation
import OmiFoundation
import Synchronization

/// Key/value secret storage (Step 3.7). Values are never logged.
public protocol SecretStore: Sendable {
    func get(_ key: String) throws -> String?
    func set(_ key: String, _ value: String) throws
    func delete(_ key: String) throws
}

/// Well-known secret keys (Keychain account names).
public enum SecretKey {
    public static let bridgeToken = "bridge.token"

    public static func providerAPIKey(_ providerID: String) -> String { "provider.\(providerID).apiKey" }
    public static func googleRefreshToken(accountID: String) -> String { "google.\(accountID).refreshToken" }
}

/// Thread-safe in-memory store for tests and previews.
public final class InMemorySecretStore: SecretStore {
    private let storage: Mutex<[String: String]>

    public init(_ initial: [String: String] = [:]) {
        storage = Mutex(initial)
    }

    public func get(_ key: String) throws -> String? {
        storage.withLock { $0[key] }
    }

    public func set(_ key: String, _ value: String) throws {
        storage.withLock { $0[key] = value }
    }

    public func delete(_ key: String) throws {
        storage.withLock { _ = $0.removeValue(forKey: key) }
    }

    /// Keys currently stored (tests only — never expose values).
    public var keys: [String] { storage.withLock { $0.keys.sorted() } }
}
