import Foundation

/// Whole-word "say it like this" replacements (Step 10.4): abbreviations, brand names and contact-name
/// pronunciations learned from the owner. The app can load `Lexicons/pronunciations.json` on top of the
/// built-in table: either `{"IIITD": "triple I T D"}` or `[{"written": …, "spoken": …, "caseSensitive": …}]`.
public struct PronunciationLexicon: Sendable, Equatable {
    public struct Entry: Sendable, Equatable, Codable {
        public var written: String
        public var spoken: String
        /// Acronyms ("ET") match only in that case; words ("nument") in any case.
        public var caseSensitive: Bool

        public init(written: String, spoken: String, caseSensitive: Bool? = nil) {
            self.written = written
            self.spoken = spoken
            self.caseSensitive = caseSensitive ?? Self.looksLikeAcronym(written)
        }

        /// Two or more capitals and no lowercase letter ("ET", "IIITD", "OK").
        public static func looksLikeAcronym(_ text: String) -> Bool {
            let letters = text.filter(\.isLetter)
            return letters.count >= 2 && letters.allSatisfy(\.isUppercase)
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let written = try c.decode(String.self, forKey: .written)
            let spoken = try c.decode(String.self, forKey: .spoken)
            let cs = try c.decodeIfPresent(Bool.self, forKey: .caseSensitive)
            self.init(written: written, spoken: spoken, caseSensitive: cs)
        }
    }

    public private(set) var entries: [Entry]
    private var compiled: Compiled

    public init(entries: [Entry]) {
        // Later entries override earlier ones with the same spelling.
        var seen: [String: Int] = [:]
        var unique: [Entry] = []
        for entry in entries where !entry.written.isEmpty {
            let key = entry.caseSensitive ? entry.written : entry.written.lowercased()
            if let index = seen[key] {
                unique[index] = entry
            } else {
                seen[key] = unique.count
                unique.append(entry)
            }
        }
        self.entries = unique
        self.compiled = Compiled(unique)
    }

    /// Parses `pronunciations.json` (dictionary or entry array).
    public init(json data: Data, base: PronunciationLexicon = .builtIn) throws {
        let decoder = JSONDecoder()
        if let map = try? decoder.decode([String: String].self, from: data) {
            let added = map.sorted { $0.key < $1.key }.map { Entry(written: $0.key, spoken: $0.value) }
            self.init(entries: base.entries + added)
        } else {
            let added = try decoder.decode([Entry].self, from: data)
            self.init(entries: base.entries + added)
        }
    }

    /// Adds or replaces one pronunciation ("say it like …").
    public mutating func set(_ written: String, spokenAs spoken: String, caseSensitive: Bool? = nil) {
        self = PronunciationLexicon(entries: entries + [Entry(written: written, spoken: spoken, caseSensitive: caseSensitive)])
    }

    public func merging(_ other: PronunciationLexicon) -> PronunciationLexicon {
        PronunciationLexicon(entries: entries + other.entries)
    }

    /// Replaces every whole-word occurrence.
    public func apply(_ text: String) -> String {
        var out = text
        if let regex = compiled.sensitive {
            out = Pattern(regex).replacing(in: out) { m in compiled.sensitiveMap[m.text] }
        }
        if let regex = compiled.insensitive {
            out = Pattern(regex).replacing(in: out) { m in compiled.insensitiveMap[m.text.lowercased()] }
        }
        return out
    }

    public static func == (lhs: PronunciationLexicon, rhs: PronunciationLexicon) -> Bool {
        lhs.entries == rhs.entries
    }

