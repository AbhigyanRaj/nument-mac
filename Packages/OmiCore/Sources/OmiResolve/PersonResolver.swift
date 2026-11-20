import Foundation

/// A spoken person reference split into the name part and context words.
public struct PersonQuery: Sendable {
    /// The name part, normalized, with Hindi particles ("ko", "wala", "se") removed.
    public let name: NormalizedName
    /// Original text.
    public let original: String

    /// Words that carry no name information in a reference ("maa ko", "office wala Rahul", "my boss").
    public static let particles: Set<String> = [
        "ko", "se", "ka", "ki", "ke", "ne", "wala", "wali", "wale", "waala", "waali", "waale", "vala", "vali",
        "vale", "the", "to", "my", "meri", "mera", "mere", "apni", "apna", "apne", "hamari", "hamara", "hamare",
        "contact", "naam", "named", "called",
    ]

    public static func parse(_ text: String) -> PersonQuery {
        let display = NameNormalizer.basicNormalize(text)
        let tokens = display.split(separator: " ").map(String.init)
        let kept = tokens.filter { !particles.contains($0) }
        let nameText = (kept.isEmpty ? tokens : kept).joined(separator: " ")
        return PersonQuery(name: NameNormalizer.normalize(nameText), original: text)
    }
}

/// Context words that select a group of people ("office wala Rahul", "college ki Priya").
public enum ContextWords {
    public static let generic: Set<String> = [
        "office", "work", "college", "school", "gym", "home", "ghar", "colony", "society", "family",
        "client", "team", "hostel", "neighbour", "neighbor", "padosi", "iiitd", "university", "uni", "coaching",
    ]
}

/// Scores people against a spoken reference and decides pick / ask / not found (Step 15.5).
/// Build once per contact-list change (in-memory index); `resolve` is pure and fast (≤ 15 ms for 2,000).
public struct PersonResolver: Sendable {
    public let lexicon: RelationshipLexicon
    public let policy: DecisionPolicy
    private let entries: [Entry]
    private let labelVocabulary: Set<String>

    /// Double Metaphone keys packed into integers for fast comparison.
    struct PKey: Sendable, Equatable {
        let primary: UInt32
        let alternate: UInt32

        init(_ k: DoubleMetaphone.Keys) {
            primary = Self.pack(k.primary)
            alternate = Self.pack(k.alternate)
        }

        static func pack(_ s: String) -> UInt32 {
            var v: UInt32 = 0
            for c in s.utf8.prefix(4) { v = (v << 8) | UInt32(c) }
            return v
        }

        /// 0.85 primary match, 0.7 secondary match, else 0.
        func compare(_ b: PKey) -> Double {
            if primary == 0 || b.primary == 0 { return 0 }
            if primary == b.primary { return 0.85 }
            if primary == b.alternate || (alternate != 0 && (alternate == b.primary || alternate == b.alternate)) {
                return 0.7
            }
            return 0
        }
    }

    struct Variant: Sendable {
        let norm: NormalizedName
        let core: [UInt8]
        let squash: [UInt8]
        let folded: [UInt8]
        let foldedTokens: [String]
        let foldedTokenBytes: [[UInt8]]
        let foldedTokenSet: Set<String>
        let tokenKeys: [PKey]
        let fullKey: PKey
    }

    struct Entry: Sendable {
        let person: PersonCandidate
        let variants: [Variant]
        /// Role → strength (0.95 explicit or whole-name, 0.80 when the word is part of a longer name).
        let roles: [RelationshipRole: Double]
        /// Label + name tokens used by context words.
        let contextTokens: Set<String>
    }

