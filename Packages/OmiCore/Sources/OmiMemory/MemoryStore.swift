import Foundation
import GRDB
import OmiFoundation
import OmiStore

// Memory persistence over the v2_memory tables (implementation.md Step 14 / Appendix B).
// Timestamps are epoch milliseconds, matching OmiStore's convention.

public enum FactType: String, Sendable, Codable, CaseIterable {
    case profile, preference, relationship, personInfo = "person_info", project, routine, plan, opinion, skillHint = "skill_hint", other
}

public enum FactSensitivity: String, Sendable, Codable { case normal, personal, sensitive }

public struct Fact: Sendable, Equatable, Identifiable {
    public var id: Int64
    public var subject: String?          // entity id or nil (= owner)
    public var predicate: String
    public var object: String?
    public var text: String
    public var type: FactType
    public var sensitivity: FactSensitivity
    public var confidence: Double
    public var importance: Double
    public var tentative: Bool
    public var sourceEpisode: String?
    public var createdAt: Date
    public var lastUsedAt: Date?
    public var useCount: Int
    public var pinned: Bool
}

public struct Episode: Sendable, Equatable, Identifiable {
    public var id: String
    public var sessionID: String?
    public var startedAt: Date
    public var endedAt: Date
    public var summary: String
    public var topics: [String]
    public var people: [String]
    public var importance: Double
}

public struct OpenLoop: Sendable, Equatable, Identifiable {
    public enum Status: String, Sendable, Codable { case open, done, dropped, expired }
    public var id: Int64
    public var text: String
    public var ownerSide: String          // "me" | "them"
    public var counterpart: String?       // entity id
    public var dueAt: Date?
    public var status: Status
    public var createdAt: Date
    public var nudgedAt: Date?
}

/// New fact to write (before policy decides insert / reinforce / supersede).
public struct FactDraft: Sendable, Equatable, Codable {
    public var subject: String?
    public var predicate: String
    public var object: String?
    public var text: String
    public var type: FactType
    public var sensitivity: FactSensitivity
    public var confidence: Double
    public var importance: Double
    public init(subject: String? = nil, predicate: String, object: String? = nil, text: String, type: FactType = .other,
                sensitivity: FactSensitivity = .normal, confidence: Double = 0.9, importance: Double = 0.5) {
        self.subject = subject; self.predicate = predicate; self.object = object; self.text = text; self.type = type
        self.sensitivity = sensitivity; self.confidence = confidence; self.importance = importance
    }
}

public struct MemoryStore: Sendable {
    private let writer: any DatabaseWriter
    private let clock: any OmiClock
    public init(_ db: OmiDatabase, clock: any OmiClock = SystemClock()) { writer = db.writer; self.clock = clock }

    // MARK: facts

    @discardableResult
    public func insertFact(_ d: FactDraft, tentative: Bool, sourceEpisode: String? = nil) async throws -> Int64 {
        let now = clock.now.epochMilliseconds
        return try await writer.write { db in
            try Self.ensureEntity(d.subject, db, now: now)
            try db.execute(sql: """
                INSERT INTO fact (subject_entity_id, predicate, object_text, text, type, sensitivity, confidence, importance,
                                  tentative, source_episode_id, created_at, last_confirmed_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [d.subject, d.predicate, d.object, d.text, d.type.rawValue, d.sensitivity.rawValue,
                                 d.confidence, d.importance, tentative, sourceEpisode, now, now])
            return db.lastInsertedRowID
        }
    }

    public func activeFacts(subject: String?, predicate: String) async throws -> [Fact] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM fact WHERE deleted_at IS NULL AND superseded_by IS NULL AND predicate = ?
                AND ((? IS NULL AND subject_entity_id IS NULL) OR subject_entity_id = ?)
                """, arguments: [predicate, subject, subject]).map(Self.fact)
        }
    }

