import Foundation
import NaturalLanguage
import OmiFoundation
import Synchronization

// MARK: - Hindi / Hinglish glosses

/// Bridges Hindi and Hinglish questions to the English memories they are about. Devanagari is romanised
/// ("मेरी बहन" → "meri bahan") and common Hindi words get an English gloss appended ("sister"), so both full-text
/// search and the English sentence embedder can match "मेरी बहन का जन्मदिन कब है" to "My sister's birthday is…".
public enum HindiGloss {
    static let glossary: [String: String] = [
        "mera": "my", "meri": "my", "mere": "my", "mujhe": "me", "hamara": "our", "hamari": "our", "apna": "own",
        "kaun": "who", "kon": "who", "kya": "what", "kaunsa": "which", "kaunsi": "which", "kahan": "where", "kaha": "where",
        "kidhar": "where", "kab": "when", "kaise": "how", "kitna": "how much", "kitni": "how much", "kyun": "why",
        "rehta": "live", "rehti": "live", "rehte": "live", "rahta": "live", "rahti": "live", "rahata": "live", "rahati": "live",
        "behen": "sister", "bahen": "sister", "bahan": "sister", "didi": "sister", "bhai": "brother", "bhaiya": "brother",
        "maa": "mother", "mummy": "mother", "mumma": "mother", "mata": "mother", "papa": "father", "pita": "father",
        "biwi": "wife", "patni": "wife", "pati": "husband", "dost": "friend", "dosti": "friend", "beta": "son", "beti": "daughter",
        "bachcha": "child", "baccha": "child", "bachche": "children", "janmdin": "birthday", "janmadin": "birthday",
        "saalgirah": "anniversary", "shaadi": "wedding marriage", "naam": "name", "umar": "age", "umr": "age",
        "kaam": "work job", "naukri": "job", "daftar": "office", "ghar": "home house", "shahar": "city", "gaon": "village",
        "pasand": "like favourite", "napasand": "dislike", "khana": "food", "khata": "eat", "khati": "eat", "peeta": "drink",
        "peeti": "drink", "gaana": "song", "gana": "song", "gaane": "songs", "kitab": "book", "gaadi": "car", "gadi": "car",
        "yaad": "remember", "vaada": "promise", "wada": "promise", "baat": "talk", "mainejar": "manager", "menejar": "manager",
        "bos": "boss", "projekt": "project", "riporajitari": "repository", "kampani": "company", "kampni": "company",
        "doktar": "doctor", "skool": "school", "kolej": "college", "phon": "phone", "nambar": "number", "pata": "address",
        "subah": "morning", "shaam": "evening", "raat": "night", "hafta": "week", "mahina": "month", "saal": "year",
        "mitting": "meeting", "miting": "meeting", "chai": "tea", "kofi": "coffee", "kaufi": "coffee",
    ]

    /// Devanagari → Latin ASCII with the final inherent vowel dropped ("कौन" → "kaun", not "kauna").
    public static func romanize(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) }) else { return text }
        let latin = text.applyingTransform(StringTransform("Devanagari-Latin"), reverse: false) ?? text
        let words = latin.split(separator: " ", omittingEmptySubsequences: false).map { word -> String in
            var w = String(word)
            // Nasal marks ("hūm̐", "maiṁ") carry no meaning for matching.
            for mark in ["m\u{0310}", "ṁ", "\u{0310}", "\u{0901}", "\u{0902}"] { w = w.replacingOccurrences(of: mark, with: "") }
            // Schwa deletion: a plain final "a" after a consonant is the inherent vowel, not a written one ("ā").
            if w.count > 2, w.hasSuffix("a"), let prev = w.dropLast().last, prev.isLetter, !"aeiouāīūēōṛ".contains(prev) {
                w.removeLast()
            }
            return w
        }
        let joined = words.joined(separator: " ")
        return joined.applyingTransform(.stripDiacritics, reverse: false) ?? joined
    }

    /// `text` romanised, plus English glosses of the Hindi words it contains (used for search).
    public static func expand(_ text: String) -> String {
        let roman = romanize(text)
        let words = roman.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        var glosses: [String] = []
        for w in words {
            if let g = glossary[w] ?? glossary[squash(w)], !glosses.contains(g) { glosses.append(g) }
        }
        let base = roman == text ? text : text + " " + roman
        return glosses.isEmpty ? base : base + " " + glosses.joined(separator: " ")
    }

    /// Text for the sentence embedder: romanised and glossed, without the original Devanagari.
    public static func forEmbedding(_ text: String) -> String {
        let roman = romanize(text)
        let words = roman.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let glosses = words.compactMap { glossary[$0] ?? glossary[squash($0)] }
        // Glosses first: the English words carry the meaning for an English model.
        return glosses.isEmpty ? roman : (glosses.joined(separator: " ") + ". " + roman)
    }

    static func squash(_ s: String) -> String {
        var out = ""
        for ch in s where ch != out.last { out.append(ch) }
        return out
    }
}