    public init(people: [PersonCandidate], lexicon: RelationshipLexicon, policy: DecisionPolicy = .standard) {
        self.lexicon = lexicon
        self.policy = policy
        var vocabulary = ContextWords.generic
        var entries: [Entry] = []
        entries.reserveCapacity(people.count)
        for p in people {
            let names = [p.displayName] + p.nicknames
            var variants: [Variant] = []
            var roles: [RelationshipRole: Double] = [:]
            for r in p.roles { roles[r] = 0.95 }
            var context = Set<String>()
            for n in names {
                let norm = NameNormalizer.normalize(n)
                guard !norm.isEmpty else { continue }
                variants.append(Self.makeVariant(norm))
                context.formUnion(norm.displayNorm.split(separator: " ").map(String.init))
                for (role, whole) in lexicon.roles(inName: norm) {
                    roles[role] = max(roles[role] ?? 0, whole ? 0.95 : 0.80)
                }
            }
            for label in p.labels {
                let toks = NameNormalizer.basicNormalize(label).split(separator: " ").map(String.init)
                context.formUnion(toks)
                vocabulary.formUnion(toks)
            }
            entries.append(Entry(person: p, variants: variants, roles: roles, contextTokens: context))
        }
        self.entries = entries
        self.labelVocabulary = vocabulary
    }

    static let metaphone = DoubleMetaphone()

    static func makeVariant(_ norm: NormalizedName) -> Variant {
        Variant(
            norm: norm,
            core: Array(norm.core.utf8),
            squash: Array(norm.squash.utf8),
            folded: Array(norm.folded.utf8),
            foldedTokens: norm.foldedTokens,
            foldedTokenBytes: norm.foldedTokens.map { Array($0.utf8) },
            foldedTokenSet: Set(norm.foldedTokens),
            tokenKeys: norm.foldedTokens.map { PKey(metaphone.encode($0)) },
            fullKey: PKey(metaphone.encode(norm.foldedTokens.joined()))
        )
    }

    public var count: Int { entries.count }

    /// Resolves a spoken reference ("maa", "sukku", "office wala Rahul", "राहुल").
    public func resolve(
        _ query: String, context: ResolutionContext = .init(), aliases: AliasSnapshot = .empty
    ) -> Resolution<PersonCandidate> {
        let scored = rank(query, context: context, aliases: aliases)
        return policy.decide(scored, query: query, language: context.language, kind: .person) { $0.displayName }
    }

