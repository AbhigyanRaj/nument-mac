import Foundation

/// A name or query in every form the resolvers compare (Step 15.2).
///
/// Example: "Sukkuuu 🐣" → `displayNorm = "sukkuuu"`, `squash = "suku"`, `folded = "suku"`, phonetic `SK`.
public struct NormalizedName: Sendable, Hashable {
    /// The text exactly as given.
    public let original: String
    /// Lowercase ASCII, emoji/symbols stripped, Devanagari transliterated. Honorifics kept.
    public let displayNorm: String
    /// `displayNorm` without honorifics ("papa ji" → "papa"). This is what matching uses.
    public let core: String
    /// `core` with repeated letters collapsed ("sukkuuu" → "suku").
    public let squash: String
    /// `core` with Indian-English spelling folding (aa→a, sh→s, w→v, …), used for fuzzy and phonetic keys.
    public let folded: String
    /// Tokens of `core`.
    public let tokens: [String]
    /// Tokens of `folded` (same count as `tokens`).
    public let foldedTokens: [String]
    /// Honorifics removed from the name ("ji", "sir", "bhaiya", …), remembered for display.
    public let honorifics: [String]

    public var isEmpty: Bool { core.isEmpty }
}

/// Normalization shared by every resolver (Step 15.2). Pure and thread-safe.
public enum NameNormalizer {
    /// Honorifics removed when matching ("Rahul ji" → "rahul"), only when something else remains.
    public static let honorifics: Set<String> = [
        "ji", "jee", "sir", "madam", "mam", "maam", "maamji", "bhaiya", "bhaiyya", "bhaiyaa", "bhaiyya",
        "didi", "sahab", "saab", "sahib", "saheb", "shri", "shree", "smt", "mr", "mrs", "ms", "dr",
    ]

    /// Normalizes a name or query.
    public static func normalize(_ text: String) -> NormalizedName {
        let display = basicNormalize(text)
        let allTokens = display.split(separator: " ").map(String.init)
        var kept: [String] = []
        var removed: [String] = []
        for token in allTokens {
            if honorifics.contains(token) { removed.append(token) } else { kept.append(token) }
        }
        if kept.isEmpty { kept = allTokens; removed = [] }
        let core = kept.joined(separator: " ")
        let foldedTokens = kept.map(fold)
        return NormalizedName(
            original: text,
            displayNorm: display,
            core: core,
            squash: squashRepeats(core),
            folded: foldedTokens.joined(separator: " "),
            tokens: kept,
            foldedTokens: foldedTokens,
            honorifics: removed
        )
    }

    /// Lowercase → transliterate (Devanagari and other scripts → Latin ASCII) → strip emoji/symbols → collapse spaces.
    public static func basicNormalize(_ text: String) -> String {
        let latin = toLatin(text)
        var out = String.UnicodeScalarView()
        var lastWasSpace = true
        for scalar in latin.unicodeScalars {
            let v = scalar.value
            if (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) {
                out.append(scalar)
                lastWasSpace = false
            } else if v >= 0x41 && v <= 0x5A, let lower = Unicode.Scalar(v + 32) {
                out.append(lower)
                lastWasSpace = false
            } else if v == 0x27 || v == 0x2019 {
                continue // apostrophes join ("mam'mi" → "mammi")
            } else if !lastWasSpace {
                out.append(" ")
                lastWasSpace = true
            }
        }
        var s = String(out)
        if s.hasSuffix(" ") { s.removeLast() }
        return s
    }

    /// Collapses runs of the same character: "sukkuuu" → "suku", "mommmy" → "momy".
    public static func squashRepeats(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        var last: Unicode.Scalar?
        for c in s.unicodeScalars where c != last {
            out.append(c)
            last = c
        }
        return String(out)
    }

