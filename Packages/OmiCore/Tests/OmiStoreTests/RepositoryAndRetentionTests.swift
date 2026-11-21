import Foundation
import GRDB
import OmiFoundation
import Testing
@testable import OmiStore

@Suite struct RepositoryTests {
    @Test func sessionsAndTurns() async throws {
        let db = try OmiDatabase.inMemory()
        let clock = ManualClock()
        let sessions = SessionRepository(db, clock: clock)
        let turns = TurnRepository(db, clock: clock)

        let s = try await sessions.start(trigger: .wakeHey, voiceID: .owner, language: "en-IN")
        try await turns.append(sessionID: s.id, role: .user, text: "play some music", asrEngine: "qwen3-asr", audioMs: 1_800)
        clock.advance(by: .seconds(1))
        let reply = try await turns.append(sessionID: s.id, role: .assistant, text: "Playing.")
        try await turns.markInterrupted(reply.id, atWord: 1)
        clock.advance(by: .seconds(5))
        try await sessions.end(s.id)

        let loaded = try #require(try await sessions.fetch(s.id))
        #expect(loaded.trigger == .wakeHey && loaded.voiceID == .owner)
        #expect(loaded.startedAt == s.startedAt)
        #expect(loaded.endedAt == clock.now)
        let list = try await turns.turns(sessionID: s.id)
        #expect(list.map(\.role) == [.user, .assistant])
        #expect(list[1].interruptedAtWord == 1)
        #expect(try await sessions.pendingEpisodeExtraction().map(\.id) == [s.id])
        try await sessions.markEpisodeExtracted(s.id)
        #expect(try await sessions.pendingEpisodeExtraction().isEmpty)

        // Deleting a session cascades to its turns.
        try await db.writer.write { db in _ = try SessionRecord.deleteOne(db, key: s.id) }
        #expect(try await turns.turns(sessionID: s.id).isEmpty)
    }

    @Test func taskLifecycle() async throws {
        let db = try OmiDatabase.inMemory()
        let clock = ManualClock()
        let tasks = TaskRepository(db, clock: clock)
        let llm = LLMCallRepository(db)
        let undo = UndoRepository(db, clock: clock)

        let task = try await tasks.start(title: "Move screenshots to Archive")
        let s0 = try await tasks.appendStep(taskID: task.id, tool: "files.move", argsJSON: "{}", risk: "low")
        clock.advance(by: .milliseconds(420))
        try await tasks.finishStep(s0.id, status: "done", resultJSON: "{\"moved\":3}", verification: "verified")
        let s1 = try await tasks.appendStep(taskID: task.id, tool: "files.list", argsJSON: "{}", risk: "none", confirmedBy: .notNeeded)
        #expect(s0.idx == 0 && s1.idx == 1)

        try await llm.insert(
            LLMCallRecord(
                id: OmiID.make(at: clock.now), taskID: task.id, provider: "et-openai", model: "luna", job: "agent",
                inputTokens: 1_200, cachedTokens: 900, outputTokens: 80, costINR: 0.42, status: "ok", createdAt: clock.now))
        try await tasks.addCost(task.id, inr: 0.42)
        let entry = try await undo.add(stepID: s0.id, kind: "files.move", payloadJSON: "{}", ttl: .seconds(600))

        clock.advance(by: .seconds(1))
        try await tasks.finish(task.id, status: .done, models: ["luna", "luna"])

        let done = try #require(try await tasks.fetch(task.id))
        #expect(done.status == .done)
        #expect(done.totalMs == 1_420)
        #expect(done.costINR == 0.42)
        #expect(done.modelList == ["luna"])
        let steps = try await tasks.steps(taskID: task.id)
        #expect(steps.first?.durationMs == 420)
        #expect(steps.first?.resultJSON == "{\"moved\":3}")
        #expect(steps.last?.confirmedBy == .notNeeded)
        #expect(try await llm.spend(since: clock.now.addingTimeInterval(-3_600)) == 0.42)
        #expect(try await llm.calls(taskID: task.id).first?.cachedTokens == 900)

        #expect(try await undo.latestUndoable()?.id == entry.id)
        try await undo.markUndone(entry.id)
        #expect(try await undo.latestUndoable() == nil)
    }