    /// All candidates with a non-trivial score, best first.
    public func rank(
        _ query: String, context: ResolutionContext = .init(), aliases: AliasSnapshot = .empty
    ) -> [Scored<PersonCandidate>] {
        let parsed = PersonQuery.parse(query)
        guard !parsed.name.isEmpty else { return [] }
        let full = parsed.name
        let aliasIDs = aliases.entities(for: full)
        let roleQuery = lexicon.expand(lexicon.roles(forQuery: full.displayNorm))

        // Split context words ("office") from the name ("rahul") when the query has both.
        var ctxTokens: [String] = []
        var nameTokens: [String] = []
        for t in full.tokens {
            if labelVocabulary.contains(t) && !lexicon.isRelationshipWord(t) { ctxTokens.append(t) } else { nameTokens.append(t) }
        }
        let useContext = !ctxTokens.isEmpty && !nameTokens.isEmpty
            && entries.contains { e in ctxTokens.allSatisfy { e.contextTokens.contains($0) } }
        let nameNorm = useContext ? NameNormalizer.normalize(nameTokens.joined(separator: " ")) : full
        let q = Self.makeVariant(nameNorm)
        let fullQ = useContext ? Self.makeVariant(full) : q

        // Per-candidate evidence used by the "exact name beats look-alikes" rule below.
        struct Evidence {
            var index: Int
            var exactWords = false    // full name equal, or every query word is a word of the name (folded)
            var strong = false        // alias or strong role
        }
        var out: [Scored<PersonCandidate>] = []
        var evidence: [Evidence] = []
        out.reserveCapacity(16)
        let queries = useContext ? [q, fullQ] : [q]
        let roleWordIsAlsoName = lexicon.isAlsoAName(full.core)
        for e in entries {
            var reason = MatchReason.none
            var base = 0.0
            var ev = Evidence(index: out.count)

            if !aliasIDs.isEmpty && aliasIDs.contains(e.person.id) {
                base = 1.0; reason = .alias; ev.strong = true
            }
            var roleScore = 0.0
            if !roleQuery.isEmpty {
                for (role, strength) in e.roles where roleQuery.contains(role) { roleScore = max(roleScore, strength) }
                if roleScore > base { base = roleScore; reason = .role }
                if roleScore >= 0.95 { ev.strong = true }
            }
            var exact = 0.0
            var bestText = 0.0
            var bestPhon = 0.0
            for v in e.variants {
                for cq in queries {
                    if v.core == cq.core {
                        exact = 1.0
                        ev.exactWords = true
                    } else if v.squash == cq.squash {
                        exact = max(exact, 0.9)
                    }
                    if !ev.exactWords && Self.allWordsPresent(cq, v) { ev.exactWords = true }
                    let t = Self.textScore(cq, v)
                    if t > bestText { bestText = t }
                    let p = Self.phoneticScore(cq, v)
                    if p > bestPhon { bestPhon = p }
                }
            }
            if exact > base { base = exact; reason = exact == 1 ? .exact : .squash }
            var blended = 0.6 * bestText + 0.4 * bestPhon
            // A relationship word ("bhabhi", "mamu") only sounds like other family names ("Papa ji", "Mom");
            // that is not evidence. Names that are also relationship words ("Anna") keep their text score.
            if !roleQuery.isEmpty && !roleWordIsAlsoName { blended = min(blended, roleScore > 0 ? roleScore : 0.45) }
            if blended > base { base = blended; reason = bestPhon > 0 ? .phonetic : .text }
            if base < 0.3 { continue }

            var prior = 0.10 * clamp(e.person.frequencyScore) + 0.05 * clamp(e.person.recencyScore)
            if !context.mentionedInSession.isEmpty && context.mentionedInSession.contains(e.person.id) { prior += 0.05 }
            var bonus = 0.0
            if let ch = context.channel, e.person.channels.contains(ch) { bonus += 0.10 }
            if useContext {
                // "office wala Rahul": people outside that context drop well below the one inside it.
                bonus += ctxTokens.allSatisfy { e.contextTokens.contains($0) } ? 0.10 : -0.25
            }
            let raw = base + prior + bonus
            out.append(Scored(candidate: e.person, score: min(1, max(0, raw)), base: base, reason: reason, raw: raw))
            evidence.append(ev)
        }
        // Exact words beat look-alikes: "aditi" → Aditi over Aditya, "aditya" → Aditya Kumar over Aditi.
        // Not when someone else also has those words ("rahul": two Rahuls), a strong role, or an alias.
        let exacts = evidence.filter(\.exactWords)
        if exacts.count == 1, let only = exacts.first,
           !evidence.contains(where: { $0.index != only.index && $0.strong }) {
            let s = out[only.index]
            out[only.index] = Scored(candidate: s.candidate, score: s.score, base: s.base, reason: .exact, decisive: true, raw: s.raw)
        }
        for ev in evidence where out[ev.index].reason == .alias {
            let s = out[ev.index]
            out[ev.index] = Scored(candidate: s.candidate, score: s.score, base: s.base, reason: .alias, decisive: true, raw: s.raw)
        }
        out.sort { $0.raw > $1.raw }
        return out
    }

    private func clamp(_ x: Double) -> Double { min(1, max(0, x)) }

