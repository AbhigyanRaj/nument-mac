import Foundation
import Synchronization

/// Small text helpers (OmiPrivacy does not depend on OmiResolve, so it carries its own name key).
enum PrivacyText {
    private static let toLatin = StringTransform("Any-Latin; Latin-ASCII")

    /// Lowercase ASCII key with Indian-English spelling folded and repeated letters collapsed:
    /// "Sukkuuu" → "suku", "राहुल" → "rahul", "Sharma"/"शर्मा" → "sarma".
    static func nameKey(_ s: String) -> String {
        var words: [String] = []
        for word in s.split(whereSeparator: \.isWhitespace) {
            let latin = transliterate(String(word))
            var out: [UInt8] = []
            for c in latin.lowercased().utf8 {
                let keep = (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39)
                if keep { out.append(c) }
            }
            let folded = fold(out)
            if !folded.isEmpty { words.append(String(decoding: folded, as: UTF8.self)) }
        }
        return words.joined(separator: " ")
    }

    private static func transliterate(_ word: String) -> String {
        guard !word.utf8.allSatisfy({ $0 < 0x80 }) else { return word }
        var cleaned = String.UnicodeScalarView()
        for u in word.unicodeScalars where u.value != 0x0901 { cleaned.append(u) }
        let src = String(cleaned)
        var latin = src.applyingTransform(toLatin, reverse: false) ?? src
        // Schwa deletion for Devanagari words ending in a consonant ("राहुल" → "rahul", not "rahula").
        if let last = src.unicodeScalars.last(where: { (0x0900...0x097F).contains($0.value) }),
           (0x0915...0x0939).contains(last.value) || (0x0958...0x095F).contains(last.value) || last.value == 0x093C,
           latin.hasSuffix("a"), latin.count > 2 {
            latin.removeLast()
        }
        return latin
    }

    /// sh→s, ph→f, w→v, z→j, aa→a, ee→i, oo→u, then repeated letters collapsed.
    private static func fold(_ b: [UInt8]) -> [UInt8] {
        var tmp: [UInt8] = []
        var i = 0
        while i < b.count {
            let c = b[i], n: UInt8 = i + 1 < b.count ? b[i + 1] : 0
            if n == UInt8(ascii: "h") && (c == UInt8(ascii: "s") || c == UInt8(ascii: "p")) {
                tmp.append(c == UInt8(ascii: "p") ? UInt8(ascii: "f") : c); i += 2; continue
            }
            if c == UInt8(ascii: "e") && n == UInt8(ascii: "e") { tmp.append(UInt8(ascii: "i")); i += 2; continue }
            if c == UInt8(ascii: "o") && n == UInt8(ascii: "o") { tmp.append(UInt8(ascii: "u")); i += 2; continue }
            switch c {
            case UInt8(ascii: "w"): tmp.append(UInt8(ascii: "v"))
            case UInt8(ascii: "z"): tmp.append(UInt8(ascii: "j"))
            default: tmp.append(c)
            }
            i += 1
        }
        var out: [UInt8] = []
        for c in tmp where c != out.last { out.append(c) }
        return out
    }
}

/// A person (or other entity) Omi knows, from the resolver's contact index (Step 12.2 detector 1).
public struct KnownEntity: Sendable, Hashable {
    /// The resolver's contact/entity ID; tool arguments map tokens back to this.
    public var id: String
    public var kind: MaskKind
    /// Display name, nicknames, aliases ("Sukkuuu 🐣", "Sukku").
    public var names: [String]
    public var phones: [String]
    public var emails: [String]

    public init(id: String, kind: MaskKind = .person, names: [String], phones: [String] = [], emails: [String] = []) {
        self.id = id
        self.kind = kind
        self.names = names
        self.phones = phones
        self.emails = emails
    }
}

/// The real value behind a token.
public struct MaskedValue: Sendable, Hashable {
    public let token: String
    public let kind: MaskKind
    /// Text exactly as it appeared the first time (used for display and speech).
    public let value: String
    /// Contact/entity ID when the value came from a known entity.
    public let entityID: String?
}

/// Session-wide token table: the same real value maps to the same token for the whole session (Step 12.2).
/// Thread-safe; share one per conversation session.
public final class MaskSession: Sendable {
    private struct State {
        var byKey: [String: String] = [:]          // "PERSON|entity:rahul.m" → "⟨PERSON_1⟩"
        var byToken: [String: MaskedValue] = [:]
        var counters: [MaskKind: Int] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    func token(kind: MaskKind, canonical: String, surface: String, entityID: String?) -> String {
        if kind == .secret { return MaskToken.secret }
        let key = kind.rawValue + "|" + (entityID.map { "entity:" + $0 } ?? canonical)
        return state.withLock { s in
            if let t = s.byKey[key] { return t }
            let n = (s.counters[kind] ?? 0) + 1
            s.counters[kind] = n
            let t = MaskToken.make(kind, n)
            s.byKey[key] = t
            s.byToken[t] = MaskedValue(token: t, kind: kind, value: surface, entityID: entityID)
            return t
        }
    }

