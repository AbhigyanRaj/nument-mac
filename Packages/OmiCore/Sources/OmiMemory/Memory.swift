import Accelerate
import Foundation
import OmiFoundation
import OmiPrivacy
import Synchronization

// MARK: - Embeddings

/// Produces L2-normalised sentence embeddings (Apple NaturalLanguage on device; fakes in tests).
public protocol Embedder: Sendable {
    var modelID: String { get }
    func embed(_ texts: [String]) async throws -> [[Float]]
    /// True when `embed` would not first have to load a model. Recall runs under a deadline and skips vectors
    /// (and calls `warmUp`) when this is false.
    func isReady() async -> Bool
    /// Loads the model in the background.
    func warmUp() async
    /// Maps a cosine similarity to 0…1 relevance (0 = unrelated). Models differ in their baseline similarity.
    func relevance(cosine: Double) -> Double
}

extension Embedder {
    public func isReady() async -> Bool { true }
    public func warmUp() async {}
    public func relevance(cosine: Double) -> Double { max(0, cosine) }
}

/// Brute-force cosine search over normalised vectors (fast enough for < 50k items with Accelerate).
public final class VectorIndex: Sendable {
    private let items = Mutex<[(id: String, v: [Float])]>([])
    public init() {}
    public var count: Int { items.withLock { $0.count } }
    public var ids: [String] { items.withLock { $0.map(\.id) } }

    public func replaceAll(_ all: [(String, [Float])]) { items.withLock { $0 = all.map { (id: $0.0, v: $0.1) } } }
    public func upsert(_ id: String, _ v: [Float]) {
        items.withLock { arr in
            if let i = arr.firstIndex(where: { $0.id == id }) { arr[i].v = v } else { arr.append((id: id, v: v)) }
        }
    }
    public func remove(_ id: String) { items.withLock { $0.removeAll { $0.id == id } } }

    public func search(_ q: [Float], k: Int) -> [(String, Double)] {
        items.withLock { arr in
            var scored: [(String, Double)] = []
            scored.reserveCapacity(arr.count)
            for item in arr where item.v.count == q.count {
                scored.append((item.id, Double(vDSP.dot(item.v, q))))
            }
            return Array(scored.sorted { $0.1 > $1.1 }.prefix(k))
        }
    }

    public static func normalize(_ v: [Float]) -> [Float] {
        let n = sqrt(vDSP.sumOfSquares(v))
        return n > 0 ? vDSP.divide(v, n) : v
    }
}

// MARK: - Working memory (current session)

public struct MemoryTurn: Sendable, Equatable {
    public enum Role: String, Sendable { case user, assistant, tool }
    public var role: Role
    public var text: String
    public var at: Date
    public init(_ role: Role, _ text: String, at: Date = Date()) { self.role = role; self.text = text; self.at = at }
}

public struct RecentEntity: Sendable, Equatable {
    public var ref: String        // "person:contact_123", "file:/…", "url:…"
    public var label: String      // "Rahul Mehta (WhatsApp)"
    public init(ref: String, label: String) { self.ref = ref; self.label = label }
}

/// Last ~10 turns verbatim + rolling summary + recent-entities stack (for "him", "usko", "that file").
public actor WorkingMemory {
    public private(set) var turns: [MemoryTurn] = []
    public private(set) var summary: String = ""
    public private(set) var entities: [RecentEntity] = []
    private let maxTurns: Int
    private let maxEntities: Int
    /// Called with turns that fell out of the window, to update the rolling summary (LLM, async).
    private let summarize: (@Sendable (_ previous: String, _ dropped: [MemoryTurn]) async -> String)?

    public init(maxTurns: Int = 10, maxEntities: Int = 8,
                summarize: (@Sendable (String, [MemoryTurn]) async -> String)? = nil) {
        self.maxTurns = maxTurns; self.maxEntities = maxEntities; self.summarize = summarize
    }

    public func append(_ turn: MemoryTurn) async {
        turns.append(turn)
        guard turns.count > maxTurns else { return }
        let dropped = Array(turns.prefix(turns.count - maxTurns))
        turns.removeFirst(dropped.count)
        if let summarize { summary = await summarize(summary, dropped) }
        else { summary = Self.naiveSummary(summary, dropped) }
    }

    public func mention(_ e: RecentEntity) {
        entities.removeAll { $0.ref == e.ref }
        entities.insert(e, at: 0)
        if entities.count > maxEntities { entities.removeLast(entities.count - maxEntities) }
    }

    public func reset() { turns = []; summary = ""; entities = [] }

    /// Prompt block for the context builder.
    public func render() -> String {
        var out: [String] = []
        if !summary.isEmpty { out.append("Earlier in this conversation: \(summary)") }
        if !entities.isEmpty {
            out.append("Recent things mentioned: " + entities.enumerated().map { "e\($0.offset + 1) \($0.element.label)" }.joined(separator: "; "))
        }
        return out.joined(separator: "\n")
    }

    static func naiveSummary(_ prev: String, _ dropped: [MemoryTurn]) -> String {
        let add = dropped.filter { $0.role == .user }.map { String($0.text.prefix(80)) }.joined(separator: " · ")
        let s = [prev, add].filter { !$0.isEmpty }.joined(separator: " · ")
        return String(s.suffix(600))
    }
}

