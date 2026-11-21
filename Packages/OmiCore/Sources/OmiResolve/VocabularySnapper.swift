import Foundation

/// Snaps near-misses in a transcript to the owner's own words (Phase 0): "voice ly" → "Voicely", "git hub" → "GitHub",
/// "voiceley" → "Voicely". Only distinctive terms (≥ 4 letters) and only when spelling AND sound both agree,
/// so ordinary words are never rewritten.
public struct VocabularySnapper: Sendable {
    private struct Term: Sendable { let canonical: String; let key: String; let sound: DoubleMetaphone.Keys }
    private let terms: [Term]
    private static let metaphone = DoubleMetaphone(maxLength: 6)

    public init(terms: [String]) {
        var seen = Set<String>()
        self.terms = terms.compactMap { t in
            let key = Self.letters(t)
            guard key.count >= 4, seen.insert(key).inserted else { return nil }
            return Term(canonical: t, key: key, sound: Self.metaphone.encode(key))
        }
    }

    static func letters(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter { ($0.value >= 0x61 && $0.value <= 0x7A) || ($0.value >= 0x30 && $0.value <= 0x39) }.map(Character.init))
    }

    public func snap(_ text: String) -> String {
        guard !terms.isEmpty else { return text }
        var words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var i = 0
        while i < words.count {
            for n in stride(from: min(3, words.count - i), through: 1, by: -1) {
                let window = words[i..<(i + n)]
                let key = Self.letters(window.joined())
                guard key.count >= 4, let term = match(key) else { continue }
                // Keep the punctuation that trailed the last word ("GitHub?").
                let tail = String(window.last!.reversed().prefix { !$0.isLetter && !$0.isNumber }.reversed())
                let lead = String(window.first!.prefix { !$0.isLetter && !$0.isNumber })
                if window.joined(separator: " ").trimmingCharacters(in: .punctuationCharacters) == term.canonical { break }
                words.replaceSubrange(i..<(i + n), with: [lead + term.canonical + tail])
                break
            }
            i += 1
        }
        return words.joined(separator: " ")
    }

    private func match(_ key: String) -> Term? {
        var best: (Term, Int)?
        for t in terms {
            if t.key == key { return t }
            guard key.count >= 5, t.key.count >= 5, abs(t.key.count - key.count) <= 2 else { continue }
            let d = Similarity.levenshtein(key, t.key)
            guard d <= max(1, t.key.count / 6) else { continue }
            let s = Self.metaphone.encode(key)
            guard s.primary == t.sound.primary || s.primary == t.sound.alternate || s.alternate == t.sound.primary else { continue }
            if best == nil || d < best!.1 { best = (t, d) }
        }
        return best?.0
    }
}