// MARK: - Apple on-device embedder

/// On-device sentence embeddings from Apple's NaturalLanguage framework. No network, no extra download for the
/// default model.
///
/// - Primary: `NLEmbedding.sentenceEmbedding(for: .english)` (512-d, ~25 MB resident, ~10 ms per sentence).
///   Measured on this Mac it separates related from unrelated memories far better than mean-pooled
///   `NLContextualEmbedding` vectors, which sit at 0.75–0.9 cosine for every pair.
/// - Fallback: `NLContextualEmbedding` (Latin script; Devanagari text is romanised first so everything shares one
///   space), mean-pooled, used only when the sentence model is missing. Its assets are requested if absent.
///
/// The model loads lazily on first use and is released after `idleUnload` without use.
public final class AppleEmbedder: Embedder, @unchecked Sendable {
    // @unchecked: every mutable piece is behind `lock`; NaturalLanguage objects are only used while it is held.
    public enum Backend: String, Sendable { case sentence, contextual }

    public let modelID: String
    public let backend: Backend
    private let idleUnload: Duration
    private let lock = NSLock()
    private var sentence: NLEmbedding?
    private var contextual: NLContextualEmbedding?
    private var lastUse = ContinuousClock.now
    private var unloadScheduled = false

    /// nil when no on-device model is available on this Mac.
    public static func make(idleUnload: Duration = .seconds(300)) -> AppleEmbedder? {
        // Checking the revision doesn't load the model (launch stays fast).
        let revision = NLEmbedding.currentSentenceEmbeddingRevision(for: .english)
        if revision > 0 {
            return AppleEmbedder(backend: .sentence, modelID: "apple-nl-sentence-en-\(revision)", idleUnload: idleUnload)
        }
        if let ctx = NLContextualEmbedding(script: .latin) {
            if !ctx.hasAvailableAssets { ctx.requestAssets { _, _ in } }
            return AppleEmbedder(backend: .contextual, modelID: "apple-nl-contextual-latn-1", idleUnload: idleUnload)
        }
        return nil
    }

    init(backend: Backend, modelID: String, idleUnload: Duration) {
        self.backend = backend
        self.modelID = modelID
        self.idleUnload = idleUnload
    }

    public func isReady() async -> Bool {
        lock.withLock { sentence != nil || contextual != nil }
    }

    public func warmUp() async {
        _ = try? lock.withLock { try loadLocked() }
        scheduleUnload()
    }

    public func relevance(cosine: Double) -> Double {
        switch backend {
        case .sentence: return min(1, max(0, (cosine - 0.40) / 0.35))
        case .contextual: return min(1, max(0, (cosine - 0.82) / 0.12))
        }
    }

    public func embed(_ texts: [String]) async throws -> [[Float]] {
        let out = try lock.withLock { () throws -> [[Float]] in
            try loadLocked()
            lastUse = .now
            return try texts.map { try vectorLocked($0) }
        }
        scheduleUnload()
        return out
    }

    // MARK: private (call with `lock` held)

    private func loadLocked() throws {
        switch backend {
        case .sentence:
            if sentence == nil { sentence = NLEmbedding.sentenceEmbedding(for: .english) }
            guard sentence != nil else { throw OmiError(.internalError, underlying: "sentence embedding unavailable") }
        case .contextual:
            if contextual == nil {
                guard let model = NLContextualEmbedding(script: .latin), model.hasAvailableAssets else {
                    throw OmiError(.internalError, underlying: "contextual embedding assets unavailable")
                }
                try model.load()
                contextual = model
            }
        }
    }