// MARK: - Recall

public struct RecalledItem: Sendable, Equatable {
    public enum Kind: String, Sendable { case fact, episode, openLoop, turn }
    public var kind: Kind
    public var id: String
    public var text: String
    public var date: Date?
    public var tentative: Bool
    public var score: Double
}

public struct RecallQuery: Sendable {
    public var text: String
    /// The owner's previous messages in this conversation (newest last): "and his birthday?" needs them.
    /// They widen the search; recap detection and ranking still follow `text`.
    public var context: [String]
    public var entityIDs: [String]          // people/projects mentioned
    public var tokenBudget: Int
    public var limit: Int
    /// "Now" for relative dates in recap questions ("what did we talk about yesterday"); nil = the recall clock.
    public var now: Date?
    public var timeZone: TimeZone
    /// Also search past conversation turns ("what did I say about…"; `memory.search` only).
    public var includeTurns: Bool
    public init(text: String, context: [String] = [], entityIDs: [String] = [], tokenBudget: Int = 1_200, limit: Int = 10,
                now: Date? = nil, timeZone: TimeZone = TimeZone(identifier: "Asia/Kolkata") ?? .current,
                includeTurns: Bool = false) {
        self.text = text; self.context = context; self.entityIDs = entityIDs; self.tokenBudget = tokenBudget; self.limit = limit
        self.now = now; self.timeZone = timeZone; self.includeTurns = includeTurns
    }
}

/// "What did we talk about yesterday?", "humne kal kya baat ki?", "last time you told me…": a question about past
/// conversations. Recall then brings the episodes of that period even when no word matches their summaries (B3).
public enum ConversationRecap {
    static let phrases = [
        "talk about", "talked about", "talking about", "talk earlier", "we discuss", "we discussed", "were we discussing",
        "did we discuss", "we spoke", "we chatted", "our conversation", "our chat", "last conversation", "last time we",
        "you told me", "i told you", "i asked you", "did i ask you", "did i tell you", "we were saying", "remind me what we",
        "baat ki", "baat hui", "baat kar rahe", "baatein", "kya baat", "kya bola tha", "kya kaha tha", "maine kya pucha",
        "बात की", "बात हुई", "क्या बात", "क्या कहा था",
    ]

    /// nil = not a recap question; otherwise the period it asks about (default: the last 14 days).
    public static func range(for text: String, now: Date, timeZone: TimeZone) -> DateInterval? {
        let lower = " " + text.lowercased().replacingOccurrences(of: "?", with: " ") + " "
        guard phrases.contains(where: { lower.contains($0) }) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let today = cal.startOfDay(for: now)
        func days(_ n: Int) -> Date { cal.date(byAdding: .day, value: n, to: today) ?? today }
        if [" day before yesterday ", " parso ", " परसों "].contains(where: lower.contains) {
            return DateInterval(start: days(-2), end: days(-1))
        }
        if [" yesterday ", " kal ", " last night ", " कल "].contains(where: lower.contains) {
            return DateInterval(start: days(-1), end: today)
        }
        if [" today ", " this morning ", " earlier ", " aaj ", " आज "].contains(where: lower.contains) {
            return DateInterval(start: today, end: max(now, today))
        }
        if [" last week ", " this week ", " pichhle hafte ", " is hafte "].contains(where: lower.contains) {
            return DateInterval(start: days(-7), end: max(now, today))
        }
        return DateInterval(start: days(-14), end: max(now, today))
    }
}

