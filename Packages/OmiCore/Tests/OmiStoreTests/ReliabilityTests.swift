import Foundation
import GRDB
import OmiFoundation
import Testing
@testable import OmiStore

@Suite struct ReliabilityTests {
    @Test func stuckTasksAndStepsAreFinalizedAtLaunch() async throws {
        let db = try OmiDatabase.inMemory()
        let clock = ManualClock()
        let tasks = TaskRepository(db, clock: clock)
        let old = try await tasks.start(title: "clone repo")
        let step = try await tasks.appendStep(taskID: old.id, tool: "shell.run", argsJSON: "{}", risk: "risky")
        let finished = try await tasks.start(title: "done one")
        try await tasks.finish(finished.id, status: .done)
        clock.advance(by: .seconds(5))
        let launchedAt = clock.now
        clock.advance(by: .seconds(1))
        // Started after launch: belongs to this run and must be left alone.
        let live = try await tasks.start(title: "live")

        let fixed = try await tasks.markStuckAsInterrupted(before: launchedAt)
        #expect(fixed.tasks == 1 && fixed.steps == 1)
        let task = try #require(try await tasks.fetch(old.id))
        #expect(task.status == .interrupted && task.finishedAt != nil && task.totalMs != nil && task.errorCode == "interrupted")
        #expect(try await tasks.steps(taskID: old.id).first?.status == "interrupted")
        #expect(try await tasks.steps(taskID: old.id).first?.id == step.id)
        #expect(try await tasks.fetch(finished.id)?.status == .done)
        #expect(try await tasks.fetch(live.id)?.status == .running)
        #expect(try await tasks.lastInterrupted()?.id == old.id)
        let stuck = try await tasks.stuckCounts()
        #expect(stuck.tasks == 1 && stuck.steps == 0)
    }

    @Test func healthCheckReportsAndCleansUp() async throws {
        let db = try OmiDatabase.inMemory()
        let clock = ManualClock()
        let sessions = SessionRepository(db, clock: clock)
        let turns = TurnRepository(db, clock: clock)
        let tasks = TaskRepository(db, clock: clock)
        let spoken = try await sessions.start(trigger: .tap)
        try await turns.append(sessionID: spoken.id, role: .user, text: "Remember my sister's birthday is 12 March")
        _ = try await sessions.start(trigger: .tap)   // opened, nobody spoke
        _ = try await tasks.start(title: "stuck")
        clock.advance(by: .seconds(10))

        let report = await DatabaseHealth(db, clock: clock).run(launchedAt: clock.now)
        #expect(report.integrityOK)
        #expect(report.stuckTasksFixed == 1)
        #expect(report.staleSessionsEnded == 2)
        #expect(report.extractionBacklog == 1)
        #expect(try await sessions.fetch(spoken.id)?.endedAt != nil)
    }

    @Test func sessionsNeedingExtractionAndEmptySessions() async throws {
        let db = try OmiDatabase.inMemory()
        let clock = ManualClock()
        let sessions = SessionRepository(db, clock: clock)
        let turns = TurnRepository(db, clock: clock)
        let a = try await sessions.start(trigger: .tap)
        try await turns.append(sessionID: a.id, role: .user, text: "hello")
        clock.advance(by: .seconds(1))
        let b = try await sessions.start(trigger: .typed)
        try await turns.append(sessionID: b.id, role: .assistant, text: "only Omi spoke")
        clock.advance(by: .seconds(1))
        let c = try await sessions.start(trigger: .tap)
        try await turns.append(sessionID: c.id, role: .user, text: "second")
        let quiet = try await sessions.start(trigger: .tap)
        try await sessions.setDoNotRemember(c.id)

        #expect(try await sessions.needingExtraction().map(\.id) == [a.id])
        #expect(try await sessions.needingExtraction(excluding: a.id).isEmpty)
        #expect(try await sessions.extractionBacklog() == 1)
        try await sessions.markEpisodeExtracted(a.id)
        #expect(try await sessions.extractionBacklog() == 0)

        #expect(try await sessions.deleteIfEmpty(quiet.id))
        #expect(try await sessions.fetch(quiet.id) == nil)
        #expect(try await sessions.deleteIfEmpty(a.id) == false)   // has turns
    }

