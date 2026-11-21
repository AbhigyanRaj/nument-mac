import Foundation
import GRDB
import OmiFoundation

/// How long each kind of data is kept (Appendix B). All configurable; defaults match the plan.
public struct RetentionPolicy: Sendable, Equatable {
    public var turnTextDays = 90
    public var activityDays = 30
    public var clipboardDays = 7
    public var meetingSegmentTextDays = 90
    public var metricDailyDays = 180
    public var llmExcerptDays = 30
    public var softDeletedFactDays = 7

    public init() {}

    /// Policy using the owner's settings (`memory.transcriptRetentionDays`, `timeline.retentionDays`,
    /// `clipboard.retentionDays`). Meeting text follows the transcript setting.
    public init(settings: SettingsSnapshot) {
        self.init()
        turnTextDays = settings.memoryTranscriptRetentionDays
        meetingSegmentTextDays = settings.memoryTranscriptRetentionDays
        activityDays = settings.timelineRetentionDays
        clipboardDays = settings.clipboardRetentionDays
    }
}

/// Counts of what one retention run changed.
public struct RetentionReport: Sendable, Equatable {
    public var turnTextsCleared = 0
    public var activitiesDeleted = 0
    public var clipboardItemsDeleted = 0
    public var meetingTextsCleared = 0
    public var metricRowsDeleted = 0
    public var llmExcerptsCleared = 0
    public var factsPurged = 0

    public init() {}

    public var total: Int {
        turnTextsCleared + activitiesDeleted + clipboardItemsDeleted + meetingTextsCleared + metricRowsDeleted
            + llmExcerptsCleared + factsPurged
    }
}

/// Daily, idle-time retention job. Runs in one write transaction; episode summaries are never touched.
public struct RetentionJob: Sendable {
    private let writer: any DatabaseWriter
    private let clock: any OmiClock
    public let policy: RetentionPolicy

    public init(_ database: OmiDatabase, policy: RetentionPolicy = RetentionPolicy(), clock: any OmiClock = SystemClock()) {
        writer = database.writer
        self.policy = policy
        self.clock = clock
    }

    @discardableResult
    public func run() async throws -> RetentionReport {
        let now = clock.now
        let policy = self.policy
        let report = try await writer.write { db in try Self.apply(policy, now: now, db: db) }
        Log.event(
            .store, "retention_done",
            [
                "turns": .count(report.turnTextsCleared), "activity": .count(report.activitiesDeleted),
                "clipboard": .count(report.clipboardItemsDeleted), "meeting": .count(report.meetingTextsCleared),
                "metrics": .count(report.metricRowsDeleted), "llm": .count(report.llmExcerptsCleared),
                "facts": .count(report.factsPurged),
            ])
        return report
    }

    static func apply(_ policy: RetentionPolicy, now: Date, db: Database) throws -> RetentionReport {
        func cutoff(_ days: Int) -> Int64 {
            now.addingTimeInterval(-Double(days) * 86_400).epochMilliseconds
        }
        var report = RetentionReport()

        // turn.text → NULL (and its turn_fts row, keyed by the turn's rowid).
        let turnCutoff = cutoff(policy.turnTextDays)
        try db.execute(
            sql: "DELETE FROM turn_fts WHERE rowid IN (SELECT rowid FROM turn WHERE created_at < ? AND text IS NOT NULL)",
            arguments: [turnCutoff])
        try db.execute(sql: "UPDATE turn SET text = NULL WHERE created_at < ? AND text IS NOT NULL", arguments: [turnCutoff])
        report.turnTextsCleared = db.changesCount

        // activity rows (FTS kept in sync by trigger).
        try db.execute(sql: "DELETE FROM activity WHERE started_at < ?", arguments: [cutoff(policy.activityDays)])
        report.activitiesDeleted = db.changesCount

        try db.execute(sql: "DELETE FROM clipboard_item WHERE copied_at < ?", arguments: [cutoff(policy.clipboardDays)])
        report.clipboardItemsDeleted = db.changesCount

        // meeting_segment.text → NULL for meetings that started before the cutoff.
        try db.execute(
            sql: """
                UPDATE meeting_segment SET text = NULL WHERE text IS NOT NULL
                AND meeting_id IN (SELECT id FROM meeting WHERE started_at < ?)
                """, arguments: [cutoff(policy.meetingSegmentTextDays)])
        report.meetingTextsCleared = db.changesCount

        let metricCutoffDay = DayKey.string(for: now.addingTimeInterval(-Double(policy.metricDailyDays) * 86_400))
        try db.execute(sql: "DELETE FROM metric_daily WHERE day < ?", arguments: [metricCutoffDay])
        report.metricRowsDeleted = db.changesCount

        try db.execute(
            sql: "UPDATE llm_call SET masked_excerpt = NULL WHERE masked_excerpt IS NOT NULL AND created_at < ?",
            arguments: [cutoff(policy.llmExcerptDays)])
        report.llmExcerptsCleared = db.changesCount

        // Soft-deleted facts: detach references first (fact_history / superseded_by have no ON DELETE).
        let factCutoff = cutoff(policy.softDeletedFactDays)
        let purge = "SELECT id FROM fact WHERE deleted_at IS NOT NULL AND deleted_at < ?"
        try db.execute(sql: "DELETE FROM fact_history WHERE fact_id IN (\(purge))", arguments: [factCutoff])
        // Facts the purged ones had replaced stay retired: detaching `superseded_by` alone would make them active
        // again, so they are soft-deleted now (and purged on a later run).
        try db.execute(
            sql: "UPDATE fact SET superseded_by = NULL, deleted_at = COALESCE(deleted_at, ?) WHERE superseded_by IN (\(purge))",
            arguments: [now.epochMilliseconds, factCutoff])
        try db.execute(
            sql: "DELETE FROM memory_vector WHERE owner_kind = 'fact' AND owner_id IN (SELECT CAST(id AS TEXT) FROM fact WHERE deleted_at IS NOT NULL AND deleted_at < ?)",
            arguments: [factCutoff])
        try db.execute(sql: "DELETE FROM fact WHERE deleted_at IS NOT NULL AND deleted_at < ?", arguments: [factCutoff])
        report.factsPurged = db.changesCount

        return report
    }
}
