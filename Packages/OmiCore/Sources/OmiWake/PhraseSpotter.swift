import Foundation

/// Fallback wake detection over on-device live transcription. The primary path is `WakeWordModel` (trained
/// keyword spotter); this stays for when the model can't load and as a cross-check.
/// Feeds partial transcripts; fires when the wake phrase appears at the start of an utterance (or after a pause).
public struct PhraseSpotter: Sendable {
    public enum Phrase: String, Sendable { case heyOmi, omi }
    public struct Hit: Sendable, Equatable {
        public let phrase: Phrase
        /// Words spoken after the wake phrase in the same partial ("Hey Omi open Slack" → "open Slack").
        public let remainder: String
    }

    public var plainOmiEnabled: Bool
    /// The assistant's name. "Omi" uses the tuned forms below (and the trained model); any other name is matched
    /// as its own words ("Jarvis", "Hey Jarvis").
    public var name: String {
        didSet { nameTokens = Self.normalize(name) }
    }
    private var nameTokens: [String]

    public init(plainOmiEnabled: Bool = true, name: String = "Omi") {
        self.plainOmiEnabled = plainOmiEnabled
        self.name = name
        self.nameTokens = Self.normalize(name)
    }

    /// The default name, matched with Omi's tuned forms.
    public var isDefaultName: Bool { Self.usesTrainedModel(for: name) }

    /// The trained wake model only knows "Omi" / "Hey Omi": it runs only when the assistant is called Omi.
    public static func usesTrainedModel(for name: String) -> Bool {
        let n = normalize(name)
        return n.isEmpty || n == ["omi"]
    }

    /// The phrases that wake the assistant (also the recognizer's hints): ["Omi", "Hey Omi"] or ["Jarvis", "Hey Jarvis"].
    public static func wakePhrases(for name: String) -> [String] {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let n = t.isEmpty ? "Omi" : t
        return [n, "Hey \(n)"]
    }

    /// One word that is the assistant's name (used to interrupt it mid-speech).
    public func isWakeWord(_ w: String) -> Bool {
        if isDefaultName { return Self.isOmiWord(w) }
        return nameTokens.count == 1 && Self.normalize(w) == nameTokens
    }

    /// How recognizers commonly hear "Omi" (Indian English): normalized single tokens.
    static let omiForms: Set<String> = ["omi", "omee", "omie", "ommi", "ommy", "omy", "oemi", "aumi", "homi", "omni",
                                        "ohmi", "ohmee", "omii", "omiii", "oomi", "omey", "omhi"]
    /// Two-token forms ("oh me", "o me").
    static let omiPairs: Set<String> = ["oh me", "o me", "oh mi", "o mi", "ho me", "oh mee", "o mee", "oh mii"]
    static let heyForms: Set<String> = ["hey", "hi", "hay", "he", "a", "ay", "hai", "ok", "okay", "hello", "arre", "arey", "oye", "heyy"]
    /// Plain "Omi" alone is only accepted from these exact forms (stricter: fewer false wakes).
    static let strictOmiForms: Set<String> = ["omi", "omee", "omie", "ommi", "ohmi", "ohmee", "omii", "omiii"]

    public func spot(_ partial: String) -> Hit? {
        let words = Self.normalize(partial)
        guard !words.isEmpty else { return nil }
        guard isDefaultName else { return spotCustom(words) }
        // Only look at the first few words of the utterance: wake phrases start sentences.
        for start in 0..<min(2, words.count) {
            let w = Array(words[start...])
            // "hey omi …"
            if w.count >= 2, Self.heyForms.contains(w[0]) {
                if Self.omiForms.contains(w[1]) { return Hit(phrase: .heyOmi, remainder: w.dropFirst(2).joined(separator: " ")) }
                if w.count >= 3, Self.omiPairs.contains("\(w[1]) \(w[2])") { return Hit(phrase: .heyOmi, remainder: w.dropFirst(3).joined(separator: " ")) }
                if w[0] == "hey" || w[0] == "hay", w.count >= 2, ["amy", "army", "homie", "ami"].contains(w[1]) {
                    return Hit(phrase: .heyOmi, remainder: w.dropFirst(2).joined(separator: " "))
                }
            }
            // plain "omi …" (only at the very start)
            if start == 0, plainOmiEnabled, Self.strictOmiForms.contains(w[0]) {
                return Hit(phrase: .omi, remainder: w.dropFirst().joined(separator: " "))
            }
        }
        return nil
    }

    /// A custom name: "hey <name> …" in the first two words, or "<name> …" at the very start.
    private func spotCustom(_ words: [String]) -> Hit? {
        let n = nameTokens.count
        guard n > 0 else { return nil }
        for start in 0..<min(2, words.count) {
            let w = Array(words[start...])
            if w.count >= n + 1, Self.heyForms.contains(w[0]), Array(w[1...n]) == nameTokens {
                return Hit(phrase: .heyOmi, remainder: w.dropFirst(n + 1).joined(separator: " "))
            }
            if start == 0, plainOmiEnabled, w.count >= n, Array(w[0..<n]) == nameTokens {
                return Hit(phrase: .omi, remainder: w.dropFirst(n).joined(separator: " "))
            }
        }
        return nil
    }

    /// A single word that is how recognizers hear "Omi" (used to interrupt Omi mid-speech).
    public static func isOmiWord(_ w: String) -> Bool { strictOmiForms.contains(w) || w == "omi" || w == "ओमी" }

    public static func normalize(_ s: String) -> [String] {
        s.lowercased()
            .replacingOccurrences(of: #"[^\p{L}\p{N}\s']"#, with: " ", options: .regularExpression)
            .split(separator: " ").map(String.init)
    }
}
