import Foundation
import GRDB
import OmiFoundation

/// What the launch health check found (one log line; Status menu later).
public struct DatabaseHealthReport: Sendable, Equatable {
    public var integrityOK = true
    public var stuckTasksFixed = 0
    public var stuckStepsFixed = 0
    public var staleSessionsEnded = 0
    public var extractionBacklog = 0
    public var facts = 0
    public var episodes = 0
    public var vectors = 0
    public var sizeBytes: Int64 = 0
    public var milliseconds = 0

    public init() {}

    /// Lines for the menu's Status section: "Memory: 42 facts · 0 pending", plus a warning when the integrity
    /// check failed or conversations are still waiting to be remembered.
    public var statusLines: [String] {
        var lines = ["Memory: \(facts) \(facts == 1 ? "fact" : "facts") · \(extractionBacklog) pending"]
        if !integrityOK { lines.append("⚠︎ Database check failed. Omi restores the last backup if it can't open.") }
        if extractionBacklog > 0 {
            lines.append("⚠︎ \(extractionBacklog) conversation\(extractionBacklog == 1 ? "" : "s") not in memory yet (retrying)")
        }
        return lines
    }
}

/// Launch-time database check: `PRAGMA quick_check`, stuck-row cleanup (tasks / steps left `running`, sessions
/// left open), memory-extraction backlog and a few counts. Logs one summary line. Run before the first turn.
public struct DatabaseHealth: Sendable {
    private let database: OmiDatabase
    private let clock: any OmiClock

    public init(_ database: OmiDatabase, clock: any OmiClock = SystemClock()) {
        self.database = database
        self.clock = clock
    }

    /// Fresh fact count and extraction backlog (cheap; for the Status menu between launches' full checks).
    public func refreshCounts(_ report: DatabaseHealthReport) async -> DatabaseHealthReport {
        var r = report
        r.extractionBacklog = (try? await SessionRepository(database, clock: clock).extractionBacklog()) ?? r.extractionBacklog
        if let facts = try? await database.writer.read({ db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fact WHERE deleted_at IS NULL AND superseded_by IS NULL") ?? 0
        }) {
            r.facts = facts
        }
        return r
    }

    /// `launchedAt`: rows started after it belong to this launch and are left alone.
    @discardableResult
    public func run(launchedAt: Date? = nil) async -> DatabaseHealthReport {
        let started = clock.now
        var report = DatabaseHealthReport()
        let writer = database.writer
        do {
            report.integrityOK = try await writer.read { db in try OmiDatabase.quickCheck(db) }
        } catch {
            report.integrityOK = false
        }
        do {
            let fixed = try await TaskRepository(database, clock: clock).markStuckAsInterrupted(before: launchedAt)
            report.stuckTasksFixed = fixed.tasks
            report.stuckStepsFixed = fixed.steps
        } catch {
            Log.error(.store, OmiError.wrap(error), context: "health_stuck_rows_failed")
        }
        let sessions = SessionRepository(database, clock: clock)
        report.staleSessionsEnded = (try? await sessions.endStale(before: launchedAt)) ?? 0
        report.extractionBacklog = (try? await sessions.extractionBacklog()) ?? 0
        if let counts = try? await writer.read({ db in
            (
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM fact WHERE deleted_at IS NULL AND superseded_by IS NULL") ?? 0,
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM episode") ?? 0,
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM memory_vector") ?? 0,
                (try Int64.fetchOne(db, sql: "SELECT page_count * page_size FROM pragma_page_count(), pragma_page_size()")) ?? 0
            )
        }) {
            (report.facts, report.episodes, report.vectors, report.sizeBytes) = counts
        }
        report.milliseconds = Int(clock.now.timeIntervalSince(started) * 1000)
        Log.event(
            .store, "db_health",
            [
                "ok": .bool(report.integrityOK), "stuck_tasks": .count(report.stuckTasksFixed),
                "stuck_steps": .count(report.stuckStepsFixed), "stale_sessions": .count(report.staleSessionsEnded),
                "backlog": .count(report.extractionBacklog), "facts": .count(report.facts),
                "episodes": .count(report.episodes), "vectors": .count(report.vectors),
                "kb": .int(report.sizeBytes / 1_024), "ms": .count(report.milliseconds),
            ], level: report.integrityOK ? .info : .error)
        return report
    }
}
