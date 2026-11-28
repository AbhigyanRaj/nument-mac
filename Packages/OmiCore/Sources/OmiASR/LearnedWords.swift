import Foundation

/// A word the owner corrected once after dictation ("super base" → "Supabase"). Applied to every later dictation,
/// and fed to the recognisers and the polish prompt as vocabulary.
public struct LearnedWord: Codable, Sendable, Equatable, Identifiable {
    public var original: String
    public var corrected: String
    public var count: Int
    public var lastUsed: Date
    /// "auto" (learned from an edit) or "manual" (added on the Dictionary page).
    public var source: String
    public var id: String { original.lowercased() }

    public init(original: String, corrected: String, count: Int = 1, lastUsed: Date = Date(), source: String = "auto") {
        self.original = original
        self.corrected = corrected
        self.count = count
        self.lastUsed = lastUsed
        self.source = source
    }
}

/// Finds what the owner fixed: compares the text Nument typed with what the field holds a little later.
public enum CorrectionDiff {
    /// Word-level replacements (1–3 words each side) that look like spelling or name fixes, not rewrites.
    public static func pairs(inserted: String, edited: String) -> [(original: String, corrected: String)] {
        let a = tokens(inserted), b = tokens(edited)
        guard !a.isEmpty, !b.isEmpty, a.count <= 400, b.count <= 4_000 else { return [] }
        let matches = lcs(a.map(\.key), b.map(\.key))
        // The inserted text must still be mostly there (else the owner replaced it, or this is another field).
        guard !matches.isEmpty, matches.count * 2 >= a.count else { return [] }
        var out: [(String, String)] = []
        func consider(_ ga: ArraySlice<Token>, _ gb: ArraySlice<Token>) {
            guard !ga.isEmpty, !gb.isEmpty, ga.count <= 3, gb.count <= 3 else { return }
            let o = ga.map(\.text).joined(separator: " "), c = gb.map(\.text).joined(separator: " ")
            if looksLikeFix(o, c) { out.append((o, c)) }
        }
        // A fix of the first or last words: the field may hold other text around ours, so try 1–3 neighbouring words.
        func edge(_ ga: ArraySlice<Token>, candidates: (Int) -> ArraySlice<Token>?) {
            guard !ga.isEmpty, ga.count <= 3 else { return }
            let o = ga.map(\.text).joined(separator: " ")
            let best = (1...3).compactMap { n -> (String, Int)? in
                guard let gb = candidates(n) else { return nil }
                let c = gb.map(\.text).joined(separator: " ")
                guard looksLikeFix(o, c) else { return nil }
                return (c, editDistance(letters(o), letters(c)))
            }.min { $0.1 < $1.1 }
            if let best { out.append((o, best.0)) }
        }
        // Same word, new capitals ("iphone" → "iPhone").
        for (ia, ib) in matches where a[ia].text != b[ib].text && looksLikeFix(a[ia].text, b[ib].text) {
            out.append((a[ia].text, b[ib].text))
        }
        let first = matches[0], last = matches[matches.count - 1]
        edge(a[0..<first.0]) { n in first.1 - n >= 0 ? b[(first.1 - n)..<first.1] : nil }
        for k in 1..<max(matches.count, 1) where matches.count > 1 {
            let (pa, pb) = matches[k - 1], (ca, cb) = matches[k]
            consider(a[(pa + 1)..<ca], b[(pb + 1)..<cb])
        }
        edge(a[(last.0 + 1)...]) { n in last.1 + 1 + n <= b.count ? b[(last.1 + 1)..<(last.1 + 1 + n)] : nil }
        return out
    }

    struct Token { let text: String; let key: String }

