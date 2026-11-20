import Testing
@testable import OmiTTS

@Suite struct VoicePickerTests {
    @Test func compactOnlyPicksTheSpikeVoices() {
        let p = VoicePicker(voices: FakeVoices.compactOnly)
        #expect(p.voice(for: .english)?.name == "Rishi")  // en-IN wins the tie
        #expect(p.voice(for: .hinglish)?.name == "Rishi")  // Roman Hinglish → en-IN
        #expect(p.voice(for: .hindi)?.name == "Lekha")
        #expect(p.voice(for: .hinglish, text: "हाँ, भेज दिया")?.name == "Lekha")
        #expect(p.best(locale: "en-US")?.name == "Samantha")  // not Eddy/Fred/Bells
        #expect(p.best(locale: "en-GB")?.name == "Daniel")
    }

    @Test func onboardingOffersThreeNaturalVoices() {
        let p = VoicePicker(voices: FakeVoices.compactOnly)
        #expect(p.onboardingCandidates(for: .english).map(\.name) == ["Rishi", "Daniel", "Samantha"])
        #expect(p.onboardingCandidates(for: .hinglish).map(\.name) == ["Rishi", "Lekha"])
        let all = p.ranked(for: .english).map(\.name)
        #expect(!all.contains("Bells"))
        #expect(!all.contains("My Voice"))
        #expect(all.suffix(2).sorted() == ["Eddy", "Fred"])  // low fidelity last
    }

    @Test func downloadedVoicesWinAutomatically() {
        let p = VoicePicker(voices: FakeVoices.withDownloads)
        #expect(p.voice(for: .english)?.name == "Ava")  // premium beats compact en-IN
        #expect(p.best(locale: "en-IN")?.name == "Isha")
        #expect(p.voice(for: .hinglish)?.name == "Isha")
        #expect(p.voice(for: .hindi)?.id == "com.apple.voice.enhanced.hi-IN.Lekha")
        #expect(p.onboardingCandidates(for: .english).map(\.name) == ["Ava", "Isha", "Rishi"])
    }

    @Test func ownersChoiceIsHonouredWhenInstalled() {
        let p = VoicePicker(voices: FakeVoices.withDownloads)
        let daniel: VoiceID = "com.apple.voice.super-compact.en-GB.Daniel"
        #expect(p.voice(for: .english, preferred: daniel)?.name == "Daniel")
        // Uninstalled choice → automatic pick.
        #expect(p.voice(for: .english, preferred: "com.apple.voice.premium.en-US.Zoe")?.name == "Ava")
        // An English voice can't read Devanagari: hi-IN wins.
        #expect(p.voice(for: .hinglish, text: "ठीक है", preferred: daniel)?.language == "hi-IN")
        // Personal/novelty voices can't be forced.
        #expect(p.voice(for: .english, preferred: "com.apple.speech.personalvoice.1")?.name == "Ava")
    }

    @Test func noVoicesMeansNil() {
        #expect(VoicePicker(voices: []).voice(for: .english) == nil)
        // Only hi-IN installed: English falls back to it rather than going silent.
        let hiOnly = VoicePicker(voices: [FakeVoices.v("hi", "Lekha", "hi-IN")])
        #expect(hiOnly.voice(for: .english)?.name == "Lekha")
    }

    @Test func lowFidelityDetection() {
        #expect(FakeVoices.v("com.apple.eloquence.en-US.Flo", "Flo", "en-US").isLowFidelity)
        #expect(FakeVoices.v("com.apple.speech.synthesis.voice.Kathy", "Kathy", "en-US").isLowFidelity)
        #expect(!FakeVoices.v("com.apple.voice.compact.en-IN.Rishi", "Rishi", "en-IN").isLowFidelity)
    }

    @Test func rateMapping() {
        #expect(AppleSpeechEngine.utteranceRate(multiplier: 1) == 0.5)
        #expect(abs(AppleSpeechEngine.utteranceRate(multiplier: 1.05) - 0.525) < 0.0001)
        #expect(AppleSpeechEngine.utteranceRate(multiplier: 10) <= 1)
    }
}