    /// max(JaroWinkler(norm), JaroWinkler(folded), tokenSetRatio(folded tokens)).
    static func textScore(_ q: Variant, _ v: Variant) -> Double {
        var best = q.core.withUnsafeBufferPointer { a in v.core.withUnsafeBufferPointer { b in Similarity.jaroWinkler(a, b) } }
        if best >= 1 { return 1 }
        let jwFold = q.folded.withUnsafeBufferPointer { a in v.folded.withUnsafeBufferPointer { b in Similarity.jaroWinkler(a, b) } }
        best = max(best, jwFold)
        if best >= 1 { return 1 }
        // Token-set ratio, with a fast path for one-token queries (the common case).
        if q.foldedTokens.count == 1, let t = q.foldedTokens.first, !q.foldedTokenBytes.isEmpty {
            if v.foldedTokenBytes.contains(q.foldedTokenBytes[0]) { return 1 }
            if v.foldedTokens.count > 1 {
                // No shared token: ratio of the sorted strings; also compare the query with each name token.
                let tb = q.foldedTokenBytes[0]
                for tok in v.foldedTokenBytes {
                    let jw = Similarity.jaroWinkler(tb, tok)
                    // A near-identical first/last name counts almost like the token being present.
                    if jw >= 0.9 { best = max(best, jw * 0.97) }
                }
            }
            return best
        }
        let anyShared = q.foldedTokenBytes.contains { v.foldedTokenBytes.contains($0) }
        if anyShared {
            return max(best, Similarity.tokenSetRatio(q.foldedTokens, v.foldedTokens))
        }
        // No word in common: average best per-word similarity ("rahul mehtaa" vs "rahool mehta").
        var sum = 0.0
        for qt in q.foldedTokenBytes {
            var b = 0.0
            for vt in v.foldedTokenBytes { b = max(b, Similarity.jaroWinkler(qt, vt)) }
            sum += b
        }
        return max(best, 0.95 * sum / Double(max(1, q.foldedTokenBytes.count)))
    }

    /// Every (folded) query word is a word of the name.
    static func allWordsPresent(_ q: Variant, _ v: Variant) -> Bool {
        for t in q.foldedTokenBytes where !v.foldedTokenBytes.contains(t) { return false }
        return !q.foldedTokenBytes.isEmpty
    }

    /// 0.85 when primary Double Metaphone keys match, 0.7 when only a secondary key matches (Step 15.5).
    /// Every query word must match some name word ("rahul mehta" needs both).
    static func phoneticScore(_ q: Variant, _ v: Variant) -> Double {
        var tokenLevel = 1.0
        var counted = 0
        for qk in q.tokenKeys where qk.primary != 0 {
            var best = 0.0
            for vk in v.tokenKeys {
                let c = qk.compare(vk)
                if c > best { best = c }
            }
            if best < tokenLevel { tokenLevel = best }
            counted += 1
        }
        if counted == 0 { tokenLevel = 0 }
        return max(tokenLevel, q.fullKey.compare(v.fullKey))
    }
}

/// Keeps the in-memory index fresh and learns from the owner's choices (Steps 15.5, 15.7).
public actor PersonResolutionService {
    private let source: any ContactSource
    private let aliasStore: any AliasStore
    private let lexicon: RelationshipLexicon
    private let policy: DecisionPolicy
    private var resolver: PersonResolver?

    public init(source: any ContactSource, aliasStore: any AliasStore, lexicon: RelationshipLexicon,
                policy: DecisionPolicy = .standard) {
        self.source = source
        self.aliasStore = aliasStore
        self.lexicon = lexicon
        self.policy = policy
    }

    /// Rebuilds the index (call when contacts change).
    public func reload() async throws {
        let people = try await source.people()
        resolver = PersonResolver(people: people, lexicon: lexicon, policy: policy)
    }

    public func resolve(_ query: String, context: ResolutionContext = .init()) async throws -> Resolution<PersonCandidate> {
        if resolver == nil { try await reload() }
        guard let resolver else { return .notFound(message: Copy.notFound(query: query, kind: .person, language: context.language)) }
        let snapshot = AliasSnapshot(await aliasStore.all())
        let result = resolver.resolve(query, context: context, aliases: snapshot)
        if case .pick(let s) = result, s.reason == .alias {
            await aliasStore.recordUse(key: Alias.key(for: query), entityID: s.candidate.id)
        }
        return result
    }

    /// The owner picked a person after a question, or corrected Omi ("No, I meant X"):
    /// remember `query → person` so the next time there is no question.
    public func learn(query: String, personID: String, source: AliasSource = .learned) async {
        let key = Alias.key(for: query)
        guard !key.isEmpty else { return }
        await aliasStore.save(Alias(key: key, entityID: personID, source: source, uses: 1))
    }

    public func forget(query: String) async {
        await aliasStore.remove(key: Alias.key(for: query))
    }
}
