import Foundation
import GRDB
import OmiFoundation
import OmiStore

// Meeting persistence over the v6_meetings tables (implementation.md Step 25.3, Appendix B).
// `meeting.*_at` are epoch milliseconds; `meeting_segment.start_ms/end_ms` are offsets from the meeting start.

/// Who said a segment. The mic stream is always the owner; the tap stream is everyone else.
public enum MeetingStream: String, Sendable, Codable, CaseIterable {
    case you, others

    /// Default speaker label stored when no better name is known.
    public var label: String {
        switch self {
        case .you: return "You"
        case .others: return "Others"
        }
    }
}

public struct MeetingRecord: Sendable, Equatable, Identifiable {
    public var id: String
    public var title: String?
    public var calendarEventID: String?
    public var platform: String
    public var startedAt: Date
    public var endedAt: Date?
    public var participants: [String]
    public var summaryJSON: String?
    public var episodeID: String?
}

public struct MeetingSegment: Sendable, Equatable {
    public var id: Int64?
    public var meetingID: String
    public var startMs: Int64
    public var endMs: Int64
    public var speaker: String
    /// nil once retention cleared the transcript (summaries stay).
    public var text: String?

    public init(id: Int64? = nil, meetingID: String, startMs: Int64, endMs: Int64, speaker: String, text: String?) {
        self.id = id
        self.meetingID = meetingID
        self.startMs = startMs
        self.endMs = endMs
        self.speaker = speaker
        self.text = text
    }
}

/// A search hit: the segment plus its meeting's title and absolute time.
public struct MeetingSegmentHit: Sendable, Equatable {
    public var segment: MeetingSegment
    public var meetingTitle: String?
    public var meetingStartedAt: Date
    /// Relevance 0…1 (BM25-derived; 0.3 for non-text queries).
    public var score: Double

    /// Wall-clock time the segment started.
    public var spokenAt: Date { meetingStartedAt.addingTimeInterval(Double(segment.startMs) / 1000) }
}

public struct MeetingStore: Sendable {
    private let writer: any DatabaseWriter
    private let clock: any OmiClock

    public init(_ db: OmiDatabase, clock: any OmiClock = SystemClock()) {
        writer = db.writer
        self.clock = clock
    }

    // MARK: meetings

    /// Creates a meeting row and returns its id.
    @discardableResult
    public func createMeeting(title: String? = nil, calendarEventID: String? = nil, platform: String = "meet",
                              startedAt: Date? = nil) async throws -> String {
        let start = startedAt ?? clock.now
        let id = OmiID.make(at: start)
        try await writer.write { db in
            try db.execute(
                sql: "INSERT INTO meeting (id, title, calendar_event_id, platform, started_at) VALUES (?, ?, ?, ?, ?)",
                arguments: [id, title, calendarEventID, platform, start.epochMilliseconds])
        }
        return id
    }

    /// Sets the end time and participants (names seen in the Meet UI, never the owner).
    public func finishMeeting(_ id: String, endedAt: Date? = nil, participants: [String]) async throws {
        let end = (endedAt ?? clock.now).epochMilliseconds
        try await writer.write { db in
            try db.execute(sql: "UPDATE meeting SET ended_at = ?, participants_json = ? WHERE id = ?",
                           arguments: [end, Self.json(participants), id])
        }
    }

