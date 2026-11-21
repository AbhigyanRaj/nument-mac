import Foundation
import GRDB
import OmiFoundation
import OmiPrivacy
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

    /// The owner asked Omi to remember it (`memory.save`).
    public var isOwnerSaved: Bool { predicate == Fact.ownerSavedPredicate || predicate == "owner_said" }
    public static let ownerSavedPredicate = "noted"
}

/// A past conversation turn found by `MemoryStore.searchTurns`.
public struct TurnHit: Sendable, Equatable {
    public var id: String
    public var sessionID: String
    /// "user" or "assistant".
    public var role: String
    public var text: String
    public var createdAt: Date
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

    /// A fact that has not been forgotten (superseded facts are returned: history and explicit updates use them).
    public func fact(_ id: Int64) async throws -> Fact? {
        try await writer.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM fact WHERE id = ? AND deleted_at IS NULL", arguments: [id]).map(Self.fact)
        }
    }

    /// Current (not forgotten, not superseded) facts among `ids`, in one query.
    public func activeFacts(ids: [Int64]) async throws -> [Fact] {
        guard !ids.isEmpty else { return [] }
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
        return try await writer.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM fact WHERE id IN (\(marks)) AND deleted_at IS NULL AND superseded_by IS NULL",
                arguments: StatementArguments(ids)).map(Self.fact)
        }
    }

    /// Pinned facts plus current facts about the given entities (indexed; used on recall's timed path).
    public func pinnedOrAbout(entities: [String], limit: Int = 60) async throws -> [Fact] {
        let marks = entities.isEmpty ? "NULL" : Array(repeating: "?", count: entities.count).joined(separator: ",")
        return try await writer.read { db in
            try Row.fetchAll(
                db, sql: """
                    SELECT * FROM fact WHERE deleted_at IS NULL AND superseded_by IS NULL
                    AND (pinned = 1 OR subject_entity_id IN (\(marks))) ORDER BY pinned DESC, id DESC LIMIT ?
                    """, arguments: StatementArguments(entities.map { $0 as (any DatabaseValueConvertible)? } + [limit]))
                .map(Self.fact)
        }
    }

    /// The owner edited a fact's wording (Settings → Memory). History is kept; its vector is re-made later.
    public func editText(_ id: Int64, _ text: String) async throws {
        let now = clock.now.epochMilliseconds
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        try await writer.write { db in
            let old = try String.fetchOne(db, sql: "SELECT text FROM fact WHERE id = ?", arguments: [id])
            guard let old, old != clean else { return }
            try db.execute(sql: "UPDATE fact SET text = ?, tentative = 0, last_confirmed_at = ? WHERE id = ?", arguments: [clean, now, id])
            try db.execute(sql: "INSERT INTO fact_history (fact_id, old_text, new_text, changed_at, reason) VALUES (?, ?, ?, ?, 'edited by owner')",
                           arguments: [id, old, clean, now])
            try db.execute(sql: "DELETE FROM memory_vector WHERE owner_kind = 'fact' AND owner_id = ?", arguments: [String(id)])
        }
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

    public func episodes(ids: [String]) async throws -> [Episode] {
        guard !ids.isEmpty else { return [] }
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
        return try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM episode WHERE id IN (\(marks))", arguments: StatementArguments(ids)).map(Self.episode)
        }
    }

    public func hasEpisode(sessionID: String) async throws -> Bool {
        try await writer.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM episode WHERE session_id = ?)", arguments: [sessionID]) ?? false
        }
    }

    // MARK: past turns

    /// FTS5 search over what was said in past conversations ("what did I say about the deck?"), best first.
    public func searchTurns(_ query: String, limit: Int = 10) async throws -> [(TurnHit, Double)] {
        let q = Self.ftsQuery(query)
        guard !q.isEmpty else { return [] }
        return try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT turn.id, turn.session_id, turn.role, turn.text, turn.created_at, bm25(turn_fts) AS score
                FROM turn_fts JOIN turn ON turn.rowid = turn_fts.rowid
                WHERE turn_fts MATCH ? AND turn.text IS NOT NULL ORDER BY score LIMIT ?
                """, arguments: [q, limit]).map { row in
                    (TurnHit(id: row["id"], sessionID: row["session_id"], role: row["role"], text: row["text"],
                             createdAt: Self.date(row["created_at"]) ?? .distantPast),
                     Self.bm25ToRelevance(row["score"]))
                }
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

    /// Facts with no vector for `model` yet (embedding backfill), oldest first.
    public func factsMissingVectors(model: String, limit: Int = 32) async throws -> [(Int64, String)] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, text FROM fact WHERE deleted_at IS NULL AND superseded_by IS NULL AND NOT EXISTS (
                  SELECT 1 FROM memory_vector v WHERE v.owner_kind = 'fact' AND v.owner_id = CAST(fact.id AS TEXT) AND v.model = ?)
                ORDER BY id LIMIT ?
                """, arguments: [model, limit]).map { ($0["id"], $0["text"]) }
        }
    }

    /// Episodes with no vector for `model` yet, oldest first.
    public func episodesMissingVectors(model: String, limit: Int = 32) async throws -> [(String, String)] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, summary FROM episode WHERE NOT EXISTS (
                  SELECT 1 FROM memory_vector v WHERE v.owner_kind = 'episode' AND v.owner_id = episode.id AND v.model = ?)
                ORDER BY started_at LIMIT ?
                """, arguments: [model, limit]).map { ($0["id"], $0["summary"]) }
        }
    }

    /// Fact IDs (as text) that are no longer current: their vectors should leave the index.
    public func retiredFactIDs(among ids: [String]) async throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ",")
        let active = try await writer.read { db in
            try String.fetchSet(db, sql: """
                SELECT CAST(id AS TEXT) FROM fact WHERE CAST(id AS TEXT) IN (\(marks)) AND deleted_at IS NULL AND superseded_by IS NULL
                """, arguments: StatementArguments(ids))
        }
        return Set(ids).subtracting(active)
    }

    // MARK: people

    /// Records a person the owner talked about: an entity (`person:<name>`), a contact row and an alias, so the
    /// name is recognised (masked, resolved, linked to facts) next time. Returns the entity id. Existing contacts
    /// with the same normalised name are reused.
    @discardableResult
    public func rememberPerson(displayName: String) async throws -> String? {
        let display = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let norm = Self.normalizeName(display)
        guard norm.count >= 2 else { return nil }
        let slug = norm.replacingOccurrences(of: " ", with: "_")
        let now = clock.now.epochMilliseconds
        return try await writer.write { db in
            if let row = try Row.fetchOne(db, sql: "SELECT id, entity_id FROM contact WHERE display_norm = ? ORDER BY interaction_count DESC LIMIT 1",
                                          arguments: [norm]) {
                if let entity: String = row["entity_id"] {
                    try db.execute(sql: "UPDATE entity SET last_mentioned_at = ? WHERE id = ?", arguments: [now, entity])
                    return entity
                }
                let entity = "person:" + slug
                try db.execute(sql: "INSERT OR IGNORE INTO entity (id, kind, display_name, canonical_name, created_at, last_mentioned_at) VALUES (?, 'person', ?, ?, ?, ?)",
                               arguments: [entity, display, norm, now, now])
                try db.execute(sql: "UPDATE contact SET entity_id = ? WHERE id = ?", arguments: [entity, row["id"] as String])
                return entity
            }
            let entity = "person:" + slug
            try db.execute(sql: "INSERT OR IGNORE INTO entity (id, kind, display_name, canonical_name, created_at, last_mentioned_at) VALUES (?, 'person', ?, ?, ?, ?)",
                           arguments: [entity, display, norm, now, now])
            try db.execute(sql: "UPDATE entity SET last_mentioned_at = ? WHERE id = ?", arguments: [now, entity])
            try db.execute(sql: """
                INSERT OR IGNORE INTO contact (id, entity_id, source, source_id, display_name, display_norm, squash, updated_at)
                VALUES (?, ?, 'manual', ?, ?, ?, ?, ?)
                """, arguments: ["memory:" + slug, entity, "memory:" + slug, display, norm, Self.squashRepeats(norm), now])
            try db.execute(sql: """
                INSERT OR IGNORE INTO alias (entity_kind, phrase_norm, target_id, target_display, source, confidence)
                VALUES ('person', ?, ?, ?, 'learned', 0.8)
                """, arguments: [norm, entity, display])
            return entity
        }
    }

    /// Another way the owner refers to a person ("manager", "my sister").
    public func addAlias(phrase: String, entityID: String) async throws {
        let norm = Self.normalizeName(phrase)
        guard norm.count >= 2 else { return }
        try await writer.write { db in
            let display = try String.fetchOne(db, sql: "SELECT display_name FROM entity WHERE id = ?", arguments: [entityID]) ?? entityID
            try db.execute(sql: """
                INSERT OR IGNORE INTO alias (entity_kind, phrase_norm, target_id, target_display, source, confidence)
                VALUES ('person', ?, ?, ?, 'learned', 0.6)
                """, arguments: [norm, entityID, display])
        }
    }

    /// People Omi knows by name (contacts linked to an entity), for masking and entity links.
    public func knownPeople(limit: Int = 500) async throws -> [KnownEntity] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT entity_id, display_name FROM contact WHERE entity_id IS NOT NULL AND length(display_name) >= 3
                ORDER BY interaction_count DESC, updated_at DESC LIMIT ?
                """, arguments: [limit]).map { KnownEntity(id: $0["entity_id"], names: [$0["display_name"]]) }
        }
    }

    /// Alias phrases learned for people ("manager" → Rahul), for Settings and the resolver.
    public func aliases(limit: Int = 200) async throws -> [(phrase: String, display: String)] {
        try await writer.read { db in
            try Row.fetchAll(db, sql: "SELECT phrase_norm, target_display FROM alias WHERE entity_kind = 'person' ORDER BY id DESC LIMIT ?",
                             arguments: [limit]).map { ($0["phrase_norm"], $0["target_display"]) }
        }
    }

    /// "Rāhul  Mehtā!" / "राहुल" → "rahul mehta" / "rahul".
    static func normalizeName(_ s: String) -> String {
        var t = s.lowercased()
        if t.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) }) {
            t = HindiGloss.romanize(t)
        }
        t = t.applyingTransform(.stripDiacritics, reverse: false) ?? t
        return String(t.map { $0.isLetter || $0.isNumber ? $0 : " " }).split(separator: " ").joined(separator: " ")
    }

    static func squashRepeats(_ s: String) -> String {
        var out = ""
        for ch in s where ch != out.last { out.append(ch) }
        return out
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
