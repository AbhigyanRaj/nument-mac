import Foundation
import GRDB
import OmiFoundation
import Testing
@testable import OmiStore

func tempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omi-store-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// Normalized schema: name → SQL for every table, index, trigger (excluding SQLite internals).
func schema(_ db: Database) throws -> [String: String] {
    let rows = try Row.fetchAll(
        db, sql: "SELECT name, sql FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'grdb_%'")
    return Dictionary(uniqueKeysWithValues: rows.map { ($0["name"] as String, $0["sql"] as String) })
}

@Suite struct MigrationTests {
    static let allTables = [
        "session", "turn", "task", "step", "llm_call", "undo_entry", "metric_daily", "feature_request",
        "entity", "episode", "fact", "fact_history", "entity_link", "open_loop", "digest", "memory_vector",
        "fact_fts", "episode_fts", "digest_fts", "turn_fts",
        "contact", "alias", "project", "chrome_profile",
        "never_send", "outbound_audit",
        "activity", "activity_fts", "clipboard_item", "clipboard_fts",
        "meeting", "meeting_segment", "meeting_fts",
        "skill", "skill_run",
        "watcher", "proactive_log", "proactive_state",
    ]

    @Test func allMigrationsApplyOnEmptyDatabase() throws {
        let db = try OmiDatabase.inMemory()
        #expect(try db.appliedMigrations() == OmiMigrations.identifiers)
        let tables = try db.writer.read { db in
            try String.fetchSet(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
        }
        for table in Self.allTables {
            #expect(tables.contains(table), "missing table \(table)")
        }
        let indexes = try db.writer.read { db in
            try String.fetchSet(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'")
        }
        for index in ["turn_session", "task_started", "step_task", "llm_call_created", "fact_subject", "contact_norm", "activity_time"] {
            #expect(indexes.contains(index), "missing index \(index)")
        }
    }

    @Test(arguments: 0..<OmiMigrations.identifiers.count)
    func upgradesFromEachPreviousVersion(_ index: Int) throws {
        let target = OmiMigrations.identifiers[index]
        let queue = try DatabaseQueue(configuration: OmiDatabase.configuration())
        try OmiMigrations.migrator.migrate(queue, upTo: target)
        #expect(try queue.read { try OmiMigrations.migrator.appliedIdentifiers($0) }.count == index + 1)
        try OmiMigrations.migrator.migrate(queue)

        let fresh = try OmiDatabase.inMemory()
        #expect(try queue.read(schema) == fresh.writer.read(schema))
    }

    @Test func checkConstraintsAndForeignKeysAreEnforced() throws {
        let db = try OmiDatabase.inMemory()
        #expect(try db.writer.read { try Int.fetchOne($0, sql: "PRAGMA foreign_keys") } == 1)
        #expect(throws: DatabaseError.self) {
            try db.writer.write { db in
                try db.execute(sql: "INSERT INTO session (id, started_at, trigger) VALUES ('s', 0, 'shout')")
            }
        }
        #expect(throws: DatabaseError.self) {
            try db.writer.write { db in
                try db.execute(sql: "INSERT INTO turn (id, session_id, role, created_at) VALUES ('t', 'nope', 'user', 0)")
            }
        }
    }

    @Test func filePoolUsesWALAndBusyTimeout() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try OmiDatabase.open(at: dir.appendingPathComponent("omi.sqlite"))
        #expect(db.writer is DatabasePool)
        let (mode, timeout, fk) = try db.writer.read { db in
            (
                try String.fetchOne(db, sql: "PRAGMA journal_mode"),
                try Int.fetchOne(db, sql: "PRAGMA busy_timeout"),
                try Int.fetchOne(db, sql: "PRAGMA foreign_keys")
            )
        }
        #expect(mode == "wal")
        #expect(timeout == 3_000)
        #expect(try db.writer.write { try Int.fetchOne($0, sql: "PRAGMA busy_timeout") } == 3_000)
        #expect(fk == 1)
        #expect(try db.quickCheck())
        try db.close()