    @Test func undoEntriesExpire() async throws {
        let db = try OmiDatabase.inMemory()
        let clock = ManualClock()
        let tasks = TaskRepository(db, clock: clock)
        let undo = UndoRepository(db, clock: clock)
        let task = try await tasks.start(title: "t")
        let step = try await tasks.appendStep(taskID: task.id, tool: "x", argsJSON: "{}", risk: "low")
        try await undo.add(stepID: step.id, kind: "x", payloadJSON: "{}", ttl: .seconds(60))
        clock.advance(by: .seconds(61))
        #expect(try await undo.latestUndoable() == nil)
    }

    @Test func crashRecoveryMarksRunningTasksInterrupted() async throws {
        let db = try OmiDatabase.inMemory()
        let clock = ManualClock()
        let tasks = TaskRepository(db, clock: clock)
        let running = try await tasks.start(title: "running")
        let finished = try await tasks.start(title: "finished")
        try await tasks.finish(finished.id, status: .failed, errorCode: "LLM-003")
        #expect(try await tasks.markRunningAsInterrupted() == 1)
        #expect(try await tasks.fetch(running.id)?.status == .interrupted)
        #expect(try await tasks.fetch(finished.id)?.status == .failed)
        #expect(try await tasks.fetch(finished.id)?.errorCode == "LLM-003")
        #expect(try await tasks.lastInterrupted()?.id == running.id)
    }

    @Test func featureRequestsAndMetrics() async throws {
        let db = try OmiDatabase.inMemory()
        let clock = ManualClock()
        let requests = FeatureRequestRepository(db, clock: clock)
        try await requests.add(utterance: "book me an uber", feature: "ride_hailing")
        #expect(try await requests.all().map(\.feature) == ["ride_hailing"])

        let metrics = MetricDailyRepository(db)
        try await metrics.upsert([MetricDailyRecord(day: "2026-11-20", stage: "asr_final", count: 1, p50Ms: 1, p95Ms: 1, maxMs: 1)])
        try await metrics.upsert([MetricDailyRecord(day: "2026-11-20", stage: "asr_final", count: 2, p50Ms: 3, p95Ms: 4, maxMs: 5)])
        #expect(try await metrics.rows(day: "2026-11-20") == [MetricDailyRecord(day: "2026-11-20", stage: "asr_final", count: 2, p50Ms: 3, p95Ms: 4, maxMs: 5)])
    }

    @Test func storeMetricsRecorderFlushes() async throws {
        let db = try OmiDatabase.inMemory()
        let clock = ManualClock()
        let recorder = StoreMetricsRecorder(db, clock: clock)
        for ms in [100, 200, 300, 400] {
            await recorder.record(PerfMeasurement(stage: .asrFinal, duration: .milliseconds(ms)))
        }
        await recorder.record(PerfMeasurement(stage: .toolCall("spotify.play"), duration: .milliseconds(80)))
        try await recorder.flush()
        let rows = try await MetricDailyRepository(db).rows(day: DayKey.string(for: clock.now))
        #expect(rows.map(\.stage) == ["asr_final", "tool_call.spotify.play"])
        #expect(rows[0].count == 4 && rows[0].p50Ms == 200 && rows[0].p95Ms == 400 && rows[0].maxMs == 400)

        // A later flush the same day replaces the row with the new aggregate.
        await recorder.record(PerfMeasurement(stage: .asrFinal, duration: .milliseconds(500)))
        try await recorder.flush()
        let again = try await MetricDailyRepository(db).rows(day: DayKey.string(for: clock.now))
        #expect(again[0].count == 5 && again[0].maxMs == 500)
    }
}

