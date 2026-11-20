import Accelerate
import Foundation
import OmiFoundation
import OmiPrivacy
import Synchronization

// MARK: - Embeddings

/// Produces L2-normalised sentence embeddings (EmbeddingGemma on device; fakes in tests).
public protocol Embedder: Sendable {
    var modelID: String { get }
    func embed(_ texts: [String]) async throws -> [[Float]]
}

/// Brute-force cosine search over normalised vectors (fast enough for < 50k items with Accelerate).
public final class VectorIndex: Sendable {
    private let items = Mutex<[(id: String, v: [Float])]>([])
    public init() {}
    public var count: Int { items.withLock { $0.count } }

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
    public enum Kind: String, Sendable { case fact, episode, openLoop }
    public var kind: Kind
    public var id: String
    public var text: String
    public var date: Date?
    public var tentative: Bool
    public var score: Double
}

public struct RecallQuery: Sendable {
    public var text: String
    public var entityIDs: [String]          // people/projects mentioned
    public var tokenBudget: Int
    public var limit: Int
    /// "Now" for relative dates in recap questions ("what did we talk about yesterday"); nil = the recall clock.
    public var now: Date?
    public var timeZone: TimeZone
    public init(text: String, entityIDs: [String] = [], tokenBudget: Int = 1_200, limit: Int = 10, now: Date? = nil,
                timeZone: TimeZone = TimeZone(identifier: "Asia/Kolkata") ?? .current) {
        self.text = text; self.entityIDs = entityIDs; self.tokenBudget = tokenBudget; self.limit = limit
        self.now = now; self.timeZone = timeZone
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
public struct Recall: Sendable {
    let store: MemoryStore
    let embedder: (any Embedder)?
    let factIndex: VectorIndex
    let clock: any OmiClock

    public init(store: MemoryStore, embedder: (any Embedder)?, factIndex: VectorIndex, clock: any OmiClock = SystemClock()) {
        self.store = store; self.embedder = embedder; self.factIndex = factIndex; self.clock = clock
    }

    public func recall(_ q: RecallQuery) async throws -> [RecalledItem] {
        var bm25: [Int64: Double] = [:]
        var facts: [Int64: Fact] = [:]
        for (f, s) in try await store.searchFacts(q.text, limit: 40) { bm25[f.id] = s; facts[f.id] = f }

        var semantic: [Int64: Double] = [:]
        if let embedder, factIndex.count > 0, let qv = try? await embedder.embed([q.text]).first {
            for (id, s) in factIndex.search(VectorIndex.normalize(qv), k: 40) {
                guard let i = Int64(id) else { continue }
                semantic[i] = max(0, s)
                if facts[i] == nil, let f = try await store.fact(i) { facts[i] = f }
            }
        }
        // Entity-linked and pinned facts always considered.
        let all = try await store.allActiveFacts(limit: 2_000)
        for f in all where f.pinned || (f.subject.map(q.entityIDs.contains) ?? false) { facts[f.id] = f }

        let now = clock.now
        var items: [RecalledItem] = facts.values.map { f in
            let ageDays = now.timeIntervalSince(f.lastUsedAt ?? f.createdAt) / 86_400
            let halfLife: Double = (f.type == .profile || f.type == .relationship) ? 365 : 30
            let recency = exp(-ageDays / halfLife)
            let usage = min(1, log(1 + Double(f.useCount)) / 3)
            var score = 0.40 * (semantic[f.id] ?? 0) + 0.20 * (bm25[f.id] ?? 0) + 0.15 * recency + 0.15 * f.importance + 0.10 * usage
            if let s = f.subject, q.entityIDs.contains(s) { score += 0.25 }
            if f.pinned { score += 0.20 }
            if f.tentative { score -= 0.10 }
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
        for (e, s) in try await store.searchEpisodes(q.text, limit: 8) where !episodeIDs.contains(e.id) {
            let ageDays = now.timeIntervalSince(e.startedAt) / 86_400
            items.append(RecalledItem(kind: .episode, id: e.id, text: e.summary, date: e.startedAt, tentative: false,
                                      score: 0.25 * s + 0.15 * exp(-ageDays / 30) + 0.15 * e.importance))
        }
        for loop in try await store.openLoops() where loop.counterpart.map(q.entityIDs.contains) ?? false
            || q.text.lowercased().split(separator: " ").contains(where: { loop.text.lowercased().contains($0) && $0.count > 3 }) {
            items.append(RecalledItem(kind: .openLoop, id: String(loop.id), text: loop.text, date: loop.dueAt, tentative: false, score: 0.6))
        }

        items.sort { $0.score > $1.score }
        var out: [RecalledItem] = []
        var tokens = 0
        for item in items where item.score > 0.15 {
            let t = Minimizer.estimatedTokens(item.text) + 6
            if tokens + t > q.tokenBudget || out.count >= q.limit { break }
            out.append(item); tokens += t
        }
        try await store.markUsed(out.filter { $0.kind == .fact }.compactMap { Int64($0.id) })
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
        if let conflicting = existing.first { return .supersede(conflicting.id) }
        return .insert(tentative: d.confidence < tentativeBelow && !explicitRemember)
    }

    static func norm(_ s: String) -> String {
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
        var written: [Int64] = []
        for d in r.facts {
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
        for (type, quota) in quotas {
            let pool = eligible.filter { $0.type == type && !$0.pinned }.sorted { rank($0) > rank($1) }
            chosen += pool.prefix(quota)
        }
        return Array(chosen.prefix(maxFacts))
    }

    public static func render(_ facts: [Fact]) -> String {
        let titles: [FactType: String] = [.profile: "About", .relationship: "People", .personInfo: "People", .project: "Projects",
                                          .preference: "Preferences", .routine: "Routines", .plan: "Current plans"]
        var groups: [(String, [String])] = []
        for f in facts {
            let t = titles[f.type] ?? "Other"
            if let i = groups.firstIndex(where: { $0.0 == t }) { groups[i].1.append(f.text) } else { groups.append((t, [f.text])) }
        }
        return groups.map { "- \($0.0): " + $0.1.joined(separator: "; ") }.joined(separator: "\n")
    }
}