/// Hybrid recall (Step 14.5): BM25 + vectors + recency + importance + usage + entity/pinned boosts.
/// Everything on the timed path is an indexed lookup (FTS, vector index, entity/pinned index); usage counters are
/// updated afterwards, off the deadline.
public struct Recall: Sendable {
    let store: MemoryStore
    let embedder: (any Embedder)?
    let factIndex: VectorIndex
    let episodeIndex: VectorIndex
    let indexer: MemoryIndexer?
    let clock: any OmiClock

    public init(store: MemoryStore, embedder: (any Embedder)?, factIndex: VectorIndex, episodeIndex: VectorIndex = VectorIndex(),
                clock: any OmiClock = SystemClock()) {
        self.store = store; self.embedder = embedder; self.factIndex = factIndex; self.episodeIndex = episodeIndex
        self.indexer = nil; self.clock = clock
    }

    /// Recall over an indexer's vectors (the app): new facts and episodes are embedded as they are written.
    public init(store: MemoryStore, indexer: MemoryIndexer, clock: any OmiClock = SystemClock()) {
        self.store = store; self.embedder = indexer.embedder; self.factIndex = indexer.facts; self.episodeIndex = indexer.episodes
        self.indexer = indexer; self.clock = clock
    }

    /// Something was written to memory: embed it in the background so the next recall finds it by meaning too.
    public func noteWrite() { indexer?.noteWrite() }

    public func recall(_ q: RecallQuery) async throws -> [RecalledItem] {
        let wide = ([q.text] + q.context.suffix(2)).joined(separator: " ")
        let searchText = HindiGloss.expand(wide)
        var bm25: [Int64: Double] = [:]
        var facts: [Int64: Fact] = [:]
        for (f, s) in try await store.searchFacts(searchText, limit: 40) { bm25[f.id] = s; facts[f.id] = f }

        var semantic: [Int64: Double] = [:]
        var semanticEpisodes: [String: Double] = [:]
        if let embedder, factIndex.count > 0 || episodeIndex.count > 0 {
            if await embedder.isReady() {
                if let qv = try? await embedder.embed([HindiGloss.forEmbedding(wide)]).first {
                    let v = VectorIndex.normalize(qv)
                    var missing: [Int64] = []
                    for (id, s) in factIndex.search(v, k: 40) {
                        guard let i = Int64(id) else { continue }
                        let r = embedder.relevance(cosine: s)
                        guard r > 0.05 else { continue }
                        semantic[i] = r
                        if facts[i] == nil { missing.append(i) }
                    }
                    for f in try await store.activeFacts(ids: missing) { facts[f.id] = f }
                    for (id, s) in episodeIndex.search(v, k: 8) {
                        let r = embedder.relevance(cosine: s)
                        if r > 0.05 { semanticEpisodes[id] = r }
                    }
                }
            } else {
                Task.detached(priority: .utility) { await embedder.warmUp() }
            }
        }
        // Entity-linked and pinned facts are always considered (indexed lookups, not a scan).
        for f in try await store.pinnedOrAbout(entities: q.entityIDs) { facts[f.id] = f }

        let now = clock.now
        var items: [RecalledItem] = facts.values.map { f in
            let ageDays = now.timeIntervalSince(f.lastUsedAt ?? f.createdAt) / 86_400
            let halfLife: Double = (f.type == .profile || f.type == .relationship) ? 365 : 30
            let recency = exp(-ageDays / halfLife)
            let usage = min(1, log(1 + Double(f.useCount)) / 3)
            let relevance = 0.40 * (semantic[f.id] ?? 0) + 0.20 * (bm25[f.id] ?? 0)
            var score = relevance + 0.15 * recency + 0.15 * f.importance + 0.10 * usage
            if let s = f.subject, q.entityIDs.contains(s) { score += 0.25 }
            if f.pinned { score += 0.20 }
            if f.tentative { score -= 0.10 }
            // Matched by nothing but recency and importance: not relevant to this question.
            if relevance == 0, !f.pinned, !(f.subject.map(q.entityIDs.contains) ?? false) { score = 0 }
            return RecalledItem(kind: .fact, id: String(f.id), text: f.text, date: f.createdAt, tentative: f.tentative, score: score)
        }
        var episodeIDs = Set<String>()
        // "What did we talk about…": the episodes of that period first, newest first, whatever their words.
        if let range = ConversationRecap.range(for: q.text, now: q.now ?? now, timeZone: q.timeZone) {
            for (i, e) in try await store.recentEpisodes(from: range.start, to: range.end, limit: 5).enumerated() {
                episodeIDs.insert(e.id)
                items.append(RecalledItem(kind: .episode, id: e.id, text: e.summary, date: e.startedAt, tentative: false,
                                          score: 0.9 - 0.02 * Double(i)))
            }
        }
        var episodeBM25: [String: (Episode, Double)] = [:]
        for (e, s) in try await store.searchEpisodes(searchText, limit: 8) where !episodeIDs.contains(e.id) { episodeBM25[e.id] = (e, s) }
        let vectorOnly = semanticEpisodes.keys.filter { episodeBM25[$0] == nil && !episodeIDs.contains($0) }
        for e in try await store.episodes(ids: Array(vectorOnly)) { episodeBM25[e.id] = (e, 0) }
        for (id, pair) in episodeBM25 {
            let (e, s) = pair
            let ageDays = now.timeIntervalSince(e.startedAt) / 86_400
            items.append(RecalledItem(kind: .episode, id: e.id, text: e.summary, date: e.startedAt, tentative: false,
                                      score: 0.25 * s + 0.30 * (semanticEpisodes[id] ?? 0) + 0.15 * exp(-ageDays / 30) + 0.15 * e.importance))
        }
        let words = searchText.lowercased().split(separator: " ").filter { $0.count > 3 }
        for loop in try await store.openLoops() where loop.counterpart.map(q.entityIDs.contains) ?? false
            || words.contains(where: { loop.text.lowercased().contains($0) }) {
            items.append(RecalledItem(kind: .openLoop, id: String(loop.id), text: loop.text, date: loop.dueAt, tentative: false, score: 0.6))
        }
        if q.includeTurns {
            for (t, s) in try await store.searchTurns(searchText, limit: 6) {
                let who = t.role == "user" ? "Owner said" : "Omi said"
                items.append(RecalledItem(kind: .turn, id: t.id, text: "\(who): \(Minimizer.truncate(t.text, max: 300))",
                                          date: t.createdAt, tentative: false, score: 0.2 + 0.3 * s))
            }
        }

        items.sort { $0.score > $1.score }
        var out: [RecalledItem] = []
        var tokens = 0
        for item in items where item.score > 0.15 {
            let t = Minimizer.estimatedTokens(item.text) + 6
            if tokens + t > q.tokenBudget || out.count >= q.limit { break }
            out.append(item); tokens += t
        }
        // Usage counters are a write: never on the timed path, never able to fail the recall.
        let used = out.filter { $0.kind == .fact }.compactMap { Int64($0.id) }
        if !used.isEmpty {
            let store = self.store
            Task.detached(priority: .utility) { try? await store.markUsed(used) }
        }
        return out
    }