@Suite struct RetentionTests {
    static let day: Int64 = 86_400_000

    /// Seeds one "old" and one "recent" row for every retained kind of data.
    func seed(_ db: OmiDatabase, now: Int64) async throws {
        let old = now - 200 * Self.day
        let recent = now - 1 * Self.day
        let oldDay = DayKey.string(for: Date(epochMilliseconds: old))
        let recentDay = DayKey.string(for: Date(epochMilliseconds: recent))
        try await db.writer.write { db in
            try db.execute(sql: "INSERT INTO session (id, started_at, trigger) VALUES ('s', ?, 'tap')", arguments: [old])
            try db.execute(sql: "INSERT INTO turn (id, session_id, role, text, created_at) VALUES ('t-old', 's', 'user', 'old secret words', ?)", arguments: [old])
            try db.execute(sql: "INSERT INTO turn (id, session_id, role, text, created_at) VALUES ('t-new', 's', 'user', 'new words', ?)", arguments: [recent])
            // turn_fts is filled by the v9 trigger.
            try db.execute(sql: "INSERT INTO episode (id, session_id, started_at, ended_at, summary) VALUES ('ep', 's', ?, ?, 'Talked about music')", arguments: [old, old])

            try db.execute(sql: "INSERT INTO activity (kind, title, started_at) VALUES ('app', 'old app', ?), ('app', 'new app', ?)", arguments: [now - 31 * Self.day, recent])
            try db.execute(sql: "INSERT INTO clipboard_item (kind, text, copied_at) VALUES ('text', 'old clip', ?), ('text', 'new clip', ?)", arguments: [now - 8 * Self.day, recent])
            try db.execute(sql: "INSERT INTO meeting (id, started_at) VALUES ('m-old', ?), ('m-new', ?)", arguments: [old, recent])
            try db.execute(sql: "INSERT INTO meeting_segment (meeting_id, start_ms, end_ms, speaker, text) VALUES ('m-old', 0, 1, 'A', 'old talk'), ('m-new', 0, 1, 'A', 'new talk')")
            try db.execute(sql: "INSERT INTO metric_daily (day, stage, count) VALUES (?, 'x', 1), (?, 'x', 1)", arguments: [oldDay, recentDay])
            try db.execute(sql: "INSERT INTO llm_call (id, provider, model, job, status, masked_excerpt, created_at) VALUES ('l-old', 'p', 'm', 'j', 'ok', 'old excerpt', ?), ('l-new', 'p', 'm', 'j', 'ok', 'new excerpt', ?)", arguments: [now - 31 * Self.day, recent])

            let factSQL = "INSERT INTO fact (id, predicate, text, type, sensitivity, confidence, importance, created_at, deleted_at, superseded_by) VALUES (?, 'p', ?, 't', 'normal', 1, 1, ?, ?, ?)"
            try db.execute(sql: factSQL, arguments: [1, "purge me", old, now - 8 * Self.day, nil])
            try db.execute(sql: factSQL, arguments: [2, "recently deleted", old, recent, nil])
            try db.execute(sql: factSQL, arguments: [3, "alive", old, nil, 1])
            try db.execute(sql: "INSERT INTO fact_history (fact_id, old_text, new_text, changed_at) VALUES (1, 'a', 'purge me', ?)", arguments: [old])
            try db.execute(sql: "INSERT INTO memory_vector (owner_kind, owner_id, model, dim, vector, created_at) VALUES ('fact', '1', 'm', 1, x'00', ?), ('fact', '3', 'm', 1, x'00', ?)", arguments: [old, old])
        }
    }

