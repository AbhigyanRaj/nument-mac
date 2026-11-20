import Foundation
import Testing
@testable import OmiSecrets

// Only the in-memory store is exercised: tests never touch the real Keychain.

@Suite struct SecretStoreTests {
    @Test func setGetOverwriteDelete() throws {
        let store: any SecretStore = InMemorySecretStore()
        #expect(try store.get("bridge.token") == nil)
        try store.set("bridge.token", "abc")
        #expect(try store.get("bridge.token") == "abc")
        try store.set("bridge.token", "def")
        #expect(try store.get("bridge.token") == "def")
        try store.delete("bridge.token")
        #expect(try store.get("bridge.token") == nil)
        try store.delete("bridge.token")  // deleting a missing key is fine
    }

    @Test func keyNames() {
        #expect(SecretKey.providerAPIKey("et-openai") == "provider.et-openai.apiKey")
        #expect(SecretKey.googleRefreshToken(accountID: "42") == "google.42.refreshToken")
        #expect(SecretKey.bridgeToken == "bridge.token")
    }

    @Test func concurrentAccessIsSafe() async throws {
        let store = InMemorySecretStore()
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<200 {
                group.addTask { try? store.set("k\(i % 10)", "v\(i)") }
            }
        }
        #expect(store.keys.count == 10)
    }

    @Test func keychainStoreDefaults() {
        // Construction only; no Keychain calls.
        #expect(KeychainStore().service == "com.voicely.omi")
    }
}