    /// The real value for a token, or nil (unknown tokens and `⟨SECRET⟩`).
    public func value(for token: String) -> MaskedValue? {
        state.withLock { $0.byToken[token] }
    }

    /// All tokens issued so far.
    public var allValues: [MaskedValue] {
        state.withLock { Array($0.byToken.values) }
    }

    /// Replaces every known token with its real value. Unknown tokens and `⟨SECRET⟩` stay as they are.
    public func unmask(_ text: String) -> String {
        guard text.contains(MaskToken.open) else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            guard let open = text[i...].firstIndex(of: MaskToken.open) else {
                out += text[i...]
                break
            }
            out += text[i..<open]
            if let close = text[open...].firstIndex(of: MaskToken.close),
               text.distance(from: open, to: close) <= StreamingUnmasker.maxTokenLength {
                let tok = text[open...close]
                out += value(for: String(tok))?.value ?? String(tok)
                i = text.index(after: close)
            } else {
                out.append(MaskToken.open)
                i = text.index(after: open)
            }
        }
        return out
    }

    /// A streaming unmasker for model output deltas.
    public func streamingUnmasker() -> StreamingUnmasker { StreamingUnmasker(session: self) }
}

/// The result of masking one outbound text.
public struct MaskResult: Sendable {
    public let text: String
    /// Occurrences masked, per kind (for the outbound audit).
    public let counts: [MaskKind: Int]
    public let secretKinds: [SecretKind: Int]
    public let dataClass: DataClass
    /// True when the whole text was withheld (C3 without consent, C4).
    public let withheld: Bool

    public var totalMasked: Int { counts.values.reduce(0, +) }
}

/// Options for the masker.
public struct MaskerOptions: Sendable {
    /// The owner's own first name is never masked (Omi greets and addresses the owner).
    public var ownerFirstName: String?
    /// Per-term "don't mask" list (song titles, common words that look like names).
    public var doNotMask: Set<String>
    /// Run NLTagger for unknown names (C2/C3 only).
    public var useNameTagger: Bool

    public init(ownerFirstName: String? = nil, doNotMask: Set<String> = [], useNameTagger: Bool = true) {
        self.ownerFirstName = ownerFirstName
        self.doNotMask = doNotMask
        self.useNameTagger = useNameTagger
    }
}

/// Masks personal data and secrets in outbound text (Step 12.2).
public struct Masker: Sendable {
    public static let sensitiveWithheld = "[sensitive details not sent]"

    public let session: MaskSession
    public let options: MaskerOptions
    private let nameIndex: [String: Set<String>]        // name key (1–3 words) → entity IDs
    private let entityKinds: [String: MaskKind]
    private let phoneIndex: [String: String]            // last-10-digits → entity ID
    private let emailIndex: [String: String]
    private let maxNameWords: Int
    private let skipKeys: Set<String>

    /// Words that are never names on their own, even if part of a contact name ("Rahul (Office)", "Papa ji").
    static let notNameWords: Set<String> = [
        "ji", "sir", "madam", "office", "work", "college", "home", "didi", "bhai", "bhaiya", "uncle", "aunty", "the",
        "and", "mr", "mrs", "dr", "new", "old", "my", "ka", "ki", "ko", "se", "wala", "wali",
    ]

    public init(entities: [KnownEntity], session: MaskSession = MaskSession(), options: MaskerOptions = .init()) {
        self.session = session
        self.options = options
        var skip = Set(options.doNotMask.map(PrivacyText.nameKey))
        if let owner = options.ownerFirstName { skip.insert(PrivacyText.nameKey(owner)) }
        self.skipKeys = skip

        var names: [String: Set<String>] = [:]
        var kinds: [String: MaskKind] = [:]
        var phones: [String: String] = [:]
        var emails: [String: String] = [:]
        var maxWords = 1
        for e in entities {
            kinds[e.id] = e.kind
            for n in e.names {
                let key = PrivacyText.nameKey(n)
                guard !key.isEmpty, !skip.contains(key) else { continue }
                names[key, default: []].insert(e.id)
                let words = key.split(separator: " ").map(String.init)
                maxWords = max(maxWords, min(3, words.count))
                // Single words of a longer name ("Rahul" of "Rahul Mehta") also count.
                if words.count > 1 {
                    for w in words where w.count >= 3 && !Self.notNameWords.contains(w) && !skip.contains(w) {
                        names[w, default: []].insert(e.id)
                    }
                }
            }
            for p in e.phones { phones[Detectors.phoneKey(Substring(p))] = e.id }
            for m in e.emails { emails[m.lowercased()] = e.id }
        }
        self.nameIndex = names
        self.entityKinds = kinds
        self.phoneIndex = phones
        self.emailIndex = emails
        self.maxNameWords = maxWords
    }