    private func vectorLocked(_ raw: String) throws -> [Float] {
        let text = HindiGloss.romanize(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        let dim = backend == .sentence ? (sentence?.dimension ?? 512) : (contextual?.dimension ?? 512)
        guard !text.isEmpty else { return [Float](repeating: 0, count: dim) }
        switch backend {
        case .sentence:
            guard let v = sentence?.vector(for: String(text.prefix(1_000))) else { return [Float](repeating: 0, count: dim) }
            return VectorIndex.normalize(v.map(Float.init))
        case .contextual:
            guard let model = contextual else { return [Float](repeating: 0, count: dim) }
            let result = try model.embeddingResult(for: String(text.prefix(1_000)), language: nil)
            var sum = [Double](repeating: 0, count: model.dimension)
            var n = 0
            result.enumerateTokenVectors(in: result.string.startIndex..<result.string.endIndex) { v, _ in
                for i in 0..<min(v.count, sum.count) { sum[i] += v[i] }
                n += 1
                return true
            }
            return VectorIndex.normalize(sum.map { Float($0 / Double(max(n, 1))) })
        }
    }

    private func scheduleUnload() {
        let schedule = lock.withLock { () -> Bool in
            if unloadScheduled { return false }
            unloadScheduled = true
            return true
        }
        guard schedule else { return }
        let idle = idleUnload
        Task.detached(priority: .background) { [weak self] in
            while true {
                try? await Task.sleep(for: idle)
                guard let self else { return }
                let done = self.lock.withLock { () -> Bool in
                    guard ContinuousClock.now - self.lastUse >= idle else { return false }
                    self.sentence = nil
                    self.contextual?.unload()
                    self.contextual = nil
                    self.unloadScheduled = false
                    return true
                }
                if done { return }
            }
        }
    }
}

// MARK: - Indexer

/// Keeps fact and episode vectors in the database and in memory. `start()` loads stored vectors and embeds what is
/// missing (existing memories, at utility priority, in small batches); `noteWrite()` embeds new rows after writes.
public actor MemoryIndexer {
    public nonisolated let embedder: any Embedder
    public nonisolated let facts = VectorIndex()
    public nonisolated let episodes = VectorIndex()
    private let store: MemoryStore
    private let batch: Int
    private let pause: Duration
    private var loaded = false
    private var running = false
    private var pending = false

    public init(store: MemoryStore, embedder: any Embedder, batch: Int = 16, pause: Duration = .milliseconds(150)) {
        self.store = store
        self.embedder = embedder
        self.batch = batch
        self.pause = pause
    }

    /// Loads stored vectors, then embeds every fact and episode that has none (launch backfill).
    public func start() async {
        await load()
        await catchUp()
    }

    /// Something was written: embed it soon, in the background.
    public nonisolated func noteWrite() {
        Task.detached(priority: .utility) { await self.catchUp() }
    }

    /// Embeds rows that have no vector yet and drops retired facts from the index. Returns how many were embedded.
    @discardableResult
    public func catchUp() async -> Int {
        if running { pending = true; return 0 }
        running = true
        defer { running = false }
        if !loaded { await load() }
        var total = 0
        repeat {
            pending = false
            total += await embedMissing()
            await pruneRetired()
        } while pending
        if total > 0 { Log.event(.memory, "memory_vectors_written", ["count": .count(total)]) }
        return total
    }

    private func load() async {
        guard !loaded else { return }
        loaded = true
        let model = embedder.modelID
        if let stored = try? await store.loadVectors(kind: "fact", model: model) { facts.replaceAll(stored) }
        if let stored = try? await store.loadVectors(kind: "episode", model: model) { episodes.replaceAll(stored) }
        await pruneRetired()
    }

    private func embedMissing() async -> Int {
        let model = embedder.modelID
        var written = 0
        while true {
            let factRows = (try? await store.factsMissingVectors(model: model, limit: batch)) ?? []
            let episodeRows = (try? await store.episodesMissingVectors(model: model, limit: batch)) ?? []
            if factRows.isEmpty && episodeRows.isEmpty { break }
            do {
                if !factRows.isEmpty {
                    let vectors = try await embedder.embed(factRows.map(\.1))
                    for (row, v) in zip(factRows, vectors) {
                        try await store.saveVector(kind: "fact", ownerID: String(row.0), model: model, vector: v)
                        facts.upsert(String(row.0), v)
                    }
                    written += factRows.count
                }
                if !episodeRows.isEmpty {
                    let vectors = try await embedder.embed(episodeRows.map(\.1))
                    for (row, v) in zip(episodeRows, vectors) {
                        try await store.saveVector(kind: "episode", ownerID: row.0, model: model, vector: v)
                        episodes.upsert(row.0, v)
                    }
                    written += episodeRows.count
                }
            } catch {
                Log.error(.memory, OmiError.wrap(error), context: "memory_embedding_failed")
                break
            }
            if Task.isCancelled { break }
            try? await Task.sleep(for: pause)   // stay gentle on an 8 GB Mac
        }
        return written
    }

    private func pruneRetired() async {
        let ids = facts.ids
        var start = 0
        while start < ids.count {
            let chunk = Array(ids[start..<min(ids.count, start + 500)])
            start += 500
            guard let retired = try? await store.retiredFactIDs(among: chunk) else { return }
            for id in retired { facts.remove(id) }
        }
    }
}
