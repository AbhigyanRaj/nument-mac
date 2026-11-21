import Foundation

/// Classifies a spoken reply to "Send this to Rahul?" as yes / no / edit (Appendix H `confirm-words.json`).
public struct ConfirmWords: Sendable {
    public enum Verdict: Sendable, Equatable {
        case yes
        case no
        /// The whole utterance is the instruction for the model ("thoda formal karo").
        case edit(String)
        case unclear
    }

    struct Lexicon: Decodable {
        let yes: [String]
        let no: [String]
        let edit: [String]
    }

    private let yes: [[String]]
    private let no: [[String]]
    private let edit: [[String]]

    public init(yes: [String], no: [String], edit: [String]) {
        self.yes = yes.map(Self.tokens).filter { !$0.isEmpty }
        self.no = no.map(Self.tokens).filter { !$0.isEmpty }
        self.edit = edit.map(Self.tokens).filter { !$0.isEmpty }
    }

    public init(data: Data) throws {
        let lex = try JSONDecoder().decode(Lexicon.self, from: data)
        self.init(yes: lex.yes, no: lex.no, edit: lex.edit)
    }

    /// Loads `Lexicons/confirm-words.json` under a resources directory (the app bundle's or the repo's
    /// `App/Resources`).
    public init(resources: URL) throws {
        try self.init(data: Data(contentsOf: resources.appendingPathComponent("Lexicons/confirm-words.json")))
    }

    /// Built-in fallback with the Appendix H lists.
    public static let standard = ConfirmWords(
        yes: ["yes", "yeah", "yep", "yup", "sure", "ok", "okay", "go ahead", "do it", "send it", "send", "call", "haan",
              "haanji", "ha", "han", "bilkul", "theek hai", "thik hai", "kar do", "bhej do", "chalo", "done",
              "no problem", "why not", "don't wait", "dont wait", "do not wait", "don't stop", "no need to wait", "mat ruko"],
        no: ["no", "nope", "cancel", "stop", "don't", "dont", "wait", "nahi", "nahin", "mat karo", "mat bhejo", "ruko",
             "rehne do", "chhodo", "abhi nahi"],
        edit: ["change it to", "make it", "add", "remove", "thoda", "badal do", "aur formal", "chhota karo"])

    /// Words that turn the yes phrase right after them into a no ("don't send it", "mat bhej do").
    static let negations: Set<String> = ["don't", "dont", "not", "never", "mat", "na"]

    /// "Hold on" words: mixed with a yes ("ok wait") they still mean don't act yet.
    static let holds: Set<[String]> = [["wait"], ["hold", "on"], ["ruko"], ["ruk", "jao"], ["stop"], ["one", "sec"], ["ek", "second"]]

    /// Yes and no are matched as whole phrases, longest first, so "yes, don't wait" is a yes (the "don't wait" phrase is
    /// a yes) and "no wait" is a no. A reply with both a yes and a no is unclear ("nahi, bhej do": ask again), except a
    /// hold word, which wins ("ok wait" is a no). Never acts on a mixed answer.
    public func classify(_ utterance: String) -> Verdict {
        let t = Self.tokens(utterance)
        guard !t.isEmpty else { return .unclear }
        if edit.contains(where: { Self.contains(t, $0) }) {
            return .edit(utterance.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        let hits = Self.spans(t, yes: yes, no: no)
        switch (hits.yes > 0, hits.no > 0) {
        case (true, false): return .yes
        case (false, true): return .no
        case (true, true): return hits.hold > 0 ? .no : .unclear
        case (false, false): return .unclear
        }
    }

    /// Counts non-overlapping yes and no phrases, longest first; a yes phrase right after a negation counts as no.
    static func spans(_ t: [String], yes: [[String]], no: [[String]]) -> (yes: Int, no: Int, hold: Int) {
        let phrases = (yes.map { ($0, true) } + no.map { ($0, false) }).sorted { $0.0.count > $1.0.count }
        var used = [Bool](repeating: false, count: t.count)
        var hits: [(start: Int, isYes: Bool, phrase: [String])] = []
        for (phrase, isYes) in phrases where phrase.count <= t.count {
            for start in 0...(t.count - phrase.count) {
                let range = start..<(start + phrase.count)
                guard !range.contains(where: { used[$0] }), Array(t[range]) == phrase else { continue }
                range.forEach { used[$0] = true }
                hits.append((start, isYes, phrase))
            }
        }
        var y = 0, n = 0, hold = 0
        for h in hits {
            if h.isYes {
                let negated = h.start > 0 && negations.contains(t[h.start - 1])
                if negated { n += 1 } else { y += 1 }
            } else if !(negations.contains(t[h.start]) && hits.contains(where: { $0.isYes && $0.start == h.start + 1 })) {
                n += 1   // a bare negation already counted with the yes phrase it negates
                if holds.contains(h.phrase) { hold += 1 }
            }
        }
        return (y, n, hold)
    }

    static func tokens(_ s: String) -> [String] {
        let lowered = s.lowercased().replacingOccurrences(of: "’", with: "'")
        var out: [String] = []
        var cur = ""
        for c in lowered {
            if c.isLetter || c.isNumber || c == "'" {
                cur.append(c)
            } else if !cur.isEmpty {
                out.append(cur)
                cur = ""
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    /// Whole-word, in-order phrase match.
    static func contains(_ tokens: [String], _ phrase: [String]) -> Bool {
        guard phrase.count <= tokens.count else { return false }
        for start in 0...(tokens.count - phrase.count) where Array(tokens[start..<(start + phrase.count)]) == phrase {
            return true
        }
        return false
    }
}