    /// Masks `text` according to its data class (policy table, Step 12.2).
    /// - Parameter sensitiveAllowed: the owner explicitly asked for this C3 content in this turn.
    public func mask(_ text: String, dataClass: DataClass, sensitiveAllowed: Bool = false) -> MaskResult {
        switch dataClass {
        case .c4:
            return MaskResult(text: MaskToken.secret, counts: [.secret: 1], secretKinds: [:], dataClass: .c4, withheld: true)
        case .c3 where !sensitiveAllowed:
            return MaskResult(text: Self.sensitiveWithheld, counts: [:], secretKinds: [:], dataClass: .c3, withheld: true)
        default:
            break
        }
        var detections = Detectors.secrets(in: text)
        if dataClass.masksPersonalData {
            detections += knownEntities(in: text)
            detections += Detectors.emails(in: text).map(bindEmail)
            detections += Detectors.phonesAndLinksAndAddresses(in: text).map(bindPhone)
            detections += Detectors.amounts(in: text)
            if options.useNameTagger {
                detections += Detectors.taggedNames(in: text) { s in
                    let k = PrivacyText.nameKey(s)
                    return skipKeys.contains(k) || k.split(separator: " ").allSatisfy { skipKeys.contains(String($0)) }
                }
            }
        }
        return apply(detections, to: text, dataClass: dataClass)
    }

    // MARK: - Known entities

    private func knownEntities(in text: String) -> [Detection] {
        guard !nameIndex.isEmpty else { return [] }
        // Words (letters, marks, digits) with their ranges.
        var words: [(range: Range<String.Index>, key: String)] = []
        var start: String.Index?
        var i = text.startIndex
        while i <= text.endIndex {
            let isWord = i < text.endIndex && text[i].unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
                && text[i] != MaskToken.open && text[i] != MaskToken.close
            if isWord {
                if start == nil { start = i }
            } else if let s = start {
                let r = s..<i
                words.append((r, PrivacyText.nameKey(String(text[r]))))
                start = nil
            }
            if i == text.endIndex { break }
            i = text.index(after: i)
        }
        var out: [Detection] = []
        var w = 0
        while w < words.count {
            var matched = false
            // Longest n-gram first ("Rahul Mehta" before "Rahul"); words must be separated by spaces only.
            for n in stride(from: min(maxNameWords, words.count - w), through: 1, by: -1) {
                let slice = words[w..<(w + n)]
                if n > 1 {
                    var contiguous = true
                    for k in (w + 1)..<(w + n) {
                        let gap = text[words[k - 1].range.upperBound..<words[k].range.lowerBound]
                        if !gap.allSatisfy({ $0 == " " }) { contiguous = false; break }
                    }
                    if !contiguous { continue }
                }
                let key = slice.map(\.key).joined(separator: " ")
                guard let ids = nameIndex[key], !skipKeys.contains(key) else { continue }
                guard let first = slice.first, let last = slice.last else { continue }
                let r = first.range.lowerBound..<last.range.upperBound
                let entity = ids.count == 1 ? ids.first : nil
                let kind = entity.flatMap { entityKinds[$0] } ?? .person
                out.append(Detection(range: r, kind: kind, secretKind: nil, priority: Detectors.pKnown, entityID: entity,
                                     canonical: "name:" + key))
                w += n
                matched = true
                break
            }
            if !matched { w += 1 }
        }
        return out
    }

    private func bindPhone(_ d: Detection) -> Detection {
        guard d.kind == .phone, let id = phoneIndex[d.canonical] else { return d }
        return Detection(range: d.range, kind: .phone, secretKind: nil, priority: Detectors.pKnown, entityID: id,
                         canonical: d.canonical)
    }

    private func bindEmail(_ d: Detection) -> Detection {
        guard let id = emailIndex[d.canonical] else { return d }
        return Detection(range: d.range, kind: .email, secretKind: nil, priority: Detectors.pKnown, entityID: id,
                         canonical: d.canonical)
    }

    // MARK: - Apply

    private func apply(_ detections: [Detection], to text: String, dataClass: DataClass) -> MaskResult {
        // Resolve overlaps: higher priority first, then longer.
        let ordered = detections.sorted {
            if $0.priority != $1.priority { return $0.priority > $1.priority }
            return text.distance(from: $0.range.lowerBound, to: $0.range.upperBound)
                > text.distance(from: $1.range.lowerBound, to: $1.range.upperBound)
        }
        var accepted: [Detection] = []
        for d in ordered where !accepted.contains(where: { $0.range.overlaps(d.range) }) {
            accepted.append(d)
        }
        accepted.sort { $0.range.lowerBound < $1.range.lowerBound }

        var out = ""
        var counts: [MaskKind: Int] = [:]
        var secretKinds: [SecretKind: Int] = [:]
        var cursor = text.startIndex
        for d in accepted {
            out += text[cursor..<d.range.lowerBound]
            // A person's phone/email is still a phone/email token, but bound to the person's entity ID.
            let surface = String(text[d.range])
            out += session.token(kind: d.kind, canonical: d.canonical, surface: surface, entityID: d.entityID)
            counts[d.kind, default: 0] += 1
            if let sk = d.secretKind { secretKinds[sk, default: 0] += 1 }
            cursor = d.range.upperBound
        }
        out += text[cursor...]
        return MaskResult(text: out, counts: counts, secretKinds: secretKinds, dataClass: dataClass, withheld: false)
    }
}