    /// Indian-English spelling folding for one token (phonetic key + fuzzy only; never shown).
    /// ph→f, sh→s, th→t, dh→d, kh→k, gh→g, bh→b, w→v, z→j, ck→k, q→k, aa→a, ee→i, oo→u,
    /// double letters → single, optional trailing schwa ("rahula" → "rahul") for longer tokens.
    public static func fold(_ token: String) -> String {
        var b = Array(token.utf8)
        b = replacePairs(b)
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        for c in b {
            var ch = c
            switch c {
            case UInt8(ascii: "w"): ch = UInt8(ascii: "v")
            case UInt8(ascii: "z"): ch = UInt8(ascii: "j")
            case UInt8(ascii: "q"): ch = UInt8(ascii: "k")
            default: break
            }
            if let last = out.last, last == ch { continue }
            out.append(ch)
        }
        // "ee" / "oo" become "i" / "u" (after collapsing they are single e/o; map long vowels by context).
        if out.count >= 5, out.last == UInt8(ascii: "a"), out.count >= 2 {
            let prev = out[out.count - 2]
            if !isVowel(prev), prev != UInt8(ascii: "y"), prev != UInt8(ascii: "h") {
                out.removeLast()
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func replacePairs(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var i = 0
        while i < b.count {
            let c = b[i]
            let n: UInt8 = i + 1 < b.count ? b[i + 1] : 0
            if n == UInt8(ascii: "h") {
                switch c {
                case UInt8(ascii: "p"): out.append(UInt8(ascii: "f")); i += 2; continue
                case UInt8(ascii: "s"), UInt8(ascii: "t"), UInt8(ascii: "d"), UInt8(ascii: "k"),
                     UInt8(ascii: "g"), UInt8(ascii: "b"):
                    out.append(c); i += 2; continue
                default: break
                }
            }
            if c == UInt8(ascii: "e"), n == UInt8(ascii: "e") { out.append(UInt8(ascii: "i")); i += 2; continue }
            if c == UInt8(ascii: "o"), n == UInt8(ascii: "o") { out.append(UInt8(ascii: "u")); i += 2; continue }
            if c == UInt8(ascii: "c"), n == UInt8(ascii: "k") { out.append(UInt8(ascii: "k")); i += 2; continue }
            out.append(c)
            i += 1
        }
        return out
    }

    static func isVowel(_ c: UInt8) -> Bool {
        c == UInt8(ascii: "a") || c == UInt8(ascii: "e") || c == UInt8(ascii: "i")
            || c == UInt8(ascii: "o") || c == UInt8(ascii: "u")
    }

    // MARK: - Transliteration

    /// Converts Indic-script words to Latin ASCII via ICU (with schwa deletion for Devanagari) and strips
    /// Latin diacritics. ASCII input is returned unchanged (fast path).
    public static func toLatin(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 0x80 }) { return text }
        var words: [String] = []
        for word in text.split(separator: " ", omittingEmptySubsequences: false) {
            words.append(transliterateWord(String(word)))
        }
        return words.joined(separator: " ")
    }

    private static let indicTransform = StringTransform("Any-Latin; Latin-ASCII")
    private static let latinASCII = StringTransform("Latin-ASCII")

    private static func transliterateWord(_ word: String) -> String {
        if word.utf8.allSatisfy({ $0 < 0x80 }) { return word }
        let scalars = word.unicodeScalars
        let hasIndic = scalars.contains { $0.value >= 0x0900 && $0.value <= 0x0DFF }
        guard hasIndic else {
            return word.applyingTransform(latinASCII, reverse: false) ?? word
        }
        // Chandrabindu (ँ) adds nasalisation only: "माँ" → "ma", not "mam".
        var cleaned = String.UnicodeScalarView()
        for s in scalars where s.value != 0x0901 { cleaned.append(s) }
        let source = String(cleaned)
        var latin = source.applyingTransform(indicTransform, reverse: false) ?? source
        // Schwa deletion: a Devanagari word ending in a bare consonant (or nukta) is pronounced without the final "a".
        if let lastLetter = source.unicodeScalars.last(where: { !isDevanagariSign($0) || $0.value == 0x093C }),
           isDevanagariConsonant(lastLetter) || lastLetter.value == 0x093C,
           latin.hasSuffix("a"), latin.count > 2 {
            latin.removeLast()
        }
        return latin
    }

    private static func isDevanagariConsonant(_ s: Unicode.Scalar) -> Bool {
        (0x0915...0x0939).contains(s.value) || (0x0958...0x095F).contains(s.value)
    }

    /// Characters that never end a word's pronunciation by themselves (ZWJ/ZWNJ, punctuation, emoji).
    private static func isDevanagariSign(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        if v == 0x200C || v == 0x200D { return true }
        if v < 0x0900 || v > 0x097F { return true }
        return false
    }
}
