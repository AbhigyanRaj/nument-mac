import CryptoKit
import Foundation
import GRDB
import OmiFoundation
import Testing
@testable import OmiStore

@Suite struct BackupTests {
    @Test func backupAndRestoreRoundTrip() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omi-bak-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try OmiDatabase.inMemory()
        _ = try await FeatureRequestRepository(db).add(utterance: "control my TV", feature: "tv")
        let key = SymmetricKey(size: .bits256)
        let file = try BackupManager(database: db, folder: dir).backup(key: key)
        #expect(FileManager.default.fileExists(atPath: file.path))

        let restored = dir.appendingPathComponent("restored.sqlite")
        try BackupManager.restore(file, key: key, to: restored)
        let q = try DatabaseQueue(path: restored.path)
        let count = try await q.read { try Int.fetchOne($0, sql: "SELECT count(*) FROM feature_request") }
        #expect(count == 1)

        #expect(throws: (any Error).self) { try BackupManager.restore(file, key: SymmetricKey(size: .bits256), to: dir.appendingPathComponent("bad.sqlite")) }
    }

    @Test func recoveryPhraseRoundTrip() {
        let key = SymmetricKey(size: .bits256)
        let phrase = RecoveryPhrase.encode(key)
        #expect(phrase.count == 24)
        #expect(Set(RecoveryPhrase.words).count == 2048)
        let back = RecoveryPhrase.decode(phrase)
        #expect(back.map { k in k.withUnsafeBytes { Array($0) } } == key.withUnsafeBytes { Array($0) })
        #expect(RecoveryPhrase.decode(Array(phrase.dropLast())) == nil)
    }
}
