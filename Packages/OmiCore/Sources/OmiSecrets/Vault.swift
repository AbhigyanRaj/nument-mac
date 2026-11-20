import Foundation
import OmiFoundation
import Synchronization

/// All secrets in ONE Keychain item ("omi.vault", a JSON map), read once and cached in memory.
///
/// Locally signed builds have no Team ID, so the login keychain ties each item's access to the binary's
/// code hash: every new build re-asks per item, and the read blocks the calling thread until answered.
/// One item means at most one "allow" prompt per app update, at launch, and none afterwards.
/// Older per-key items are migrated on first read and then deleted.
public final class VaultSecretStore: SecretStore {
    public static let itemKey = "omi.vault"
    private let backing: any SecretStore
    private let cache = Mutex<[String: String]?>(nil)

    public init(backing: any SecretStore = KeychainStore()) {
        self.backing = backing
    }

    /// Loads the vault now (call early, off the main thread when possible).
    public func preload() { _ = try? snapshot() }

    public func get(_ key: String) throws -> String? {
        if let v = try snapshot()[key] { return v }
        // Migrate a legacy per-key item, if any.
        guard key != Self.itemKey, let legacy = try? backing.get(key) else { return nil }
        try set(key, legacy)
        try? backing.delete(key)
        return legacy
    }

    public func set(_ key: String, _ value: String) throws {
        var map = try snapshot()
        guard map[key] != value else { return }
        map[key] = value
        try write(map)
    }

    public func delete(_ key: String) throws {
        var map = try snapshot()
        if map.removeValue(forKey: key) != nil { try write(map) }
        try? backing.delete(key)
    }

    // MARK: Private

    private func snapshot() throws -> [String: String] {
        if let c = cache.withLock({ $0 }) { return c }
        var map: [String: String] = [:]
        if let json = try backing.get(Self.itemKey), let data = json.data(using: .utf8) {
            map = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
        }
        cache.withLock { if $0 == nil { $0 = map } }
        return cache.withLock { $0 ?? map }
    }

    private func write(_ map: [String: String]) throws {
        let data = try JSONEncoder().encode(map)
        try backing.set(Self.itemKey, String(decoding: data, as: UTF8.self))
        cache.withLock { $0 = map }
    }
}