    @Test func deletesOnlyWhatItShould() async throws {
        let db = try OmiDatabase.inMemory()
        let clock = ManualClock()
        let now = clock.now.epochMilliseconds
        try await seed(db, now: now)

        let report = try await RetentionJob(db, clock: clock).run()
        #expect(report.turnTextsCleared == 1)
        #expect(report.activitiesDeleted == 1)
        #expect(report.clipboardItemsDeleted == 1)
        #expect(report.meetingTextsCleared == 1)
        #expect(report.metricRowsDeleted == 1)
        #expect(report.llmExcerptsCleared == 1)
        #expect(report.factsPurged == 1)

        let reader = db.writer
        func one<T: DatabaseValueConvertible>(_ type: T.Type, _ sql: String) throws -> T? {
            try reader.read { try T.fetchOne($0, sql: sql) }
        }
        func all<T: DatabaseValueConvertible>(_ type: T.Type, _ sql: String) throws -> [T] {
            try reader.read { try T.fetchAll($0, sql: sql) }
        }
        func optionals(_ sql: String) throws -> [String?] {
            try reader.read { try Optional<String>.fetchAll($0, sql: sql) }
        }
        // turn rows survive; only the old text is nulled and unindexed.
        #expect(try optionals("SELECT text FROM turn ORDER BY created_at") == [nil, "new words"])
        #expect(try one(Int.self, "SELECT count(*) FROM turn_fts WHERE turn_fts MATCH 'secret'") == 0)
        #expect(try one(Int.self, "SELECT count(*) FROM turn_fts WHERE turn_fts MATCH 'new'") == 1)
        // Episode summaries are kept.
        #expect(try one(String.self, "SELECT summary FROM episode") == "Talked about music")
        #expect(try all(String.self, "SELECT title FROM activity") == ["new app"])
        #expect(try one(Int.self, "SELECT count(*) FROM activity_fts WHERE activity_fts MATCH 'old'") == 0)
        #expect(try all(String.self, "SELECT text FROM clipboard_item") == ["new clip"])
        #expect(try optionals("SELECT text FROM meeting_segment ORDER BY id") == [nil, "new talk"])
        #expect(try one(Int.self, "SELECT count(*) FROM meeting") == 2)
        #expect(try one(Int.self, "SELECT count(*) FROM metric_daily") == 1)
        #expect(try optionals("SELECT masked_excerpt FROM llm_call ORDER BY created_at") == [nil, "new excerpt"])
        #expect(try all(Int.self, "SELECT id FROM fact ORDER BY id") == [2, 3])
        #expect(try one(Int.self, "SELECT superseded_by FROM fact WHERE id = 3") == nil)
        // The fact the purged one had replaced is not revived.
        #expect(try one(Int64.self, "SELECT deleted_at FROM fact WHERE id = 3") == now)
        #expect(try one(Int.self, "SELECT count(*) FROM fact_history") == 0)
        #expect(try all(String.self, "SELECT owner_id FROM memory_vector") == ["3"])
        #expect(try one(Int.self, "SELECT count(*) FROM fact_fts WHERE fact_fts MATCH 'purge'") == 0)
        #expect(try one(Int.self, "PRAGMA foreign_key_check") == nil)

        // Running again changes nothing (fact 3 waits for its own purge window).
        #expect(try await RetentionJob(db, clock: clock).run().total == 0)
    }

    @Test func policyFollowsSettings() async throws {
        var settings = SettingsSnapshot()
        settings.clipboardRetentionDays = 30
        settings.memoryTranscriptRetentionDays = 365
        let policy = RetentionPolicy(settings: settings)
        #expect(policy.clipboardDays == 30 && policy.turnTextDays == 365 && policy.metricDailyDays == 180)

        let db = try OmiDatabase.inMemory()
        let clock = ManualClock()
        try await seed(db, now: clock.now.epochMilliseconds)
        let report = try await RetentionJob(db, policy: policy, clock: clock).run()
        #expect(report.clipboardItemsDeleted == 0)
        #expect(report.turnTextsCleared == 0)
        #expect(report.activitiesDeleted == 1)
    }
}