    public static func render(_ items: [RecalledItem]) -> String {
        let df = DateFormatter()
        df.dateFormat = "d MMM yyyy"
        return items.map { i in
            let when = i.date.map { " (\(df.string(from: $0)))" } ?? ""
            return "- [\(i.kind.rawValue)\(i.tentative ? ", tentative" : "")] \(i.text)\(when)"
        }.joined(separator: "\n")
    }
}

// MARK: - Write policy (Step 14.4)

public struct ExtractionResult: Sendable, Codable, Equatable {
    public struct EpisodeOut: Sendable, Codable, Equatable {
        public var summary: String; public var topics: [String]; public var people: [String]
        public var outcome: String?; public var importance: Double
    }
    public struct Update: Sendable, Codable, Equatable { public var fact_id: Int64; public var new_text: String; public var reason: String }
    public struct LoopOut: Sendable, Codable, Equatable {
        public var text: String; public var owner_side: String; public var due: String?; public var counterpart: String?
    }
    public var episode: EpisodeOut?
    public var facts: [FactDraft]
    public var updates: [Update]
    public var open_loops: [LoopOut]
    public var closed_loops: [Int64]
}

public struct WritePolicy: Sendable {
    public var minConfidence = 0.6
    public var tentativeBelow = 0.8
    public var minImportance = 0.3
    public init() {}

    public enum Decision: Sendable, Equatable { case drop(String), insert(tentative: Bool), reinforce(Int64), supersede(Int64) }

