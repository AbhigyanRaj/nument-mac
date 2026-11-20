import Foundation

/// Spoken language of a final transcript (implementation.md Step 8.1, 8.8). Drives reply-language mirroring.
public enum SpokenLanguage: String, Sendable, Codable, CaseIterable {
    case english, hindi, hinglish, unknown

    /// Classifies a transcript from its text and the engine's detected language code ("en", "hi", or "").
    /// Qwen3-ASR writes Hindi in Devanagari and keeps English loanwords in Latin ("कल सुबह 9 बजे का Reminder"),
    /// so mixed scripts mean Hinglish.
    public static func classify(text: String, detected: String) -> SpokenLanguage {
        var devanagari = 0
        var latin = 0
        var markers = 0
        for word in text.split(whereSeparator: { $0.isWhitespace }) {
            let scalars = word.unicodeScalars
            if scalars.contains(where: { (0x0900...0x097F).contains($0.value) }) {
                devanagari += 1
            } else if scalars.contains(where: { CharacterSet.letters.contains($0) && $0.isASCII }) {
                latin += 1
                let w = word.lowercased().trimmingCharacters(in: .punctuationCharacters)
                if romanHindiMarkers.contains(w) { markers += 1 }
            }
        }
        if devanagari == 0 && latin == 0 { return .unknown }
        if devanagari > 0 { return latin > 0 ? .hinglish : .hindi }
        // Latin only: Roman Hinglish if the engine heard Hindi or the words are clearly Hindi.
        if detected.lowercased().hasPrefix("hi") { return .hinglish }
        if markers >= 2 || (markers >= 1 && latin <= 4) { return .hinglish }
        return .english
    }

    /// Common Roman-Hindi words that are not also English words ("main", "par", "hum" are left out).
    static let romanHindiMarkers: Set<String> = [
        "hai", "hain", "nahi", "nahin", "kya", "haan", "mein", "hoon", "tum", "aap", "ko", "ka",
        "ki", "ke", "se", "pe", "aur", "bhi", "toh", "theek", "accha", "acha", "bolo", "kal", "aaj",
        "maa", "bhai", "yaar", "raha", "rahi", "rahe", "gaya", "gayi", "karo", "kar", "laga", "lagao", "dena",
        "matlab", "abhi", "kuch", "kaise", "kab", "kahan", "jaldi", "subah", "shaam", "baje",
    ]
}

/// Words the recognizer should prefer (Step 8.3): contact names, projects, apps, recent entities, custom words.
public struct VocabularyHints: Sendable, Equatable {
    /// Terms in priority order (most important first). Engines may drop terms from the end.
    public var terms: [String]
    /// Optional free-text context ("Talking about the nument deploy").
    public var context: String?

    public init(terms: [String] = [], context: String? = nil) {
        self.terms = terms
        self.context = context
    }

    public static let none = VocabularyHints()

    /// Trimmed, de-duplicated (case-insensitive), at most `limit` terms.
    public func cleanedTerms(limit: Int = 50) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for term in terms {
            let t = term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, seen.insert(t.lowercased()).inserted else { continue }
            out.append(t)
            if out.count == limit { break }
        }
        return out
    }
}

/// Final text of one utterance (Step 8.1).
public struct Transcript: Sendable, Equatable {
    /// As the model produced it (mixed scripts allowed).
    public let text: String
    /// Canonical Roman form for matching and memory search (Step 8.5).
    public let romanized: String
    public let language: SpokenLanguage
    /// Length of the transcribed audio.
    public let durationMs: Int
    /// Engine identifier, e.g. "qwen3-asr-0.6b-gguf-q8_0".
    public let engine: String

    public init(text: String, romanized: String, language: SpokenLanguage, durationMs: Int, engine: String) {
        self.text = text
        self.romanized = romanized
        self.language = language
        self.durationMs = durationMs
        self.engine = engine
    }
}

/// Turns a whole utterance (16 kHz mono Float32 in [-1, 1]) into final text.
public protocol FinalTranscriber: Sendable {
    func transcribe(_ samples: [Float], hints: VocabularyHints) async throws -> Transcript
}
