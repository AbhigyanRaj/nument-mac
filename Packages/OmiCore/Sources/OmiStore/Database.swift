import Foundation
import GRDB
import OmiFoundation

/// The app database (Step 3.9): a migrated `DatabaseWriter` plus helpers.
/// File-backed databases use a WAL `DatabasePool`; tests use an in-memory `DatabaseQueue`.
public final class OmiDatabase: Sendable {
    public let writer: any DatabaseWriter
    /// nil for in-memory databases.
    public let url: URL?

    private init(writer: any DatabaseWriter, url: URL?) {
        self.writer = writer
        self.url = url
    }

    /// Connection configuration: foreign keys on, `busy_timeout = 3000`.
    public static func configuration() -> Configuration {
        var config = Configuration()
        config.foreignKeysEnabled = true
        config.busyMode = .timeout(3)
        // GRDB gives pool readers their own (longer) timeout; the plan wants 3 s on every connection.
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA busy_timeout = 3000")
        }
        config.label = "omi"
        return config
    }

    /// Opens (creating if needed) and migrates the database at `url`. WAL mode comes with `DatabasePool`.
    public static func open(at url: URL) throws -> OmiDatabase {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let pool = try DatabasePool(path: url.path, configuration: configuration())
        do {
            try OmiMigrations.migrator.migrate(pool)
        } catch {
            try? pool.close()
            throw error
        }
        return OmiDatabase(writer: pool, url: url)
    }

    /// A fresh, fully migrated in-memory database (tests, `omi-eval`).
    public static func inMemory() throws -> OmiDatabase {
        let queue = try DatabaseQueue(configuration: configuration())
        try OmiMigrations.migrator.migrate(queue)
        return OmiDatabase(writer: queue, url: nil)
    }

    /// Wraps an existing writer without migrating (tests of partial migrations).
    public static func wrapping(_ writer: any DatabaseWriter) -> OmiDatabase {
        OmiDatabase(writer: writer, url: nil)
    }

    /// `PRAGMA quick_check` — true when the result is `ok`. Timed against `Budgets.dbQuickCheck`.
    public func quickCheck() throws -> Bool {
        let span = Perf.begin(.dbQuickCheck)
        defer { span.end() }
        return try writer.read { db in try Self.quickCheck(db) }
    }

    public func close() throws {
        try writer.close()
    }

    static func quickCheck(_ db: Database) throws -> Bool {
        let rows = try String.fetchAll(db, sql: "PRAGMA quick_check")
        return rows == ["ok"]
    }

    /// Applied migration identifiers, in order.
    public func appliedMigrations() throws -> [String] {
        try writer.read { db in try OmiMigrations.migrator.appliedIdentifiers(db) }.sorted {
            (OmiMigrations.identifiers.firstIndex(of: $0) ?? .max) < (OmiMigrations.identifiers.firstIndex(of: $1) ?? .max)
        }
    }
}

// MARK: - Launch check and corrupt-file recovery

public enum DatabaseOpenOutcome: Sendable, Equatable {
    /// File was missing or passed `quick_check`.
    case healthy
    /// Corrupt file moved aside; the newest backup was restored.
    case restoredFromBackup(corruptCopy: URL)
    /// Corrupt file moved aside; no usable backup, so a fresh database was created.
    case startedFresh(corruptCopy: URL)

    /// One-line notice for the owner (nil when healthy).
    public var notice: OmiError? {
        switch self {
        case .healthy: return nil
        case .restoredFromBackup: return OmiError(.databaseRestored)
        case .startedFresh: return OmiError(.databaseReset)
        }
    }
}

public struct OpenedDatabase: Sendable {
    public let database: OmiDatabase
    public let outcome: DatabaseOpenOutcome
}

/// Restores the newest backup to the given URL. Returns false when there is no backup (Step 32 provides one).
public typealias BackupRestorer = @Sendable (_ destination: URL) throws -> Bool

extension OmiDatabase {
    /// Launch path: open, `quick_check`, and on failure move the file to `omi.sqlite.corrupt-<date>`,
    /// restore the newest backup if any, else start fresh.
    public static func openRecovering(
        at url: URL, clock: any OmiClock = SystemClock(), restoreBackup: BackupRestorer? = nil
    ) throws -> OpenedDatabase {
        let existed = FileManager.default.fileExists(atPath: url.path)
        do {
            if let db = try openChecked(url) { return OpenedDatabase(database: db, outcome: .healthy) }
        } catch {
            // Missing file and open still failed: a real I/O problem, not corruption.
            if !existed { throw error }
        }

        let corruptCopy = try moveAside(url, clock: clock)
        Log.event(.store, "db_corrupt_moved_aside", level: .error)

        if let restoreBackup, (try? restoreBackup(url)) == true {
            if let db = try? openChecked(url) {
                Log.event(.store, "db_restored_from_backup", level: .notice)
                return OpenedDatabase(database: db, outcome: .restoredFromBackup(corruptCopy: corruptCopy))
            }
            // The backup itself is bad: set it aside too and start fresh.
            _ = try? moveAside(url, clock: clock, suffix: "badbackup")
        }
        let fresh = try open(at: url)
        Log.event(.store, "db_started_fresh", level: .notice)
        return OpenedDatabase(database: fresh, outcome: .startedFresh(corruptCopy: corruptCopy))
    }

    /// Opens and runs `quick_check`. Returns nil (after closing) when the check fails; throws when opening fails.
    private static func openChecked(_ url: URL) throws -> OmiDatabase? {
        let db = try open(at: url)
        if (try? db.quickCheck()) == true { return db }
        try? db.close()
        return nil
    }

    /// Moves the database and its `-wal` / `-shm` siblings to `<name>.corrupt-<yyyyMMdd-HHmmss>`.
    @discardableResult
    static func moveAside(_ url: URL, clock: any OmiClock, suffix: String = "corrupt") throws -> URL {
        let fm = FileManager.default
        let stamp = timestamp(clock.now)
        var target = url.deletingLastPathComponent().appendingPathComponent("\(url.lastPathComponent).\(suffix)-\(stamp)")
        var n = 1
        while fm.fileExists(atPath: target.path) {
            n += 1
            target = url.deletingLastPathComponent()
                .appendingPathComponent("\(url.lastPathComponent).\(suffix)-\(stamp)-\(n)")
        }
        if fm.fileExists(atPath: url.path) {
            try fm.moveItem(at: url, to: target)
        }
        for sibling in ["-wal", "-shm"] {
            let src = URL(fileURLWithPath: url.path + sibling)
            if fm.fileExists(atPath: src.path) {
                try? fm.moveItem(at: src, to: URL(fileURLWithPath: target.path + sibling))
            }
        }
        return target
    }

    private static func timestamp(_ date: Date) -> String {
        let c = Calendar(identifier: .gregorian).dateComponents(
            in: .current, from: date)
        func pad(_ v: Int?, _ width: Int = 2) -> String {
            let s = String(v ?? 0)
            return String(repeating: "0", count: max(0, width - s.count)) + s
        }
        return "\(pad(c.year, 4))\(pad(c.month))\(pad(c.day))-\(pad(c.hour))\(pad(c.minute))\(pad(c.second))"
    }
}