    /// Decides what to do with one extracted fact. `explicitRemember` = the user said "remember" in this session.
    public func decide(_ d: FactDraft, existing: [Fact], explicitRemember: Bool) -> Decision {
        if SecretScanner.containsSecret(d.text) || SecretScanner.containsSecret(d.object ?? "") { return .drop("secret") }
        if d.sensitivity == .sensitive && !explicitRemember { return .drop("sensitive without consent") }
        if d.confidence < minConfidence { return .drop("low confidence") }
        if d.importance < minImportance && !explicitRemember { return .drop("not important") }
        let norm = Self.norm(d.object ?? d.text)
        if let same = existing.first(where: { Self.norm($0.object ?? $0.text) == norm || Self.norm($0.text) == Self.norm(d.text) }) {
            return .reinforce(same.id)
        }
        // Only single-valued attributes replace each other ("lives in Delhi" replaces "lives in Gurgaon").
        // Multi-valued ones coexist: a second repo, friend or liked song is added, not swapped in.
        if Self.isSingleValued(d.predicate), let conflicting = existing.first { return .supersede(conflicting.id) }
        return .insert(tentative: d.confidence < tentativeBelow && !explicitRemember)
    }

    /// Predicates with one current value per subject. Everything else is multi-valued. Explicit `updates` from the
    /// extractor still replace any fact.
    public static let singleValuedPredicates: Set<String> = [
        "name", "full_name", "first_name", "last_name", "nickname", "birthday", "date_of_birth", "dob", "age",
        "lives_in", "city", "home_city", "current_city", "location", "home", "address", "home_address", "hometown",
        "works_at", "employer", "company", "workplace", "job", "job_title", "title", "occupation", "profession", "role",
        "position", "designation", "email", "email_address", "phone", "phone_number", "mobile", "spouse", "wife",
        "husband", "partner", "relationship_status", "marital_status", "timezone", "time_zone", "gender", "pronouns",
        "native_language", "mother_tongue", "manager", "boss", "is_named", "called",
    ]

    /// "Lives In", "lives-in", "livesIn" → "lives_in".
    public static func normalizePredicate(_ p: String) -> String {
        var out = ""
        for ch in p.trimmingCharacters(in: .whitespaces) {
            if ch.isUppercase, !out.isEmpty, out.last != "_" { out.append("_") }
            if ch.isLetter || ch.isNumber { out += ch.lowercased() } else if out.last != "_" { out.append("_") }
        }
        return out.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }

    public static func isSingleValued(_ predicate: String) -> Bool {
        singleValuedPredicates.contains(normalizePredicate(predicate))
    }

    public static func norm(_ s: String) -> String {
        s.lowercased().filter { $0.isLetter || $0.isNumber || $0 == " " }.split(separator: " ").joined(separator: " ")
    }
}

/// Applies an extraction result with the write policy. Returns the IDs written (for embedding).
public struct MemoryWriter: Sendable {
    let store: MemoryStore
    let policy: WritePolicy
    public init(store: MemoryStore, policy: WritePolicy = WritePolicy()) { self.store = store; self.policy = policy }