    @Test func turnsAreIndexedForSearch() async throws {
        let db = try OmiDatabase.inMemory()
        let sessions = SessionRepository(db)
        let turns = TurnRepository(db)
        let s = try await sessions.start(trigger: .tap)
        let t = try await turns.append(sessionID: s.id, role: .user, text: "the invoice for Acme is overdue")
        func count(_ q: String) async throws -> Int {
            try await db.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM turn_fts WHERE turn_fts MATCH ?", arguments: [q]) ?? 0 }
        }
        #expect(try await count("invoice") == 1)
        try await db.writer.write { db in try db.execute(sql: "UPDATE turn SET text = 'changed words' WHERE id = ?", arguments: [t.id]) }
        #expect(try await count("invoice") == 0)
        #expect(try await count("changed") == 1)
        try await db.writer.write { db in try db.execute(sql: "DELETE FROM turn WHERE id = ?", arguments: [t.id]) }
        #expect(try await count("changed") == 0)
    }

    @Test func v9BackfillsTurnSearchAndRepairsOwnerName() throws {
        let queue = try DatabaseQueue(configuration: OmiDatabase.configuration())
        try OmiMigrations.migrator.migrate(queue, upTo: "v8_proactive")
        try queue.write { db in
            try db.execute(sql: "INSERT INTO session (id, started_at, trigger) VALUES ('s', 0, 'tap')")
            try db.execute(sql: "INSERT INTO turn (id, session_id, role, text, created_at) VALUES ('t', 's', 'user', 'old pitch deck words', 0)")
            let sql = "INSERT INTO fact (predicate, text, type, sensitivity, confidence, importance, created_at) VALUES ('p', ?, 'profile', 'normal', 1, 1, 0)"
            try db.execute(sql: sql, arguments: ["there lives in Pune"])
            try db.execute(sql: sql, arguments: ["there's sister is Priya"])
            try db.execute(sql: sql, arguments: ["There is a gym near home"])
        }
        try OmiMigrations.migrator.migrate(queue)
        try queue.read { db in
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM turn_fts WHERE turn_fts MATCH 'pitch'") == 1)
            let texts = try String.fetchAll(db, sql: "SELECT text FROM fact ORDER BY id")
            #expect(texts == ["The owner lives in Pune", "The owner's sister is Priya", "There is a gym near home"])
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fact_fts WHERE fact_fts MATCH 'owner'") == 2)
            let indexes = try String.fetchSet(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'")
            #expect(indexes.contains("episode_started"))
        }
    }

    @Test func healthStatusLinesForTheMenu() async throws {
        var r = DatabaseHealthReport()
        r.facts = 42
        #expect(r.statusLines == ["Memory: 42 facts · 0 pending"])
        r.extractionBacklog = 2
        r.integrityOK = false
        #expect(r.statusLines.count == 3)
        #expect(r.statusLines[0] == "Memory: 42 facts · 2 pending")
        #expect(r.statusLines[1].hasPrefix("⚠︎ Database check failed"))
        #expect(r.statusLines[2] == "⚠︎ 2 conversations not in memory yet (retrying)")
        // Fresh counts: the backlog drops once the session is extracted.
        let db = try OmiDatabase.inMemory()
        let sessions = SessionRepository(db)
        let s = try await sessions.start(trigger: .tap)
        _ = try await TurnRepository(db).append(sessionID: s.id, role: .user, text: "hello")
        try await sessions.end(s.id)
        let health = DatabaseHealth(db)
        #expect(await health.refreshCounts(DatabaseHealthReport()).extractionBacklog == 1)
        try await sessions.markEpisodeExtracted(s.id)
        let fresh = await health.refreshCounts(r)
        #expect(fresh.extractionBacklog == 0 && fresh.facts == 0 && fresh.integrityOK == false)
    }
}
