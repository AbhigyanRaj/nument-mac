import Foundation
import OmiFoundation

/// Saved `web.search` answers, so a repeated question answers instantly and costs no gateway call.
/// Keyed by the normalized query plus kind; each entry lives for a TTL picked from what was asked
/// (weather 30 min, news 15 min, stable facts 7 days, default 6 h). Time-sensitive asks (prices, scores,
/// "right now", "latest") are never cached. Persisted as a small JSON file, capped with LRU eviction.
public actor WebAnswerCache {
    public struct Entry: Codable, Sendable, Equatable {
        public var answer: String
        public var expires: Date
        public var used: Date
    }

    public static let defaultCapacity = 300

    private let url: URL?
    private let capacity: Int
    private let now: @Sendable () -> Date
    private var entries: [String: Entry]

    /// `url` nil keeps the cache in memory only (tests).
    public init(url: URL?, capacity: Int = WebAnswerCache.defaultCapacity, now: @escaping @Sendable () -> Date = Date.init) {
        self.url = url
        self.capacity = max(1, capacity)
        self.now = now
        if let url, let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([String: Entry].self, from: data) {
            let t = now()
            entries = saved.filter { $0.value.expires > t }
        } else {
            entries = [:]
        }
    }

    /// The app's one cache: `Application Support/Nument/web-answers.json`.
    public static let shared = WebAnswerCache(url: AppPaths.standard.root.appendingPathComponent("web-answers.json"))

    // MARK: Keys and TTLs

    private static let fillers: Set<String> = [
        "a", "an", "the", "please", "omi", "hey", "tell", "me", "can", "could", "you", "what", "whats", "what's",
        "is", "are", "was", "do", "does", "how", "about", "for", "of", "in", "on", "at", "to", "us", "i", "want",
        "know", "show", "give", "find", "search", "look", "up", "check", "quick", "quickly", "just", "like",
    ]

    /// Lowercased, punctuation stripped, filler words dropped, whitespace collapsed.
    /// "What's the weather in Delhi?" and "weather Delhi" give the same key.
    public static func normalize(_ query: String) -> String {
        let lower = query.lowercased().replacingOccurrences(of: "’", with: "'")
        let cleaned = lower.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "'" ? Character($0) : " " }
        let words = String(cleaned).split(separator: " ").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty && !fillers.contains($0) }
        return words.joined(separator: " ")
    }

    private static let volatileWords = [
        "price", "prices", "stock", "stocks", "share price", "sensex", "nifty", "bitcoin", "btc", "crypto", "score",
        "scores", "live", "right now", "latest", "breaking", "current", "currently", "rate", "rates", "exchange",
        "usd", "inr", "flight status", "traffic", "result", "results",
    ]
    private static let weatherWords = ["weather", "temperature", "rain", "forecast", "humidity", "aqi", "air quality", "mausam"]
    private static let newsWords = ["news", "headlines", "today", "tonight", "happened", "update", "updates"]
    private static let stableWords = [
        "who is", "who was", "capital", "meaning", "define", "definition", "born", "founder", "founded", "invented",
        "history", "population", "how many", "how far", "distance", "height", "tallest", "largest", "biggest",
    ]

    private static func has(_ text: String, _ words: [String]) -> Bool {
        let padded = " " + text + " "
        return words.contains { padded.contains(" " + $0 + " ") }
    }

    /// How long an answer to this ask stays good; nil means don't cache it at all.
    public static func ttl(query: String, kind: String?) -> TimeInterval? {
        let q = " " + query.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
            .reduce(into: "") { $0.append($1) } + " "
        let k = kind?.lowercased()
        if k == "fx" || has(q, volatileWords) { return nil }
        if k == "weather" || has(q, weatherWords) { return 30 * 60 }
        if k == "news" || has(q, newsWords) { return 15 * 60 }
        if k == "facts" || has(q, stableWords) { return 7 * 24 * 3600 }
        return 6 * 3600
    }

    public static func key(query: String, kind: String?) -> String {
        let k = (kind ?? "auto").lowercased()
        return (k == "auto" ? "" : k + "|") + normalize(query)
    }

    // MARK: Lookup

    public func answer(query: String, kind: String?) -> String? {
        let key = Self.key(query: query, kind: kind)
        guard var e = entries[key] else { return nil }
        let t = now()
        guard e.expires > t else { entries[key] = nil; return nil }
        e.used = t
        entries[key] = e
        return e.answer
    }

    public func store(_ answer: String, query: String, kind: String?) {
        guard let ttl = Self.ttl(query: query, kind: kind), !Self.normalize(query).isEmpty,
              !answer.isEmpty, answer != "No results." else { return }
        let t = now()
        entries[Self.key(query: query, kind: kind)] = Entry(answer: answer, expires: t.addingTimeInterval(ttl), used: t)
        entries = entries.filter { $0.value.expires > t }
        while entries.count > capacity, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
            entries[oldest] = nil
        }
        save()
    }

    public var count: Int { entries.count }

    private func save() {
        guard let url, let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }

    /// Wraps a search function: a cache hit returns at once, a miss searches and saves the answer.
    public nonisolated func wrapping(
        _ search: @escaping @Sendable (String, String?) async throws -> String
    ) -> @Sendable (String, String?) async throws -> String {
        { query, kind in
            if let hit = await self.answer(query: query, kind: kind) { return hit }
            let fresh = try await search(query, kind)
            await self.store(fresh, query: query, kind: kind)
            return fresh
        }
    }
}