    static func tokens(_ s: String) -> [Token] {
        s.split(whereSeparator: { $0.isWhitespace }).compactMap { raw in
            let text = raw.trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.symbols).subtracting(CharacterSet(charactersIn: "+#@.-_")))
                .trimmingCharacters(in: CharacterSet(charactersIn: ".-_"))
            guard !text.isEmpty else { return nil }
            return Token(text: text, key: text.lowercased())
        }
    }

    /// Longest common subsequence as index pairs.
    static func lcs(_ a: [String], _ b: [String]) -> [(Int, Int)] {
        let n = a.count, m = b.count
        var dp = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                dp[i][j] = a[i] == b[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var i = 0, j = 0, out: [(Int, Int)] = []
        while i < n && j < m {
            if a[i] == b[j] { out.append((i, j)); i += 1; j += 1 } else if dp[i + 1][j] >= dp[i][j + 1] { i += 1 } else { j += 1 }
        }
        return out
    }

    /// A fix, not a rewrite: similar spelling, or the same letters with meaningful capitals ("iphone" → "iPhone").
    static func looksLikeFix(_ original: String, _ corrected: String) -> Bool {
        let o = letters(original), c = letters(corrected)
        guard o.count >= 2, c.count >= 2, c.count <= 40 else { return false }
        if o == c {
            // Case-only: learn brand-style capitals, not sentence capitals.
            let inner = corrected.dropFirst().contains { $0.isUppercase }
            return inner && original != corrected
        }
        let ratio = Double(editDistance(o, c)) / Double(max(o.count, c.count))
        return ratio <= 0.3 || (ratio <= 0.45 && o.first == c.first)
    }

    static func letters(_ s: String) -> [Character] {
        Array(s.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count), cur = [Int](repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            cur[0] = i
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            swap(&prev, &cur)
        }
        return prev[b.count]
    }
}

/// The owner's learned words, in `learned-words.json` (mode 0600). Thread-safe.
public final class LearnedWordStore: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var words: [LearnedWord]
    public static let limit = 500

    public init(url: URL) {
        self.url = url
        words = (try? JSONDecoder.iso.decode([LearnedWord].self, from: Data(contentsOf: url))) ?? []
    }

    public var all: [LearnedWord] { lock.withLock { words.sorted { $0.lastUsed > $1.lastUsed } } }

    /// Corrected spellings, most used first (vocabulary for the recognisers and the polish prompt).
    public var vocabulary: [String] {
        lock.withLock { words.sorted { ($0.count, $0.lastUsed) > ($1.count, $1.lastUsed) }.map(\.corrected) }
    }

    public func learn(_ original: String, _ corrected: String, source: String = "auto", now: Date = Date()) {
        let o = original.trimmingCharacters(in: .whitespacesAndNewlines), c = corrected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !o.isEmpty, !c.isEmpty, o != c else { return }
        lock.withLock {
            if let i = words.firstIndex(where: { $0.id == o.lowercased() }) {
                words[i].corrected = c; words[i].count += 1; words[i].lastUsed = now; if source == "manual" { words[i].source = source }
            } else {
                words.append(LearnedWord(original: o, corrected: c, lastUsed: now, source: source))
                if words.count > Self.limit { words.sort { $0.lastUsed > $1.lastUsed }; words.removeLast(words.count - Self.limit) }
            }
        }
        save()
    }

    public func remove(original: String) {
        lock.withLock { words.removeAll { $0.id == original.lowercased() } }
        save()
    }

    /// Replaces learned originals with their corrections (whole words, case-insensitive, longest first).
    public func apply(_ text: String) -> String {
        let list = lock.withLock { words }
        return Self.apply(list, to: text)
    }

    public static func apply(_ list: [LearnedWord], to text: String) -> String {
        var out = text
        for w in list.sorted(by: { $0.original.count > $1.original.count }) {
            let pattern = "(?<![\\p{L}\\p{N}])" + NSRegularExpression.escapedPattern(for: w.original) + "(?![\\p{L}\\p{N}])"
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out),
                                              withTemplate: NSRegularExpression.escapedTemplate(for: w.corrected))
        }
        return out
    }

    private func save() {
        let data = lock.withLock { try? JSONEncoder.iso.encode(words) }
        guard let data else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

extension JSONDecoder {
    static var iso: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}

extension JSONEncoder {
    static var iso: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys]; return e }
}
