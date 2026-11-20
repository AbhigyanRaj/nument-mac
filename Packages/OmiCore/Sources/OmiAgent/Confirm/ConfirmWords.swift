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
              "haanji", "ha", "han", "bilkul", "theek hai", "thik hai", "kar do", "bhej do", "chalo", "done"],
        no: ["no", "nope", "cancel", "stop", "don't", "dont", "wait", "nahi", "nahin", "mat karo", "mat bhejo", "ruko",
             "rehne do", "chhodo", "abhi nahi"],
        edit: ["change it to", "make it", "add", "remove", "thoda", "badal do", "aur formal", "chhota karo"])

    public func classify(_ utterance: String) -> Verdict {
        let t = Self.tokens(utterance)
        guard !t.isEmpty else { return .unclear }
        if edit.contains(where: { Self.contains(t, $0) }) {
            return .edit(utterance.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if no.contains(where: { Self.contains(t, $0) }) { return .no }
        if yes.contains(where: { Self.contains(t, $0) }) { return .yes }
        return .unclear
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
