import Foundation

/// Picks voices from an installed-voice list (pure; unit-tested with fake lists).
///
/// Ranking inside a locale: quality (Premium > Enhanced > Standard), then natural voices over
/// Eloquence/legacy ones, then the spike's known-good names. Novelty and Personal voices are never picked.
/// Enhanced/Premium voices the owner downloads later win automatically.
public struct VoicePicker: Sendable {
    /// English locale preference when qualities tie (the owner is in India).
    public static let englishLocales = ["en-IN", "en-GB", "en-US"]
    /// Known-good compact voices per locale (spike, Nov 2026): tie-breakers only.
    public static let knownGood: [String: [String]] = [
        "en-IN": ["Rishi", "Isha", "Veena"],
        "en-US": ["Samantha", "Ava", "Allison", "Tom"],
        "en-GB": ["Daniel", "Kate", "Serena"],
        "hi-IN": ["Lekha", "Kiyara"],
    ]

    public let voices: [VoiceInfo]

    public init(voices: [VoiceInfo]) {
        self.voices = voices
    }

    /// Voices that may be offered or picked.
    public var usable: [VoiceInfo] { voices.filter { !$0.isNovelty && !$0.isPersonal } }

    public func voice(id: VoiceID) -> VoiceInfo? { voices.first { $0.id == id } }

    /// Sort key, higher is better.
    static func score(_ v: VoiceInfo) -> Int {
        var score = v.quality.rawValue * 100
        if !v.isLowFidelity { score += 10 }
        if knownGood[v.language]?.contains(v.name) == true { score += 1 }
        return score
    }

    static func localeRank(_ language: String) -> Int {
        englishLocales.firstIndex(of: language) ?? englishLocales.count
    }

    /// Best installed voice for one locale (e.g. `en-IN`).
    public func best(locale: String) -> VoiceInfo? {
        usable.filter { $0.language == locale }.max { Self.score($0) < Self.score($1) }
    }

    /// Ranked candidates for a reply language.
    /// - English: all English locales, quality first, then en-IN > en-GB > en-US.
    /// - Hinglish (Roman): en-IN first (it reads Roman Hinglish best), then hi-IN.
    /// - Hindi (Devanagari): hi-IN only.
    public func ranked(for language: SpokenLanguage) -> [VoiceInfo] {
        switch language {
        case .english:
            return usable.filter { Self.englishLocales.contains($0.language) }.sorted {
                let (a, b) = (Self.score($0), Self.score($1))
                if a / 10 != b / 10 { return a > b }  // quality + fidelity
                let (la, lb) = (Self.localeRank($0.language), Self.localeRank($1.language))
                if la != lb { return la < lb }
                if a != b { return a > b }
                return $0.name < $1.name
            }
        case .hinglish:
            let order = ["en-IN", "hi-IN"]
            return usable.filter { order.contains($0.language) }.sorted {
                let (la, lb) = (order.firstIndex(of: $0.language) ?? 9, order.firstIndex(of: $1.language) ?? 9)
                if la != lb { return la < lb }
                let (a, b) = (Self.score($0), Self.score($1))
                if a != b { return a > b }
                return $0.name < $1.name
            }
        case .hindi:
            // Natural library voices that read Hindi (Supertonic F1, M1) before Apple's hi-IN voices.
            return usable.filter(\.speaksHindi).sorted {
                let (la, lb) = (VoiceEngineKind.of($0.id) != nil, VoiceEngineKind.of($1.id) != nil)
                if la != lb { return la }
                if la, $0.id == VoiceCatalog.defaultHindiVoice || $1.id == VoiceCatalog.defaultHindiVoice {
                    return $0.id == VoiceCatalog.defaultHindiVoice
                }
                let (a, b) = (Self.score($0), Self.score($1))
                if a != b { return a > b }
                return $0.name < $1.name
            }
        }
    }

    /// Up to `count` voices to audition in onboarding ("pick 3").
    public func onboardingCandidates(for language: SpokenLanguage, count: Int = 3) -> [VoiceInfo] {
        Array(ranked(for: language).prefix(count))
    }

    /// The voice for one utterance: the owner's choice when installed, else the best automatic pick.
    /// Devanagari text always gets a voice that reads Hindi: the chosen Hindi voice, else Supertonic F1 when
    /// installed, else Apple's best hi-IN voice (an English voice can't read it).
    public func voice(for language: SpokenLanguage, text: String = "", preferred: VoiceID? = nil) -> VoiceInfo? {
        let effective: SpokenLanguage = SpeechText.containsDevanagari(text) ? .hindi : language
        if let preferred, let chosen = usable.first(where: { $0.id == preferred }) {
            let fits = effective != .hindi || chosen.speaksHindi
            if fits { return chosen }
        }
        // The chosen voice is gone (library pack deleted, paused or not downloaded yet): Juniper, not a random pick.
        if let preferred, VoiceEngineKind.of(preferred) != nil, effective != .hindi, let juniper = usable.first(where: { $0.id == PhononSpeechEngine.defaultVoice }) {
            return juniper
        }
        return ranked(for: effective).first ?? ranked(for: .english).first
            ?? usable.max { Self.score($0) < Self.score($1) }
    }
}
