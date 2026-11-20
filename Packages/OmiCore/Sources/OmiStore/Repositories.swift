import Foundation
import GRDB
import OmiFoundation

// Repositories are small Sendable structs over the shared writer. All methods are async (GRDB runs the work
// on its own serial queue), and every timestamp comes from the injected clock.

public struct SessionRepository: Sendable {
    private let writer: any DatabaseWriter
    private let clock: any OmiClock

    public init(_ database: OmiDatabase, clock: any OmiClock = SystemClock()) {
        writer = database.writer
        self.clock = clock
    }

    @discardableResult
    public func start(trigger: SessionTrigger, voiceID: VoiceIDResult? = nil, language: String? = nil) async throws
        -> SessionRecord
    {
        let now = clock.now
        let record = SessionRecord(
            id: OmiID.make(at: now), startedAt: now, trigger: trigger, voiceID: voiceID, language: language)
        try await writer.write { db in try record.insert(db) }
        return record
    }

    public func end(_ id: String) async throws {
        let now = clock.now
        try await writer.write { db in
            try db.execute(sql: "UPDATE session SET ended_at = ? WHERE id = ? AND ended_at IS NULL", arguments: [now.epochMilliseconds, id])
        }
    }

    public func setVoiceID(_ id: String, _ voiceID: VoiceIDResult) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE session SET voice_id = ? WHERE id = ?", arguments: [voiceID, id])
        }
    }

    public func setDoNotRemember(_ id: String, _ value: Bool = true) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE session SET do_not_remember = ? WHERE id = ?", arguments: [value, id])
        }
    }

    public func markEpisodeExtracted(_ id: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE session SET episode_extracted = 1 WHERE id = ?", arguments: [id])
        }
    }

    public func fetch(_ id: String) async throws -> SessionRecord? {
        try await writer.read { db in try SessionRecord.fetchOne(db, key: id) }
    }

    /// Ended sessions still waiting for memory extraction (excluding "don't remember" sessions).
    public func pendingEpisodeExtraction(limit: Int = 20) async throws -> [SessionRecord] {
        try await writer.read { db in
            try SessionRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM session WHERE ended_at IS NOT NULL AND episode_extracted = 0 AND do_not_remember = 0
                    ORDER BY started_at LIMIT ?
                    """, arguments: [limit])
        }
    }

    public func recent(limit: Int = 50) async throws -> [SessionRecord] {
        try await writer.read { db in
            try SessionRecord.fetchAll(db, sql: "SELECT * FROM session ORDER BY started_at DESC LIMIT ?", arguments: [limit])
        }
    }
}

public struct TurnRepository: Sendable {
    private let writer: any DatabaseWriter
    private let clock: any OmiClock

    public init(_ database: OmiDatabase, clock: any OmiClock = SystemClock()) {
        writer = database.writer
        self.clock = clock
    }

    @discardableResult
    public func append(
        sessionID: String, role: TurnRole, text: String?, language: String? = nil, interruptedAtWord: Int? = nil,
        asrEngine: String? = nil, audioMs: Int? = nil
    ) async throws -> TurnRecord {
        let now = clock.now
        let record = TurnRecord(
            id: OmiID.make(at: now), sessionID: sessionID, role: role, text: text, language: language,
            interruptedAtWord: interruptedAtWord, asrEngine: asrEngine, audioMs: audioMs, createdAt: now)
        try await writer.write { db in try record.insert(db) }
        return record
    }

    public func markInterrupted(_ id: String, atWord word: Int) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE turn SET interrupted_at_word = ? WHERE id = ?", arguments: [word, id])
        }
    }

    public func turns(sessionID: String) async throws -> [TurnRecord] {
        try await writer.read { db in
            try TurnRecord.fetchAll(
                db, sql: "SELECT * FROM turn WHERE session_id = ? ORDER BY created_at, rowid", arguments: [sessionID])
        }
    }
}

public struct TaskRepository: Sendable {
    private let writer: any DatabaseWriter
    private let clock: any OmiClock

    public init(_ database: OmiDatabase, clock: any OmiClock = SystemClock()) {
        writer = database.writer
        self.clock = clock
    }

    @discardableResult
    public func start(title: String, sessionID: String? = nil, background: Bool = false) async throws -> TaskRecord {
        let now = clock.now
        let record = TaskRecord(
            id: OmiID.make(at: now), sessionID: sessionID, title: title, status: .running, startedAt: now,
            background: background)
        try await writer.write { db in try record.insert(db) }
        return record
    }

    /// Appends the next step (index = previous max + 1) with status `running`.
    @discardableResult
    public func appendStep(
        taskID: String, tool: String, argsJSON: String, risk: String, confirmedBy: ConfirmedBy? = nil,
        status: String = "running"
    ) async throws -> StepRecord {
        let now = clock.now
        let id = OmiID.make(at: now)
        return try await writer.write { db in
            let next = try Int.fetchOne(db, sql: "SELECT COALESCE(MAX(idx) + 1, 0) FROM step WHERE task_id = ?", arguments: [taskID]) ?? 0
            let record = StepRecord(
                id: id, taskID: taskID, idx: next, tool: tool, argsJSON: argsJSON, risk: risk,
                confirmedBy: confirmedBy, status: status, startedAt: now)
            try record.insert(db)
            return record
        }
    }

    /// Completes a step; duration is measured from its `started_at` unless given.
    public func finishStep(
        _ stepID: String, status: String, resultJSON: String? = nil, verification: String? = nil,
        confirmedBy: ConfirmedBy? = nil, durationMs: Int? = nil
    ) async throws {
        let now = clock.now
        try await writer.write { db in
            guard var step = try StepRecord.fetchOne(db, key: stepID) else { return }
            step.status = status
            step.resultJSON = resultJSON ?? step.resultJSON
            step.verification = verification ?? step.verification
            step.confirmedBy = confirmedBy ?? step.confirmedBy
            step.durationMs = durationMs ?? Int(now.epochMilliseconds - step.startedAt.epochMilliseconds)
            try step.update(db)
        }
    }

    /// Marks the task finished with `status`; sets `finished_at` and `total_ms`.
    public func finish(
        _ taskID: String, status: TaskStatus, errorCode: String? = nil, models: [String]? = nil
    ) async throws {
        let now = clock.now
        try await writer.write { db in
            guard var task = try TaskRecord.fetchOne(db, key: taskID) else { return }
            task.status = status
            task.finishedAt = now
            task.totalMs = Int(now.epochMilliseconds - task.startedAt.epochMilliseconds)
            task.errorCode = errorCode ?? task.errorCode
            if let models { task.models = Array(Set(task.modelList + models)).sorted().joined(separator: ",") }
            try task.update(db)
        }
    }

    public func setStatus(_ taskID: String, _ status: TaskStatus) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE task SET status = ? WHERE id = ?", arguments: [status, taskID])
        }
    }

    public func addCost(_ taskID: String, inr: Double) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE task SET cost_inr = cost_inr + ? WHERE id = ?", arguments: [inr, taskID])
        }
    }

    public func fetch(_ id: String) async throws -> TaskRecord? {
        try await writer.read { db in try TaskRecord.fetchOne(db, key: id) }
    }

    public func steps(taskID: String) async throws -> [StepRecord] {
        try await writer.read { db in
            try StepRecord.fetchAll(db, sql: "SELECT * FROM step WHERE task_id = ? ORDER BY idx", arguments: [taskID])
        }
    }

    public func recent(limit: Int = 50) async throws -> [TaskRecord] {
        try await writer.read { db in
            try TaskRecord.fetchAll(db, sql: "SELECT * FROM task ORDER BY started_at DESC LIMIT ?", arguments: [limit])
        }
    }

    /// Crash recovery (Step 3.11): tasks left `running` become `interrupted`. Returns how many changed.
    @discardableResult
    public func markRunningAsInterrupted() async throws -> Int {
        try await writer.write { db in
            try db.execute(sql: "UPDATE task SET status = 'interrupted' WHERE status = 'running'")
            return db.changesCount
        }
    }

    /// The most recent interrupted task, for "Last task was interrupted — retry?".
    public func lastInterrupted() async throws -> TaskRecord? {
        try await writer.read { db in
            try TaskRecord.fetchOne(
                db, sql: "SELECT * FROM task WHERE status = 'interrupted' ORDER BY started_at DESC LIMIT 1")
        }
    }
}

public struct LLMCallRepository: Sendable {
    private let writer: any DatabaseWriter

    public init(_ database: OmiDatabase) {
        writer = database.writer
    }

    public func insert(_ record: LLMCallRecord) async throws {
        try await writer.write { db in try record.insert(db) }
    }

    public func calls(taskID: String) async throws -> [LLMCallRecord] {
        try await writer.read { db in
            try LLMCallRecord.fetchAll(db, sql: "SELECT * FROM llm_call WHERE task_id = ? ORDER BY created_at", arguments: [taskID])
        }
    }

    /// Total spend (INR) since `date` — used for the daily cost cap.
    public func spend(since date: Date) async throws -> Double {
        try await writer.read { db in
            try Double.fetchOne(
                db, sql: "SELECT COALESCE(SUM(cost_inr), 0) FROM llm_call WHERE created_at >= ?",
                arguments: [date.epochMilliseconds]) ?? 0
        }
    }

    public func recent(limit: Int = 100) async throws -> [LLMCallRecord] {
        try await writer.read { db in
            try LLMCallRecord.fetchAll(db, sql: "SELECT * FROM llm_call ORDER BY created_at DESC LIMIT ?", arguments: [limit])
        }
    }
}

public struct UndoRepository: Sendable {
    private let writer: any DatabaseWriter
    private let clock: any OmiClock

    public init(_ database: OmiDatabase, clock: any OmiClock = SystemClock()) {
        writer = database.writer
        self.clock = clock
    }

    @discardableResult
    public func add(stepID: String, kind: String, payloadJSON: String, ttl: Duration = .seconds(3_600)) async throws
        -> UndoEntryRecord
    {
        let now = clock.now
        let record = UndoEntryRecord(
            id: OmiID.make(at: now), stepID: stepID, kind: kind, payloadJSON: payloadJSON,
            expiresAt: now.addingTimeInterval(ttl.timeInterval))
        try await writer.write { db in try record.insert(db) }
        return record
    }

    /// Newest entry that is not undone and not expired.
    public func latestUndoable() async throws -> UndoEntryRecord? {
        let now = clock.now.epochMilliseconds
        return try await writer.read { db in
            try UndoEntryRecord.fetchOne(
                db,
                sql: "SELECT * FROM undo_entry WHERE undone_at IS NULL AND expires_at > ? ORDER BY rowid DESC LIMIT 1",
                arguments: [now])
        }
    }

    public func markUndone(_ id: String) async throws {
        let now = clock.now.epochMilliseconds
        try await writer.write { db in
            try db.execute(sql: "UPDATE undo_entry SET undone_at = ? WHERE id = ?", arguments: [now, id])
        }
    }
}

public struct MetricDailyRepository: Sendable {
    private let writer: any DatabaseWriter

    public init(_ database: OmiDatabase) {
        writer = database.writer
    }

    /// Inserts or replaces rows keyed by (day, stage).
    public func upsert(_ records: [MetricDailyRecord]) async throws {
        guard !records.isEmpty else { return }
        try await writer.write { db in
            for record in records { try record.save(db) }
        }
    }

    public func rows(day: String) async throws -> [MetricDailyRecord] {
        try await writer.read { db in
            try MetricDailyRecord.fetchAll(db, sql: "SELECT * FROM metric_daily WHERE day = ? ORDER BY stage", arguments: [day])
        }
    }

    /// Rows with `from <= day <= to` (inclusive, `yyyy-MM-dd`).
    public func rows(from: String, to: String) async throws -> [MetricDailyRecord] {
        try await writer.read { db in
            try MetricDailyRecord.fetchAll(
                db, sql: "SELECT * FROM metric_daily WHERE day >= ? AND day <= ? ORDER BY day, stage", arguments: [from, to])
        }
    }
}

public struct FeatureRequestRepository: Sendable {
    private let writer: any DatabaseWriter
    private let clock: any OmiClock

    public init(_ database: OmiDatabase, clock: any OmiClock = SystemClock()) {
        writer = database.writer
        self.clock = clock
    }

    @discardableResult
    public func add(utterance: String, feature: String? = nil) async throws -> FeatureRequestRecord {
        let now = clock.now
        let record = FeatureRequestRecord(id: OmiID.make(at: now), utterance: utterance, feature: feature, createdAt: now)
        try await writer.write { db in try record.insert(db) }
        return record
    }

    public func all() async throws -> [FeatureRequestRecord] {
        try await writer.read { db in
            try FeatureRequestRecord.fetchAll(db, sql: "SELECT * FROM feature_request ORDER BY created_at DESC")
        }
    }
}
