import Foundation
import OmiSecrets

/// Gives the LLM providers the Nument device token as their API key (managed AI). Provider-key reads get the
/// token; every other secret goes to `fallback` (the app's vault). The token itself lives in `account.json`.
public final class ManagedKeyStore: SecretStore, Sendable {
    private let token: @Sendable () -> String?
    private let fallback: (any SecretStore)?

    public init(fallback: (any SecretStore)? = nil, token: @escaping @Sendable () -> String?) {
        self.token = token
        self.fallback = fallback
    }

    public func get(_ key: String) throws -> String? {
        if Self.isProviderKey(key) { return token() }
        return try fallback?.get(key)
    }

    public func set(_ key: String, _ value: String) throws {
        guard !Self.isProviderKey(key) else { return }   // provider keys aren't user-settable in Nument
        try fallback?.set(key, value)
    }

    public func delete(_ key: String) throws {
        guard !Self.isProviderKey(key) else { return }
        try fallback?.delete(key)
    }

    static func isProviderKey(_ key: String) -> Bool { key.hasPrefix("provider.") && key.hasSuffix(".apiKey") }
}
