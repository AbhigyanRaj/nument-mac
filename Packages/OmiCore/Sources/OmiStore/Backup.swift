import CryptoKit
import Foundation
import GRDB
import OmiFoundation

/// Encrypted database backups (implementation.md Step 32.1).
/// Format: "OMIBAK1" (7 bytes) + AES-GCM combined box (nonce + ciphertext + tag) of the zlib-compressed SQLite file.
public struct BackupManager: Sendable {
    public let folder: URL
    let database: OmiDatabase
    let clock: any OmiClock
    static let magic = Data("OMIBAK1".utf8)

    public init(database: OmiDatabase, folder: URL, clock: any OmiClock = SystemClock()) {
        self.database = database; self.folder = folder; self.clock = clock
    }

    /// Default: iCloud Drive "Nument Backups" (falls back to Application Support if iCloud Drive isn't available).
    public static func defaultFolder() -> URL {
        let icloud = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        if FileManager.default.fileExists(atPath: icloud.path) { return icloud.appendingPathComponent("Nument Backups", isDirectory: true) }
        return AppPaths.standard.root.appendingPathComponent("Backups", isDirectory: true)
    }

    /// Creates today's backup; keeps 7 daily + 4 weekly. Returns the file written.
    @discardableResult
    public func backup(key: SymmetricKey) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("omi-backup-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let dest = try DatabaseQueue(path: tmp.path)
        try database.writer.backup(to: dest)
        try dest.close()
        let raw = try Data(contentsOf: tmp)
        let compressed = try (raw as NSData).compressed(using: .zlib) as Data
        let sealed = try AES.GCM.seal(compressed, using: key)
        guard let combined = sealed.combined else { throw OmiError(.backupFailed, underlying: "seal") }
        let name = "omi-\(DayKey.string(for: clock.now)).omibak"
        let url = folder.appendingPathComponent(name)
        try (Self.magic + combined).write(to: url, options: .atomic)
        try prune()
        return url
    }

    /// Decrypts a backup into a SQLite file at `destination` and verifies it.
    public static func restore(_ file: URL, key: SymmetricKey, to destination: URL) throws {
        let data = try Data(contentsOf: file)
        guard data.prefix(magic.count) == magic else { throw OmiError(.backupFailed, underlying: "not an Omi backup") }
        let box = try AES.GCM.SealedBox(combined: data.dropFirst(magic.count))
        let compressed = try AES.GCM.open(box, using: key)
        let raw = try (compressed as NSData).decompressed(using: .zlib) as Data
        try raw.write(to: destination, options: .atomic)
        let q = try DatabaseQueue(path: destination.path)
        let ok = try q.read { db in try String.fetchOne(db, sql: "PRAGMA quick_check") == "ok" }
        try q.close()
        guard ok else { throw OmiError(.backupFailed, underlying: "restored database failed quick_check") }
    }

    public func backups() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "omibak" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// Keep the newest 7, plus the newest backup of each of the 4 most recent ISO weeks before those.
    func prune() throws {
        let all = backups()
        guard all.count > 7 else { return }
        var keep = Set(all.prefix(7))
        var weeks = Set<String>()
        let cal = Calendar(identifier: .iso8601)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        for url in all.dropFirst(7) {
            let day = url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "omi-", with: "")
            guard let d = f.date(from: day) else { continue }
            let week = "\(cal.component(.yearForWeekOfYear, from: d))-\(cal.component(.weekOfYear, from: d))"
            if weeks.count < 4, !weeks.contains(week) { weeks.insert(week); keep.insert(url) }
        }
        for url in all where !keep.contains(url) { try FileManager.default.removeItem(at: url) }
    }
}

/// 256-bit backup key <-> 24-word recovery phrase (each word encodes 11 bits; 24×11 = 264 ≥ 256).
public enum RecoveryPhrase {
    /// Deterministic 2,048-word list built from syllables (no external word list needed; easy to read aloud).
    static let words: [String] = {
        let c = ["b", "d", "f", "g", "k", "l", "m", "n", "p", "r", "s", "t", "v", "y", "z", "ch"]
        let v = ["a", "e", "i", "o", "u", "ai", "au", "oo"]
        let e = ["n", "r", "l", "m", "s", "k", "t", "sh", "", "d", "p", "x", "ng", "th", "v", "z"]
        var out: [String] = []
        for a in c { for b in v { for d in e where out.count < 2048 { out.append(a + b + d) } } }
        return out
    }()

    public static func encode(_ key: SymmetricKey) -> [String] {
        let bytes = key.withUnsafeBytes { Array($0) } + [0]       // 264 bits
        var bits: [Bool] = bytes.flatMap { b in (0..<8).map { (b >> (7 - $0)) & 1 == 1 } }
        bits = Array(bits.prefix(264))
        return (0..<24).map { i in
            let idx = bits[(i * 11)..<(i * 11 + 11)].reduce(0) { $0 << 1 | ($1 ? 1 : 0) }
            return words[idx]
        }
    }

    public static func decode(_ phrase: [String]) -> SymmetricKey? {
        guard phrase.count == 24 else { return nil }
        var bits: [Bool] = []
        for w in phrase {
            guard let idx = words.firstIndex(of: w.lowercased()) else { return nil }
            bits += (0..<11).map { (idx >> (10 - $0)) & 1 == 1 }
        }
        let bytes: [UInt8] = (0..<32).map { i in bits[(i * 8)..<(i * 8 + 8)].reduce(0) { $0 << 1 | ($1 ? 1 : 0) } }
        return SymmetricKey(data: bytes)
    }
}