    /// Built-in table. Owner-specific names come from the JSON file and learned aliases.
    public static let builtIn = PronunciationLexicon(entries: [
        Entry(written: "IIITD", spoken: "triple I T D"),
        Entry(written: "IIIT-D", spoken: "triple I T D"),
        Entry(written: "IIIT", spoken: "triple I T"),
        Entry(written: "IIT", spoken: "I I T"),
        Entry(written: "ET", spoken: "E T"),
        Entry(written: "nument", spoken: "new-ment"),
        Entry(written: "AI", spoken: "A I"),
        Entry(written: "API", spoken: "A P I"),
        Entry(written: "APIs", spoken: "A P Is", caseSensitive: true),
        Entry(written: "UPI", spoken: "U P I"),
        Entry(written: "OTP", spoken: "O T P"),
        Entry(written: "PDF", spoken: "P D F"),
        Entry(written: "URL", spoken: "U R L"),
        Entry(written: "PR", spoken: "P R"),
        Entry(written: "PRs", spoken: "P Rs", caseSensitive: true),
        Entry(written: "CEO", spoken: "C E O"),
        Entry(written: "HR", spoken: "H R"),
        Entry(written: "ETA", spoken: "E T A"),
        Entry(written: "FAQ", spoken: "F A Q"),
        Entry(written: "LLM", spoken: "L L M"),
        Entry(written: "UI", spoken: "U I"),
        Entry(written: "CLI", spoken: "C L I"),
        Entry(written: "IST", spoken: "I S T"),
        Entry(written: "OK", spoken: "okay"),
        Entry(written: "JSON", spoken: "jason"),
        Entry(written: "SQL", spoken: "sequel"),
        Entry(written: "npm", spoken: "N P M"),
        Entry(written: "macOS", spoken: "mac O S"),
        Entry(written: "iOS", spoken: "i O S", caseSensitive: true),
        Entry(written: "Gmail", spoken: "G mail"),
        Entry(written: "GitHub", spoken: "git hub"),
        Entry(written: "vs", spoken: "versus"),
        Entry(written: "vs.", spoken: "versus"),
        Entry(written: "e.g.", spoken: "for example"),
        Entry(written: "i.e.", spoken: "that is"),
        Entry(written: "etc.", spoken: "et cetera"),
        Entry(written: "Dr.", spoken: "Doctor"),
        Entry(written: "Mr.", spoken: "Mister"),
        Entry(written: "Mrs.", spoken: "Missus"),
        Entry(written: "approx.", spoken: "about"),
        Entry(written: "w/", spoken: "with"),
    ])

    /// Two alternation regexes compiled once per lexicon value.
    private final class Compiled: @unchecked Sendable {
        // @unchecked: immutable after init; NSRegularExpression is thread-safe.
        let sensitive: NSRegularExpression?
        let insensitive: NSRegularExpression?
        let sensitiveMap: [String: String]
        let insensitiveMap: [String: String]

        init(_ entries: [Entry]) {
            var sMap: [String: String] = [:]
            var iMap: [String: String] = [:]
            for e in entries {
                if e.caseSensitive { sMap[e.written] = e.spoken } else { iMap[e.written.lowercased()] = e.spoken }
            }
            sensitiveMap = sMap
            insensitiveMap = iMap
            sensitive = Self.regex(Array(sMap.keys), caseInsensitive: false)
            insensitive = Self.regex(entries.filter { !$0.caseSensitive }.map(\.written), caseInsensitive: true)
        }

        static func regex(_ words: [String], caseInsensitive: Bool) -> NSRegularExpression? {
            guard !words.isEmpty else { return nil }
            // Longest first so "IIITD" wins over "IIIT".
            let alternation = words.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:))
                .joined(separator: "|")
            let pattern = "(?<![\\p{L}\\p{N}])(?:\(alternation))(?![\\p{L}\\p{N}])"
            return try? NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
        }
    }
}

// MARK: - Regex helper

/// A compiled regex with closure-based replacement. Invalid patterns never match (no force unwraps).
struct Pattern: @unchecked Sendable {
    // @unchecked: NSRegularExpression is immutable and thread-safe.
    let regex: NSRegularExpression?

    init(_ pattern: String, caseInsensitive: Bool = false) {
        regex = try? NSRegularExpression(pattern: pattern, options: caseInsensitive ? [.caseInsensitive] : [])
    }

    init(_ regex: NSRegularExpression) {
        self.regex = regex
    }

    struct Match {
        let result: NSTextCheckingResult
        let source: NSString
        var text: String { source.substring(with: result.range) }
        func group(_ i: Int) -> String? {
            guard i < result.numberOfRanges else { return nil }
            let r = result.range(at: i)
            return r.location == NSNotFound ? nil : source.substring(with: r)
        }
        /// Text just before the match (up to `count` UTF-16 units).
        func before(_ count: Int) -> String {
            let start = max(0, result.range.location - count)
            return source.substring(with: NSRange(location: start, length: result.range.location - start))
        }
    }

    func matches(_ text: String) -> Bool {
        guard let regex else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    /// Replaces each match with `transform(match)`; nil keeps the original text.
    func replacing(in text: String, _ transform: (Match) -> String?) -> String {
        guard let regex else { return text }
        let ns = text as NSString
        let results = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !results.isEmpty else { return text }
        var out = ""
        var last = 0
        for r in results {
            out += ns.substring(with: NSRange(location: last, length: r.range.location - last))
            let match = Match(result: r, source: ns)
            out += transform(match) ?? match.text
            last = r.range.location + r.range.length
        }
        out += ns.substring(from: last)
        return out
    }
}
