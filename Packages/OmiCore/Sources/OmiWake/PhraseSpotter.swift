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
    public init(plainOmiEnabled: Bool = true) { self.plainOmiEnabled = plainOmiEnabled }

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

    /// A single word that is how recognizers hear "Omi" (used to interrupt Omi mid-speech).
    public static func isOmiWord(_ w: String) -> Bool { strictOmiForms.contains(w) || w == "omi" || w == "ओमी" }

    public static func normalize(_ s: String) -> [String] {
        s.lowercased()
            .replacingOccurrences(of: #"[^\p{L}\p{N}\s']"#, with: " ", options: .regularExpression)
            .split(separator: " ").map(String.init)
    }
}
