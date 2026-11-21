import Foundation
import GRDB
import OmiFoundation

/// What a watcher waits for (D3).
public enum WatchKind: String, Sendable, Codable, CaseIterable {
    /// A reminder at a time ("at 6 pm remind me to call Maa").
    case time
    /// A WhatsApp chat gets a new message ("when Rahul replies on WhatsApp").
    case whatsappReply = "whatsapp_reply"
    /// An unread email from someone arrives ("when Priya emails me").
    case emailFrom = "email_from"
    /// Build or test processes in a project folder finish ("when the build in nument finishes").
    case buildDone = "build_done"
}

public struct WatcherRecord: Sendable, Equatable, Identifiable {
    public enum Status: String, Sendable, Codable { case active, fired, cancelled, expired }
    public var id: String
    public var kind: WatchKind
    /// The owner's words ("when Rahul replies on WhatsApp").
    public var condition: String
    /// Chat name, sender, project path; nil for reminders.
    public var target: String?
    /// What to show when it fires ("call Maa").
    public var note: String?
    public var fireAt: Date?
    /// Source state when the watch started (JSON; chat preview, build PIDs).
    public var baseline: String?
    public var status: Status
    public var createdAt: Date
    public var lastCheckedAt: Date?
    public var firedAt: Date?
    public var expiresAt: Date?

    public init(
        id: String, kind: WatchKind, condition: String, target: String? = nil, note: String? = nil, fireAt: Date? = nil,
        baseline: String? = nil, status: Status = .active, createdAt: Date, lastCheckedAt: Date? = nil, firedAt: Date? = nil,
        expiresAt: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.condition = condition
        self.target = target
        self.note = note
        self.fireAt = fireAt
        self.baseline = baseline
        self.status = status
        self.createdAt = createdAt
        self.lastCheckedAt = lastCheckedAt
        self.firedAt = firedAt
        self.expiresAt = expiresAt
    }
}

/// Watchers, the proactive log (what was shown when: rate limits, once-a-day brief) and small key/value state.
public struct ProactiveStore: Sendable {
    private let writer: any DatabaseWriter
    private let clock: any OmiClock

    public init(_ db: OmiDatabase, clock: any OmiClock = SystemClock()) {
        writer = db.writer
        self.clock = clock
    }

    // MARK: watchers

    public func add(_ w: WatcherRecord) async throws {
        try await writer.write { db in
            try db.execute(sql: """
                INSERT INTO watcher (id, kind, condition, target, note, fire_at, baseline, status, created_at, last_checked_at, fired_at, expires_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [w.id, w.kind.rawValue, w.condition, w.target, w.note, w.fireAt?.epochMilliseconds, w.baseline,
                                 w.status.rawValue, w.createdAt.epochMilliseconds, w.lastCheckedAt?.epochMilliseconds,
                                 w.firedAt?.epochMilliseconds, w.expiresAt?.epochMilliseconds])
        }
    }

    public func watcher(_ id: String) async throws -> WatcherRecord? {
        try await writer.read { db in try Row.fetchOne(db, sql: "SELECT * FROM watcher WHERE id = ?", arguments: [id]).map(Self.watcher) }
    }

    /// Active watchers, soonest reminder first.
    public func active() async throws -> [WatcherRecord] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM watcher WHERE status = 'active' ORDER BY COALESCE(fire_at, 9e15), created_at")
                .map(Self.watcher)
        }
    }

    public func updateBaseline(_ id: String, _ baseline: String?) async throws {
        let now = clock.now.epochMilliseconds
        try await writer.write { db in
            try db.execute(sql: "UPDATE watcher SET baseline = ?, last_checked_at = ? WHERE id = ?", arguments: [baseline, now, id])
        }
    }

    public func markChecked(_ id: String) async throws {
        let now = clock.now.epochMilliseconds
        try await writer.write { db in try db.execute(sql: "UPDATE watcher SET last_checked_at = ? WHERE id = ?", arguments: [now, id]) }
    }

    public func setStatus(_ id: String, _ status: WatcherRecord.Status) async throws {
        let now = clock.now.epochMilliseconds
        try await writer.write { db in
            try db.execute(sql: "UPDATE watcher SET status = ?, fired_at = CASE WHEN ? = 'fired' THEN ? ELSE fired_at END WHERE id = ?",
                           arguments: [status.rawValue, status.rawValue, now, id])
        }
    }

    /// Active watchers past `expires_at` become `expired`; returns how many.
    @discardableResult
    public func expireOld() async throws -> Int {
        let now = clock.now.epochMilliseconds
        return try await writer.write { db in
            try db.execute(sql: "UPDATE watcher SET status = 'expired' WHERE status = 'active' AND expires_at IS NOT NULL AND expires_at < ?",
                           arguments: [now])
            return db.changesCount
        }
    }

    // MARK: log

    public func logShown(key: String, kind: String) async throws {
        let now = clock.now.epochMilliseconds
        try await writer.write { db in
            try db.execute(sql: "INSERT INTO proactive_log (key, kind, shown_at) VALUES (?, ?, ?)", arguments: [key, kind, now])
            // Keep a month of history.
            try db.execute(sql: "DELETE FROM proactive_log WHERE shown_at < ?", arguments: [now - 30 * 86_400_000])
        }
    }

    public func lastShown(key: String) async throws -> Date? {
        try await writer.read { db in
            try Int64.fetchOne(db, sql: "SELECT MAX(shown_at) FROM proactive_log WHERE key = ?", arguments: [key])
                .map { Date(timeIntervalSince1970: Double($0) / 1000) }
        }
    }

    public func shownCount(kinds: [String], since: Date) async throws -> Int {
        guard !kinds.isEmpty else { return 0 }
        let marks = kinds.map { _ in "?" }.joined(separator: ",")
        let ms = since.epochMilliseconds
        return try await writer.read { db in
            var values: [(any DatabaseValueConvertible)?] = kinds
            values.append(ms)
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM proactive_log WHERE kind IN (\(marks)) AND shown_at >= ?",
                                    arguments: StatementArguments(values)) ?? 0
        }
    }

    /// How many times cards whose key starts with `keyPrefix` were shown (the last month).
    public func shownCount(keyPrefix: String) async throws -> Int {
        let escaped = keyPrefix.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return try await writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM proactive_log WHERE key LIKE ? ESCAPE '\\'", arguments: [escaped + "%"]) ?? 0
        }
    }

    // MARK: state

    public func state(_ key: String) async throws -> String? {
        try await writer.read { db in try String.fetchOne(db, sql: "SELECT value FROM proactive_state WHERE key = ?", arguments: [key]) }
    }

    public func setState(_ key: String, _ value: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "INSERT INTO proactive_state (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                           arguments: [key, value])
        }
    }

    static func watcher(_ r: Row) -> WatcherRecord {
        func date(_ ms: Int64?) -> Date? { ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
        return WatcherRecord(
            id: r["id"], kind: WatchKind(rawValue: r["kind"]) ?? .time, condition: r["condition"], target: r["target"],
            note: r["note"], fireAt: date(r["fire_at"]), baseline: r["baseline"],
            status: WatcherRecord.Status(rawValue: r["status"]) ?? .active, createdAt: date(r["created_at"]) ?? .distantPast,
            lastCheckedAt: date(r["last_checked_at"]), firedAt: date(r["fired_at"]), expiresAt: date(r["expires_at"]))
    }
}