    public func setTitle(_ id: String, _ title: String?) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE meeting SET title = ? WHERE id = ?", arguments: [title, id])
        }
    }

    public func setSummary(_ id: String, json: String, episodeID: String?) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE meeting SET summary_json = ?, episode_id = ? WHERE id = ?",
                           arguments: [json, episodeID, id])
        }
    }

    public func meeting(_ id: String) async throws -> MeetingRecord? {
        try await writer.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM meeting WHERE id = ?", arguments: [id]).map(Self.meeting)
        }
    }

    public func recentMeetings(from: Date? = nil, to: Date? = nil, limit: Int = 20) async throws -> [MeetingRecord] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM meeting WHERE (? IS NULL OR started_at >= ?) AND (? IS NULL OR started_at <= ?)
                ORDER BY started_at DESC LIMIT ?
                """, arguments: [from?.epochMilliseconds, from?.epochMilliseconds, to?.epochMilliseconds,
                                 to?.epochMilliseconds, limit]).map(Self.meeting)
        }
    }

    /// Deletes a meeting and (by cascade + trigger) its segments and their FTS rows.
    public func deleteMeeting(_ id: String) async throws {
        try await writer.write { db in try db.execute(sql: "DELETE FROM meeting WHERE id = ?", arguments: [id]) }
    }

    // MARK: segments

    @discardableResult
    public func addSegment(_ s: MeetingSegment) async throws -> Int64 {
        try await writer.write { db in
            try Self.insert(s, db)
            return db.lastInsertedRowID
        }
    }

    public func addSegments(_ segments: [MeetingSegment]) async throws {
        guard !segments.isEmpty else { return }
        try await writer.write { db in for s in segments { try Self.insert(s, db) } }
    }

    /// Segments of a meeting in spoken order.
    public func segments(_ meetingID: String) async throws -> [MeetingSegment] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM meeting_segment WHERE meeting_id = ? ORDER BY start_ms, id",
                             arguments: [meetingID]).map(Self.segment)
        }
    }

    /// FTS5 search over segment text and speaker names (BM25), optionally within a time range, a meeting,
    /// or one speaker (substring match, case-insensitive). An empty query lists recent segments.
    public func search(_ query: String, from: Date? = nil, to: Date? = nil, speaker: String? = nil,
                       meetingID: String? = nil, limit: Int = 20) async throws -> [MeetingSegmentHit] {
        let q = Self.ftsQuery(query)
        let speakerLike = speaker.map { "%\($0.lowercased())%" }
        let filters = """
            AND (? IS NULL OR meeting.started_at >= ?) AND (? IS NULL OR meeting.started_at <= ?)
            AND (? IS NULL OR lower(meeting_segment.speaker) LIKE ?) AND (? IS NULL OR meeting.id = ?)
            AND meeting_segment.text IS NOT NULL
            """
        var args: [(any DatabaseValueConvertible)?] = []
        if !q.isEmpty { args.append(q) }
        args += [from?.epochMilliseconds, from?.epochMilliseconds, to?.epochMilliseconds, to?.epochMilliseconds,
                 speakerLike, speakerLike, meetingID, meetingID, limit]
        let sql = q.isEmpty
            ? """
              SELECT meeting_segment.*, meeting.title AS m_title, meeting.started_at AS m_started, NULL AS score
              FROM meeting_segment JOIN meeting ON meeting.id = meeting_segment.meeting_id WHERE 1 \(filters)
              ORDER BY meeting.started_at DESC, meeting_segment.start_ms LIMIT ?
              """
            : """
              SELECT meeting_segment.*, meeting.title AS m_title, meeting.started_at AS m_started, bm25(meeting_fts) AS score
              FROM meeting_fts JOIN meeting_segment ON meeting_segment.id = meeting_fts.rowid
              JOIN meeting ON meeting.id = meeting_segment.meeting_id
              WHERE meeting_fts MATCH ? \(filters) ORDER BY score LIMIT ?
              """
        let arguments = StatementArguments(args)
        return try await writer.read { db in
            try Row.fetchAll(db, sql: sql, arguments: arguments).map { r in
                let score: Double? = r["score"]
                return MeetingSegmentHit(
                    segment: Self.segment(r), meetingTitle: r["m_title"],
                    meetingStartedAt: Date(epochMilliseconds: r["m_started"]),
                    score: score.map(Self.bm25ToRelevance) ?? 0.3)
            }
        }
    }

    // MARK: helpers

    private static func insert(_ s: MeetingSegment, _ db: Database) throws {
        try db.execute(
            sql: "INSERT INTO meeting_segment (meeting_id, start_ms, end_ms, speaker, text) VALUES (?, ?, ?, ?, ?)",
            arguments: [s.meetingID, s.startMs, max(s.startMs, s.endMs), s.speaker, s.text])
    }

    static func meeting(_ r: Row) -> MeetingRecord {
        let ended: Int64? = r["ended_at"]
        return MeetingRecord(
            id: r["id"], title: r["title"], calendarEventID: r["calendar_event_id"], platform: r["platform"],
            startedAt: Date(epochMilliseconds: r["started_at"]), endedAt: ended.map(Date.init(epochMilliseconds:)),
            participants: decode(r["participants_json"]), summaryJSON: r["summary_json"], episodeID: r["episode_id"])
    }

    static func segment(_ r: Row) -> MeetingSegment {
        MeetingSegment(id: r["id"], meetingID: r["meeting_id"], startMs: r["start_ms"], endMs: r["end_ms"],
                       speaker: r["speaker"], text: r["text"])
    }

    static func json(_ a: [String]) -> String {
        (try? String(data: JSONEncoder().encode(a), encoding: .utf8)) ?? "[]"
    }

    static func decode(_ s: String?) -> [String] {
        guard let s, let d = s.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: d)) ?? []
    }

    /// Safe FTS5 query: words (≥ 2 chars, stop words dropped) as OR-ed prefix terms.
    static func ftsQuery(_ text: String) -> String {
        let stop: Set<String> = ["the", "an", "is", "to", "of", "and", "in", "on", "about", "what", "did", "say", "said",
                                 "meeting", "ko", "ka", "ki", "ke", "ne", "hai", "kya", "tha", "mein"]
        return text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            .filter { $0.count >= 2 && !stop.contains($0) }.prefix(12).map { "\"\($0)\"*" }.joined(separator: " OR ")
    }

    static func bm25ToRelevance(_ score: Double) -> Double {
        let x = max(0, -score)
        return x / (x + 2)
    }
}