    @discardableResult
    public func apply(_ r: ExtractionResult, sessionID: String?, startedAt: Date, endedAt: Date,
                      explicitRemember: Bool) async throws -> [Int64] {
        var episodeID: String?
        if let e = r.episode, !SecretScanner.containsSecret(e.summary) {
            let id = OmiID.make(at: startedAt)
            try await store.insertEpisode(Episode(id: id, sessionID: sessionID, startedAt: startedAt, endedAt: endedAt,
                                                  summary: e.summary, topics: e.topics, people: e.people, importance: e.importance))
            episodeID = id
        }
        // People mentioned get an entity, a contact and alias rows, so their names are recognised next time.
        var personIDs: [String: String] = [:]   // raw name → entity id
        for name in r.episode?.people ?? [] { if let id = try await rememberPerson(name) { personIDs[name] = id } }
        var written: [Int64] = []
        for var d in r.facts {
            if let subject = d.subject, Self.isRawName(subject), d.type == .relationship || d.type == .personInfo {
                var known = personIDs[subject]
                if known == nil { known = try await rememberPerson(subject) }
                if let id = known {
                    personIDs[subject] = id
                    d.subject = id
                    if d.type == .relationship, let role = d.object, role.split(separator: " ").count <= 3 {
                        try? await store.addAlias(phrase: role, entityID: id)
                    }
                }
            }
            let existing = try await store.activeFacts(subject: d.subject, predicate: d.predicate)
            switch policy.decide(d, existing: existing, explicitRemember: explicitRemember) {
            case .drop: continue
            case .reinforce(let id): try await store.reinforce(id)
            case .supersede(let id): written.append(try await store.supersede(id, with: d, reason: "updated in conversation", sourceEpisode: episodeID))
            case .insert(let tentative): written.append(try await store.insertFact(d, tentative: tentative, sourceEpisode: episodeID))
            }
        }
        for u in r.updates where !SecretScanner.containsSecret(u.new_text) {
            guard let old = try await store.fact(u.fact_id) else { continue }
            var d = FactDraft(subject: old.subject, predicate: old.predicate, object: old.object, text: u.new_text,
                              type: old.type, sensitivity: old.sensitivity, confidence: 0.9, importance: old.importance)
            d.object = nil
            written.append(try await store.supersede(old.id, with: d, reason: u.reason, sourceEpisode: episodeID))
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withFullDate]
        for l in r.open_loops where !SecretScanner.containsSecret(l.text) {
            try await store.addOpenLoop(text: l.text, ownerSide: l.owner_side, counterpart: l.counterpart,
                                        dueAt: l.due.flatMap { iso.date(from: $0) }, sourceEpisode: episodeID)
        }
        for id in r.closed_loops { try await store.closeLoop(id) }
        return written
    }

    /// A name, not an entity id ("Sukku", not "person:sukku" / "contact:12").
    static func isRawName(_ s: String) -> Bool {
        !s.contains(":") && !s.isEmpty && s.lowercased() != "owner" && s.split(separator: " ").count <= 4
            && !s.contains(MaskToken.open)
    }

    private func rememberPerson(_ name: String) async throws -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(":") { return trimmed }             // already an entity id
        guard Self.isRawName(trimmed), !SecretScanner.containsSecret(trimmed) else { return nil }
        return try await store.rememberPerson(displayName: trimmed)
    }
}

// MARK: - Core notebook (Step 14.8)

public struct CoreNotebook: Sendable {
    public static let quotas: [(FactType, Int)] = [(.profile, 8), (.relationship, 12), (.personInfo, 4), (.project, 8),
                                                   (.preference, 6), (.routine, 4), (.plan, 4)]
    public static let maxFacts = 40

    public static func select(_ facts: [Fact], now: Date) -> [Fact] {
        func rank(_ f: Fact) -> Double {
            let age = now.timeIntervalSince(f.lastUsedAt ?? f.createdAt) / 86_400
            return (f.pinned ? 10 : 0) + f.importance * (0.5 + 0.5 * exp(-age / 60)) * log(2 + Double(f.useCount))
        }
        let eligible = facts.filter { !$0.tentative && $0.sensitivity != .sensitive }
        var chosen: [Fact] = eligible.filter(\.pinned)
        // What the owner explicitly asked Omi to remember is always in, whatever its type (newest first).
        let saved = eligible.filter { $0.isOwnerSaved && !$0.pinned }.sorted { $0.createdAt > $1.createdAt }
        chosen += saved.prefix(ownerSavedQuota)
        var taken = Set(chosen.map(\.id))
        for (type, quota) in quotas {
            let pool = eligible.filter { $0.type == type && !taken.contains($0.id) }.sorted { rank($0) > rank($1) }
            for f in pool.prefix(quota) { chosen.append(f); taken.insert(f.id) }
        }
        return Array(chosen.prefix(maxFacts))
    }

    public static let ownerSavedQuota = 12

    public static func render(_ facts: [Fact]) -> String {
        let titles: [FactType: String] = [.profile: "About", .relationship: "People", .personInfo: "People", .project: "Projects",
                                          .preference: "Preferences", .routine: "Routines", .plan: "Current plans",
                                          .opinion: "Preferences", .skillHint: "Preferences", .other: "Noted"]
        var groups: [(String, [String])] = []
        for f in facts {
            let t = titles[f.type] ?? "Other"
            if let i = groups.firstIndex(where: { $0.0 == t }) { groups[i].1.append(f.text) } else { groups.append((t, [f.text])) }
        }
        return groups.map { "- \($0.0): " + $0.1.joined(separator: "; ") }.joined(separator: "\n")
    }
}