    public func allActiveFacts(limit: Int = 5_000) async throws -> [Fact] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM fact WHERE deleted_at IS NULL AND superseded_by IS NULL ORDER BY id DESC LIMIT ?",
                             arguments: [limit]).map(Self.fact)
        }
    }

    public func fact(_ id: Int64) async throws -> Fact? {
        try await writer.read { db in try Row.fetchOne(db, sql: "SELECT * FROM fact WHERE id = ?", arguments: [id]).map(Self.fact) }
    }

    public func reinforce(_ id: Int64) async throws {
        let now = clock.now.epochMilliseconds
        try await writer.write { db in
            try db.execute(sql: "UPDATE fact SET last_confirmed_at = ?, use_count = use_count + 1, tentative = 0 WHERE id = ?", arguments: [now, id])
        }
    }

    /// New text replaces an old fact; history is kept.
    @discardableResult
    public func supersede(_ oldID: Int64, with d: FactDraft, reason: String, sourceEpisode: String?) async throws -> Int64 {
        let now = clock.now.epochMilliseconds
        return try await writer.write { db in
            let old = try String.fetchOne(db, sql: "SELECT text FROM fact WHERE id = ?", arguments: [oldID])
            try Self.ensureEntity(d.subject, db, now: now)
            try db.execute(sql: """
                INSERT INTO fact (subject_entity_id, predicate, object_text, text, type, sensitivity, confidence, importance,
                                  tentative, source_episode_id, created_at, last_confirmed_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?)
                """, arguments: [d.subject, d.predicate, d.object, d.text, d.type.rawValue, d.sensitivity.rawValue,
                                 d.confidence, d.importance, sourceEpisode, now, now])
            let newID = db.lastInsertedRowID
            try db.execute(sql: "UPDATE fact SET superseded_by = ? WHERE id = ?", arguments: [newID, oldID])
            try db.execute(sql: "INSERT INTO fact_history (fact_id, old_text, new_text, changed_at, reason) VALUES (?, ?, ?, ?, ?)",
                           arguments: [oldID, old, d.text, now, reason])
            return newID
        }
    }

    public func forget(_ id: Int64) async throws {
        let now = clock.now.epochMilliseconds
        try await writer.write { db in try db.execute(sql: "UPDATE fact SET deleted_at = ? WHERE id = ?", arguments: [now, id]) }
    }

    /// Facts learned or changed since `date` (weekly "what I know about you" review, B3), newest first.
    /// `previous` is the text the fact replaced, if any. Facts the owner already confirmed since then are left out.
    public func factsLearned(since date: Date, limit: Int = 12) async throws -> [(fact: Fact, previous: String?)] {
        let since = date.epochMilliseconds
        return try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT fact.*, (SELECT old.text FROM fact old WHERE old.superseded_by = fact.id ORDER BY old.id DESC LIMIT 1) AS previous_text
                FROM fact WHERE deleted_at IS NULL AND superseded_by IS NULL AND created_at >= ?
                AND (last_confirmed_at IS NULL OR last_confirmed_at <= created_at)
                ORDER BY created_at DESC, id DESC LIMIT ?
                """, arguments: [since, limit]).map { (Self.fact($0), $0["previous_text"] as String?) }
        }
    }

    /// The owner said "keep" in the memory review: no longer tentative, confirmed now.
    public func confirm(_ id: Int64) async throws {
        let now = clock.now.epochMilliseconds
        try await writer.write { db in
            try db.execute(sql: "UPDATE fact SET tentative = 0, last_confirmed_at = ? WHERE id = ?", arguments: [now + 1, id])
        }
    }

    public func setPinned(_ id: Int64, _ pinned: Bool) async throws {
        try await writer.write { db in try db.execute(sql: "UPDATE fact SET pinned = ? WHERE id = ?", arguments: [pinned, id]) }
    }

    public func markUsed(_ ids: [Int64]) async throws {
        guard !ids.isEmpty else { return }
        let now = clock.now.epochMilliseconds
        try await writer.write { db in
            for id in ids { try db.execute(sql: "UPDATE fact SET last_used_at = ?, use_count = use_count + 1 WHERE id = ?", arguments: [now, id]) }
        }
    }

    /// FTS5 search over facts (BM25; lower is better → converted to 0…1 relevance).
    public func searchFacts(_ query: String, limit: Int = 30) async throws -> [(Fact, Double)] {
        let q = Self.ftsQuery(query)
        guard !q.isEmpty else { return [] }
        return try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT fact.*, bm25(fact_fts) AS score FROM fact_fts JOIN fact ON fact.id = fact_fts.rowid
                WHERE fact_fts MATCH ? AND fact.deleted_at IS NULL AND fact.superseded_by IS NULL
                ORDER BY score LIMIT ?
                """, arguments: [q, limit]).map { row in (Self.fact(row), Self.bm25ToRelevance(row["score"])) }
        }
    }

    // MARK: episodes

    public func insertEpisode(_ e: Episode) async throws {
        try await writer.write { db in
            try db.execute(sql: """
                INSERT INTO episode (id, session_id, started_at, ended_at, summary, topics_json, people_json, importance)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [e.id, e.sessionID, e.startedAt.epochMilliseconds, e.endedAt.epochMilliseconds, e.summary,
                                 Self.json(e.topics), Self.json(e.people), e.importance])
            try db.execute(sql: "INSERT INTO episode_fts (rowid, summary, topics) VALUES ((SELECT rowid FROM episode WHERE id = ?), ?, ?)",
                           arguments: [e.id, e.summary, e.topics.joined(separator: " ")])
        }
    }

    public func searchEpisodes(_ query: String, from: Date? = nil, to: Date? = nil, limit: Int = 20) async throws -> [(Episode, Double)] {
        let q = Self.ftsQuery(query)
        guard !q.isEmpty else { return try await recentEpisodes(from: from, to: to, limit: limit).map { ($0, 0.3) } }
        return try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT episode.*, bm25(episode_fts) AS score FROM episode_fts JOIN episode ON episode.rowid = episode_fts.rowid
                WHERE episode_fts MATCH ? AND (? IS NULL OR episode.started_at >= ?) AND (? IS NULL OR episode.started_at <= ?)
                ORDER BY score LIMIT ?
                """, arguments: [q, from?.epochMilliseconds, from?.epochMilliseconds, to?.epochMilliseconds, to?.epochMilliseconds, limit])
                .map { (Self.episode($0), Self.bm25ToRelevance($0["score"])) }
        }
    }

    public func recentEpisodes(from: Date? = nil, to: Date? = nil, limit: Int = 20) async throws -> [Episode] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM episode WHERE (? IS NULL OR started_at >= ?) AND (? IS NULL OR started_at <= ?)
                ORDER BY started_at DESC LIMIT ?
                """, arguments: [from?.epochMilliseconds, from?.epochMilliseconds, to?.epochMilliseconds, to?.epochMilliseconds, limit]).map(Self.episode)
        }
    }

    // MARK: open loops

    @discardableResult
    public func addOpenLoop(text: String, ownerSide: String = "me", counterpart: String? = nil, dueAt: Date? = nil,
                            sourceEpisode: String? = nil) async throws -> Int64 {
        let now = clock.now.epochMilliseconds
        return try await writer.write { db in
            try Self.ensureEntity(counterpart, db, now: now)
            try db.execute(sql: """
                INSERT INTO open_loop (text, owner_side, counterpart_entity_id, due_at, status, source_episode_id, created_at)
                VALUES (?, ?, ?, ?, 'open', ?, ?)
                """, arguments: [text, ownerSide, counterpart, dueAt?.epochMilliseconds, sourceEpisode, now])
            return db.lastInsertedRowID
        }
    }

    public func openLoops(involving counterpart: String? = nil) async throws -> [OpenLoop] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM open_loop WHERE status = 'open' AND (? IS NULL OR counterpart_entity_id = ?)
                ORDER BY COALESCE(due_at, 9e15), created_at
                """, arguments: [counterpart, counterpart]).map(Self.loop)
        }
    }

    public func closeLoop(_ id: Int64, status: OpenLoop.Status = .done) async throws {
        let now = clock.now.epochMilliseconds
        try await writer.write { db in
            try db.execute(sql: "UPDATE open_loop SET status = ?, closed_at = ? WHERE id = ?", arguments: [status.rawValue, now, id])
        }
    }

    public func markNudged(_ id: Int64) async throws {
        let now = clock.now.epochMilliseconds
        try await writer.write { db in try db.execute(sql: "UPDATE open_loop SET nudged_at = ? WHERE id = ?", arguments: [now, id]) }
    }

    /// Open loops past due by more than `grace` become `expired`.
    @discardableResult
    public func expireLoops(grace: Duration = .seconds(7 * 86_400)) async throws -> Int {
        let cutoff = clock.now.addingTimeInterval(-grace.timeInterval).epochMilliseconds
        return try await writer.write { db in
            try db.execute(sql: "UPDATE open_loop SET status = 'expired' WHERE status = 'open' AND due_at IS NOT NULL AND due_at < ?", arguments: [cutoff])
            return db.changesCount
        }
    }

    // MARK: vectors

    public func saveVector(kind: String, ownerID: String, model: String, vector: [Float]) async throws {
        let data = vector.withUnsafeBufferPointer { Data(buffer: $0) }
        let now = clock.now.epochMilliseconds
        try await writer.write { db in
            try db.execute(sql: """
                INSERT INTO memory_vector (owner_kind, owner_id, model, dim, vector, created_at) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(owner_kind, owner_id, model) DO UPDATE SET vector = excluded.vector, created_at = excluded.created_at
                """, arguments: [kind, ownerID, model, vector.count, data, now])
        }
    }

    public func loadVectors(kind: String, model: String) async throws -> [(String, [Float])] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT owner_id, vector FROM memory_vector WHERE owner_kind = ? AND model = ?", arguments: [kind, model])
                .map { row in
                    let data: Data = row["vector"]
                    let v = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                    return (row["owner_id"], v)
                }
        }
    }

    /// Creates the entity row if missing (facts/loops reference entities by id like "person:sukku").
    static func ensureEntity(_ id: String?, _ db: Database, now: Int64) throws {
        guard let id, !id.isEmpty else { return }
        let prefix = id.split(separator: ":").first.map(String.init) ?? "other"
        let kind = ["person", "project", "place", "org", "app"].contains(prefix) ? prefix : "other"
        let name = id.split(separator: ":").dropFirst().joined(separator: ":")
        try db.execute(sql: "INSERT OR IGNORE INTO entity (id, kind, display_name, canonical_name, created_at) VALUES (?, ?, ?, ?, ?)",
                       arguments: [id, kind, name.isEmpty ? id : name, (name.isEmpty ? id : name).lowercased(), now])
    }

    // MARK: helpers

    static func fact(_ r: Row) -> Fact {
        Fact(id: r["id"], subject: r["subject_entity_id"], predicate: r["predicate"], object: r["object_text"], text: r["text"],
             type: FactType(rawValue: r["type"]) ?? .other, sensitivity: FactSensitivity(rawValue: r["sensitivity"]) ?? .normal,
             confidence: r["confidence"], importance: r["importance"], tentative: r["tentative"],
             sourceEpisode: r["source_episode_id"], createdAt: date(r["created_at"]) ?? .distantPast,
             lastUsedAt: date(r["last_used_at"]), useCount: r["use_count"], pinned: r["pinned"])
    }
    static func episode(_ r: Row) -> Episode {
        Episode(id: r["id"], sessionID: r["session_id"], startedAt: date(r["started_at"]) ?? .distantPast,
                endedAt: date(r["ended_at"]) ?? .distantPast, summary: r["summary"],
                topics: decode(r["topics_json"]), people: decode(r["people_json"]), importance: r["importance"])
    }
    static func loop(_ r: Row) -> OpenLoop {
        OpenLoop(id: r["id"], text: r["text"], ownerSide: r["owner_side"], counterpart: r["counterpart_entity_id"],
                 dueAt: date(r["due_at"]), status: OpenLoop.Status(rawValue: r["status"]) ?? .open,
                 createdAt: date(r["created_at"]) ?? .distantPast, nudgedAt: date(r["nudged_at"]))
    }
    static func date(_ ms: Int64?) -> Date? { ms.map { Date(timeIntervalSince1970: Double($0) / 1000) } }
    static func json(_ a: [String]) -> String { (try? String(data: JSONEncoder().encode(a), encoding: .utf8)) ?? "[]" }
    static func decode(_ s: String?) -> [String] {
        guard let s, let d = s.data(using: .utf8) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: d)) ?? []
    }
    /// Safe FTS5 query: words OR-ed, each as a prefix term; punctuation stripped.
    static func ftsQuery(_ text: String) -> String {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 2 }
        let stop: Set<String> = ["the", "a", "an", "is", "to", "of", "and", "my", "me", "what", "when", "do", "you", "ko", "ka", "ki", "hai", "kya"]
        return words.filter { !stop.contains($0) }.prefix(12).map { "\"\($0)\"*" }.joined(separator: " OR ")
    }
    static func bm25ToRelevance(_ score: Double?) -> Double {
        guard let s = score else { return 0 }
        let x = max(0, -s)               // bm25 is negative; more negative = better
        return x / (x + 2)
    }
}
