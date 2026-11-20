import Testing
@testable import OmiSecrets

@Suite struct VaultTests {
    @Test func storesAllKeysInOneItemAndMigratesLegacy() throws {
        let backing = InMemorySecretStore()
        try backing.set("provider.openai", "legacy-key")
        let vault = VaultSecretStore(backing: backing)
        try vault.set("backup.key", "abc")
        #expect(try vault.get("backup.key") == "abc")
        #expect(try vault.get("provider.openai") == "legacy-key")
        #expect(try backing.get("provider.openai") == nil)         // migrated + deleted
        #expect(try backing.get(VaultSecretStore.itemKey) != nil)
        // A fresh instance reads everything from the single item.
        let again = VaultSecretStore(backing: backing)
        #expect(try again.get("provider.openai") == "legacy-key")
        try again.delete("backup.key")
        #expect(try VaultSecretStore(backing: backing).get("backup.key") == nil)
    }
}
