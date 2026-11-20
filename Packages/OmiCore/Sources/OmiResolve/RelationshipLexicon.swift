import Foundation

/// A relationship role ("MOTHER", "MAMA", "BOSS", …) from `Lexicons/relationships.json`.
public struct RelationshipRole: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue.uppercased() }
    public init(_ raw: String) { self.init(rawValue: raw) }
    public var description: String { rawValue }

    public static let mother = RelationshipRole("MOTHER")
    public static let father = RelationshipRole("FATHER")
    public static let sister = RelationshipRole("SISTER")
    public static let brother = RelationshipRole("BROTHER")
    public static let mama = RelationshipRole("MAMA")
    public static let wife = RelationshipRole("WIFE")
    public static let husband = RelationshipRole("HUSBAND")
    public static let boss = RelationshipRole("BOSS")
}

/// Maps relationship words (English + Hindi + regional) to roles (Step 15.4).
public struct RelationshipLexicon: Sendable {
    /// Exact word/phrase → roles (first role = sense used inside contact names).
    private let words: [String: [RelationshipRole]]
    /// Squashed spelling → roles, for "mummyyy", "mommmy" (exact words win).
    private let squashed: [String: [RelationshipRole]]
    /// Group role → member roles ("UNCLE" → CHACHA, MAMA, …).
    private let groups: [RelationshipRole: Set<RelationshipRole>]
    /// Possessives and size/age words dropped when matching ("meri choti didi" → "didi").
    public let modifiers: Set<String>
    /// Words that only give a contact a role when they are the whole name ("Anna Smith" is not a brother).
    private let wholeNameOnly: Set<String>

    private struct File: Decodable {
        let roles: [String: [String]]
        let groups: [String: [String]]?
        let ambiguous: [String: [String]]?
        let modifiers: [String]?
        let nameRolesNeedWholeName: [String]?
    }

    /// Loads the lexicon JSON (the app passes `Bundle.main` data; tests pass the repo file).
    public init(data: Data) throws {
        let file = try JSONDecoder().decode(File.self, from: data)
        var words: [String: [RelationshipRole]] = [:]
        for (role, list) in file.roles.sorted(by: { $0.key < $1.key }) {
            for w in list {
                let key = NameNormalizer.basicNormalize(w)
                guard !key.isEmpty else { continue }
                let r = RelationshipRole(role)
                if !(words[key]?.contains(r) ?? false) { words[key, default: []].append(r) }
            }
        }
        for (word, roles) in file.ambiguous ?? [:] {
            words[NameNormalizer.basicNormalize(word)] = roles.map(RelationshipRole.init(rawValue:))
        }
        var squashed: [String: [RelationshipRole]] = [:]
        for (w, roles) in words {
            let s = NameNormalizer.squashRepeats(w)
            if words[s] == nil, squashed[s] == nil { squashed[s] = roles }
        }
        var groups: [RelationshipRole: Set<RelationshipRole>] = [:]
        for (g, members) in file.groups ?? [:] {
            groups[RelationshipRole(g)] = Set(members.map(RelationshipRole.init(rawValue:)))
        }
        self.words = words
        self.squashed = squashed
        self.groups = groups
        self.modifiers = Set((file.modifiers ?? []).map { NameNormalizer.basicNormalize($0) })
        self.wholeNameOnly = Set((file.nameRolesNeedWholeName ?? []).map { NameNormalizer.basicNormalize($0) })
    }

    /// Roles for a whole phrase as spoken in a query ("maa", "meri choti didi", "bade papa", "mama").
    /// Returns an empty array when the phrase is not a relationship word.
    public func roles(forQuery phrase: String) -> [RelationshipRole] {
        let norm = NameNormalizer.basicNormalize(phrase)
        guard !norm.isEmpty else { return [] }
        if let r = lookup(norm) { return r }
        let tokens = norm.split(separator: " ").map(String.init)
        // "meri choti didi" → "didi"
        let noModifiers = tokens.filter { !modifiers.contains($0) }.joined(separator: " ")
        if !noModifiers.isEmpty, let r = lookup(noModifiers) { return r }
        // "papa ji", "mummy ji" → "papa", "mummy". With "ji", an ambiguous word takes its Hindi sense
        // ("mama ji" is the uncle, never "mom").
        let noJi = tokens.filter { $0 != "ji" && $0 != "jee" && !modifiers.contains($0) }.joined(separator: " ")
        if !noJi.isEmpty, let r = lookup(noJi), let first = r.first {
            return noJi == noModifiers ? r : [first]
        }
        return []
    }

    /// Relationship words that are also common given names ("anna", "veer").
    public func isAlsoAName(_ word: String) -> Bool { wholeNameOnly.contains(word) }

    /// Whether a phrase is a relationship word.
    public func isRelationshipWord(_ phrase: String) -> Bool { !roles(forQuery: phrase).isEmpty }

    /// Roles implied by a contact's own name ("Mom ❤️" → MOTHER, "Papa ji" → FATHER, "Mama Ji" → MAMA).
    /// `whole` is true when the relationship word is the entire name (strong evidence).
    public func roles(inName name: NormalizedName) -> [(role: RelationshipRole, whole: Bool)] {
        var result: [(RelationshipRole, Bool)] = []
        let all = name.displayNorm.split(separator: " ").map(String.init).filter { !modifiers.contains($0) }
        let withoutJi = all.filter { $0 != "ji" && $0 != "jee" }
        let phrase = withoutJi.joined(separator: " ")
        if let r = lookup(phrase), let first = r.first {
            // An ambiguous word inside a name takes its first sense ("Mama Ji" is the uncle).
            result.append((first, true))
            return result
        }
        guard withoutJi.count > 1 else { return result }
        for token in withoutJi where !wholeNameOnly.contains(token) {
            if let r = words[token], let first = r.first, !result.contains(where: { $0.0 == first }) {
                result.append((first, false))
            }
        }
        return result
    }

    /// Expands a group role ("UNCLE") to itself plus its members.
    public func expand(_ roles: [RelationshipRole]) -> Set<RelationshipRole> {
        var out = Set(roles)
        for r in roles { out.formUnion(groups[r] ?? []) }
        return out
    }

    private func lookup(_ key: String) -> [RelationshipRole]? {
        if let r = words[key] { return r }
        let sq = NameNormalizer.squashRepeats(key)
        return words[sq] ?? squashed[sq]
    }
}
