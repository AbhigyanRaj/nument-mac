import Foundation

/// Cuts streamed reply text into speakable chunks for fast first audio (Step 10.3).
///
/// - First chunk: the first clause of ≥ 4 words ending in `, . ! ? — …` (or `;`/`:`), or, without one, the
///   words in the first 60 characters.
/// - Later chunks: whole sentences (`. ! ? … ।`, paragraph breaks); a sentence under 3 words joins the next one.
/// - A boundary needs whitespace after it (so "1.5", "google.com" and "Dr. Mehta" never split); at the end of
///   the buffered text it waits for more input unless the stream finished. Nothing is cut inside a ``` fence.
public struct SpeechChunker: Sendable {
    public var firstClauseMinWords: Int
    public var firstChunkMaxChars: Int
    public var laterMinWords: Int
    /// Safety cap for later chunks without sentence punctuation.
    public var laterMaxChars: Int

    public private(set) var buffer = ""
    public private(set) var emittedCount = 0

    static let abbreviations: Set<String> = [
        "mr.", "mrs.", "ms.", "dr.", "st.", "vs.", "no.", "rs.", "jr.", "sr.", "approx.", "e.g.", "i.e.", "etc.",
        "prof.", "mt.", "fig.", "inc.", "ltd.", "co.",
    ]
    static let closers: Set<Character> = ["\"", "'", ")", "]", "”", "’", "»", "*", "_"]

    public init(firstClauseMinWords: Int = 4, firstChunkMaxChars: Int = 60, laterMinWords: Int = 3, laterMaxChars: Int = 220) {
        self.firstClauseMinWords = firstClauseMinWords
        self.firstChunkMaxChars = firstChunkMaxChars
        self.laterMinWords = laterMinWords
        self.laterMaxChars = laterMaxChars
    }

    /// Adds a text delta; returns any chunks that are now complete.
    public mutating func feed(_ delta: String) -> [String] {
        buffer += delta
        return drain(final: false)
    }

    /// The stream ended: returns the rest.
    public mutating func finish() -> [String] {
        drain(final: true)
    }

    private mutating func drain(final: Bool) -> [String] {
        var out: [String] = []
        while true {
            let chars = Array(buffer)
            guard let cut = findCut(chars, final: final) else { break }
            let chunk = String(chars[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = String(chars[cut...])
            if chunk.contains(where: { $0.isLetter || $0.isNumber }) {
                out.append(chunk)
                emittedCount += 1
            }
            if buffer.allSatisfy(\.isWhitespace) {
                if final { buffer = "" }
                break
            }
        }
        if final {
            let rest = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = ""
            if rest.contains(where: { $0.isLetter || $0.isNumber }) {
                out.append(rest)
                emittedCount += 1
            }
        }
        return out
    }

    /// Index just past the chunk's last character, or nil to wait for more text.
    func findCut(_ c: [Character], final: Bool) -> Int? {
        let first = emittedCount == 0
        let minWords = first ? firstClauseMinWords : laterMinWords
        let maxChars = first ? firstChunkMaxChars : laterMaxChars
        var words = 0
        var inWord = false
        var inFence = false
        var lastSpace: Int?
        var lastClause: Int?
        var i = 0
        while i < c.count {
            let ch = c[i]
            // ``` fences: never cut inside.
            if ch == "`", i + 2 < c.count, c[i + 1] == "`", c[i + 2] == "`" {
                inFence.toggle()
                i += 3
                continue
            }
            if inFence {
                i += 1
                continue
            }
            if ch.isLetter || ch.isNumber {
                if !inWord { words += 1 }
                inWord = true
            } else if ch.isWhitespace {
                inWord = false
                if i > 0 { lastSpace = i }
            } else {
                // Apostrophes and hyphens keep a word together.
                if ch != "'" && ch != "’" && ch != "-" { inWord = false }
            }

            // Paragraph break.
            if ch.isNewline, i + 1 < c.count, c[i + 1].isNewline, words >= 1 {
                return i + 1
            }

            switch boundary(c, at: i, final: final, first: first) {
            case .wait:
                return nil
            case .end(let end):
                if words >= minWords { return end }
                lastClause = end
            case .none:
                if ch.isNewline, !first, words >= minWords { return i + 1 }
                if !first, Self.clauseEnd.contains(ch), i + 1 < c.count, c[i + 1].isWhitespace { lastClause = i + 1 }
            }

            if i + 1 >= maxChars, words >= 1 {
                // Too long without a usable boundary: cut at the last clause mark or space.
                if !first, let lastClause { return lastClause }
                if let lastSpace { return lastSpace }
            }
            i += 1
        }
        return final && words > 0 ? c.count : nil
    }

    enum Boundary: Equatable {
        case none
        /// Can't tell yet (the mark is the last buffered character).
        case wait
        /// A boundary; the chunk ends at this index (after any closing quotes).
        case end(Int)
    }

    static let sentenceEnd: Set<Character> = [".", "!", "?", "…", "।"]
    static let clauseEnd: Set<Character> = [",", ";", ":", "—"]

    /// Whether `c[i]` ends a clause (first chunk) or a sentence (later chunks).
    func boundary(_ c: [Character], at i: Int, final: Bool, first: Bool) -> Boundary {
        let ch = c[i]
        if ch == "—" { return first ? .end(i + 1) : .none }
        guard Self.sentenceEnd.contains(ch) || (first && Self.clauseEnd.contains(ch)) else { return .none }
        // Part of "..." / "?!": decide at the last mark.
        if i + 1 < c.count, Self.sentenceEnd.contains(c[i + 1]) { return .none }
        var j = i + 1
        while j < c.count, Self.closers.contains(c[j]) { j += 1 }
        if j >= c.count { return final ? .end(j) : .wait }
        guard c[j].isWhitespace else { return .none }
        if ch == "." && !isRealSentenceEnd(c, dotAt: i) { return .none }
        return .end(j)
    }

    /// "Dr." / "e.g." / "R." (an initial) / a "1." list number don't end a sentence.
    private func isRealSentenceEnd(_ c: [Character], dotAt i: Int) -> Bool {
        var s = i
        while s > 0, !c[s - 1].isWhitespace { s -= 1 }
        let token = String(c[s...i]).lowercased()
        if Self.abbreviations.contains(token) { return false }
        let core = token.dropLast()
        if core.count == 1, core.first?.isLetter == true, c[s].isUppercase { return false }
        if !core.isEmpty, core.count <= 2, core.allSatisfy(\.isNumber), s == 0 || c[s - 1].isNewline { return false }
        return true
    }
}
