import Foundation

/// How Omi can reach a person; used for the "channel fits" bonus (Step 15.5).
public enum ContactChannel: String, Sendable, Codable, Hashable, CaseIterable {
    case whatsapp, email, phone, imessage
}

/// One person Omi knows about, merged across sources (Step 15.1). Persistence lives in OmiStore later.
public struct PersonCandidate: Sendable, Hashable, Identifiable, Codable {
    public var id: String
    /// Exactly as shown in WhatsApp / Contacts, emoji included ("Sukkuuu 🐣").
    public var displayName: String
    public var nicknames: [String]
    /// Roles from Google relations or memory facts ("Sukku is my sister").
    public var roles: Set<RelationshipRole>
    /// Labels, groups, company, context words ("office", "college", "gym", "Times Internet").
    public var labels: [String]
    public var channels: Set<ContactChannel>
    /// 0…1, derived from how often the owner talks to this person (rank-based).
    public var frequencyScore: Double
    /// 0…1, derived from the last interaction time.
    public var recencyScore: Double
    /// Disambiguating line for the choice UI ("WhatsApp, last chat yesterday").
    public var detail: String?
    /// Phone numbers and emails to call on (FaceTime), best first. nil when the source has none.
    public var handles: [String]?

    public init(
        id: String, displayName: String, nicknames: [String] = [], roles: Set<RelationshipRole> = [],
        labels: [String] = [], channels: Set<ContactChannel> = [], frequencyScore: Double = 0,
        recencyScore: Double = 0, detail: String? = nil, handles: [String]? = nil
    ) {
        self.handles = handles
        self.id = id
        self.displayName = displayName
        self.nicknames = nicknames
        self.roles = roles
        self.labels = labels
        self.channels = channels
        self.frequencyScore = frequencyScore
        self.recencyScore = recencyScore
        self.detail = detail
    }
}

/// Where people come from (WhatsApp list, Google Contacts, macOS Contacts, memory). Wired to OmiStore later.
public protocol ContactSource: Sendable {
    func people() async throws -> [PersonCandidate]
}

/// A fixed list of people (tests, previews, and until persistence is wired).
public struct InMemoryContactSource: ContactSource {
    public var all: [PersonCandidate]
    public init(_ people: [PersonCandidate]) { self.all = people }
    public func people() async throws -> [PersonCandidate] { all }
}

/// Where an alias came from.
public enum AliasSource: String, Sendable, Codable {
    /// The owner chose this person after a question, or corrected Omi ("No, I meant X").
    case learned
    /// Typed in Settings → Memory → Nicknames.
    case manual
}

/// "sukku → Sukkuuu 🐣": a normalized query that always means one entity.
public struct Alias: Sendable, Hashable, Codable {
    /// Normalized query (`NormalizedName.core`).
    public var key: String
    public var entityID: String
    public var source: AliasSource
    public var uses: Int

    public init(key: String, entityID: String, source: AliasSource, uses: Int = 0) {
        self.key = key
        self.entityID = entityID
        self.source = source
        self.uses = uses
    }

    /// The alias key for a spoken query ("Sukku ji" → "sukku").
    public static func key(for query: String) -> String {
        PersonQuery.parse(query).name.core
    }
}

/// Immutable lookup table of aliases used during one resolution.
public struct AliasSnapshot: Sendable {
    private var byKey: [String: Set<String>] = [:]
    private var bySquash: [String: Set<String>] = [:]

    public static let empty = AliasSnapshot()

    public init(_ aliases: [Alias] = []) {
        for a in aliases {
            byKey[a.key, default: []].insert(a.entityID)
            bySquash[NameNormalizer.squashRepeats(a.key), default: []].insert(a.entityID)
        }
    }

    /// Entity IDs whose alias matches the normalized query (exact, then squashed spelling).
    public func entities(for name: NormalizedName) -> Set<String> {
        if let ids = byKey[name.core] { return ids }
        return bySquash[name.squash] ?? []
    }
}

/// Persistence for learned/manual aliases (OmiStore implements this later).
public protocol AliasStore: Sendable {
    func all() async -> [Alias]
    /// Saves (or re-points) an alias for a normalized key.
    func save(_ alias: Alias) async
    /// Counts a confirmed use (feeds the frequency prior later).
    func recordUse(key: String, entityID: String) async
    func remove(key: String) async
}

public actor InMemoryAliasStore: AliasStore {
    private var aliases: [String: Alias] = [:]

    public init(_ initial: [Alias] = []) {
        for a in initial { aliases[a.key] = a }
    }

    public func all() async -> [Alias] { Array(aliases.values) }

    public func save(_ alias: Alias) async {
        var a = alias
        if let existing = aliases[alias.key], existing.entityID == alias.entityID { a.uses = existing.uses }
        aliases[alias.key] = a
    }

    public func recordUse(key: String, entityID: String) async {
        guard var a = aliases[key], a.entityID == entityID else { return }
        a.uses += 1
        aliases[key] = a
    }

    public func remove(key: String) async {
        aliases[key] = nil
    }
}

/// Context for one resolution (Step 15.5 priors and context bonus).
public struct ResolutionContext: Sendable {
    /// The channel the task needs (WhatsApp task → `.whatsapp`). Candidates that have it get +0.10.
    public var channel: ContactChannel?
    /// People already mentioned in this session (+0.05).
    public var mentionedInSession: Set<String>
    public var language: ReplyLanguage

    public init(channel: ContactChannel? = nil, mentionedInSession: Set<String> = [], language: ReplyLanguage = .en) {
        self.channel = channel
        self.mentionedInSession = mentionedInSession
        self.language = language
    }
}