        // Re-opening is idempotent.
        let again = try OmiDatabase.open(at: dir.appendingPathComponent("omi.sqlite"))
        #expect(try again.appliedMigrations() == OmiMigrations.identifiers)
    }

    @Test func externalContentFTSStaysInSync() throws {
        let db = try OmiDatabase.inMemory()
        try db.writer.write { db in
            try db.execute(sql: "INSERT INTO activity (id, kind, title, started_at) VALUES (1, 'page', 'Quarterly budget review', 0)")
            try db.execute(sql: "INSERT INTO clipboard_item (id, kind, text, copied_at) VALUES (1, 'text', 'remember the milk', 0)")
            try db.execute(sql: "INSERT INTO entity (id, kind, display_name, canonical_name, created_at) VALUES ('e', 'person', 'Rahul', 'rahul', 0)")
            try db.execute(
                sql: "INSERT INTO fact (id, predicate, text, type, sensitivity, confidence, importance, created_at) VALUES (1, 'likes', 'Rahul likes chai', 'preference', 'normal', 0.9, 0.5, 0)")
        }
        func count(_ sql: String) throws -> Int {
            try db.writer.read { try Int.fetchOne($0, sql: sql) ?? -1 }
        }
        #expect(try count("SELECT count(*) FROM activity_fts WHERE activity_fts MATCH 'budget'") == 1)
        #expect(try count("SELECT count(*) FROM clipboard_fts WHERE clipboard_fts MATCH 'milk'") == 1)
        #expect(try count("SELECT count(*) FROM fact_fts WHERE fact_fts MATCH 'chai'") == 1)

        try db.writer.write { db in
            try db.execute(sql: "UPDATE fact SET text = 'Rahul likes coffee' WHERE id = 1")
            try db.execute(sql: "DELETE FROM clipboard_item")
        }
        #expect(try count("SELECT count(*) FROM fact_fts WHERE fact_fts MATCH 'chai'") == 0)
        #expect(try count("SELECT count(*) FROM fact_fts WHERE fact_fts MATCH 'coffee'") == 1)
        #expect(try count("SELECT count(*) FROM clipboard_fts WHERE clipboard_fts MATCH 'milk'") == 0)
        // FTS5 integrity check passes for external-content tables.
        try db.writer.write { db in
            try db.execute(sql: "INSERT INTO fact_fts(fact_fts) VALUES ('integrity-check')")
            try db.execute(sql: "INSERT INTO clipboard_fts(clipboard_fts) VALUES ('integrity-check')")
            try db.execute(sql: "INSERT INTO activity_fts(activity_fts) VALUES ('integrity-check')")
        }
    }
}

@Suite struct RecoveryTests {
    @Test func healthyFileOpensNormally() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("omi.sqlite")
        let opened = try OmiDatabase.openRecovering(at: url)
        #expect(opened.outcome == .healthy)
        #expect(opened.outcome.notice == nil)
        try opened.database.close()
        #expect(try OmiDatabase.openRecovering(at: url).outcome == .healthy)
    }

    @Test func garbageFileIsMovedAsideAndStartsFresh() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("omi.sqlite")
        try Data(repeating: 0xAB, count: 8_192).write(to: url)

        let opened = try OmiDatabase.openRecovering(at: url, clock: ManualClock())
        guard case .startedFresh(let corrupt) = opened.outcome else {
            Issue.record("expected startedFresh, got \(opened.outcome)")
            return
        }
        #expect(corrupt.lastPathComponent.hasPrefix("omi.sqlite.corrupt-"))
        #expect(FileManager.default.fileExists(atPath: corrupt.path))
        #expect(opened.outcome.notice?.code == .databaseReset)
        #expect(try opened.database.quickCheck())
        #expect(try opened.database.appliedMigrations() == OmiMigrations.identifiers)
        _ = try await SessionRepository(opened.database).start(trigger: .tap)
    }

    @Test func corruptFileRestoresFromBackup() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        // Make a good "backup" containing one session.
        let backup = dir.appendingPathComponent("backup.sqlite")
        do {
            let queue = try DatabaseQueue(path: backup.path, configuration: OmiDatabase.configuration())
            try OmiMigrations.migrator.migrate(queue)
            try await queue.write { db in
                try db.execute(sql: "INSERT INTO session (id, started_at, trigger) VALUES ('from-backup', 0, 'tap')")
            }
            try queue.close()
        }
        let url = dir.appendingPathComponent("omi.sqlite")
        try Data("not a database at all".utf8).write(to: url)

        let opened = try OmiDatabase.openRecovering(at: url, clock: ManualClock()) { destination in
            try FileManager.default.copyItem(at: backup, to: destination)
            return true
        }
        guard case .restoredFromBackup = opened.outcome else {
            Issue.record("expected restoredFromBackup, got \(opened.outcome)")
            return
        }
        #expect(opened.outcome.notice?.code == .databaseRestored)
        #expect(try await SessionRepository(opened.database).fetch("from-backup") != nil)
    }
}
