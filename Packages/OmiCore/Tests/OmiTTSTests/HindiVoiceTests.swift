@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import OmiFoundation
import Synchronization
import Testing
@testable import OmiTTS

/// Hindi replies with Supertonic 3 (F1 default, M1 male): language choice, catalog, routing, pack updates.
@Suite struct HindiVoiceTests {
    static let juniper = VoiceInfo(id: PhononSpeechEngine.defaultVoice, name: "Juniper", language: "en-US", quality: .premium)
    static var supertonic: [VoiceInfo] { VoiceCatalog.supertonic.voices.map(\.info) }

    // MARK: Language choice

    @Test func supertonicLanguagePerSentence() {
        #expect(SupertonicSpeechEngine.language(for: "नमस्ते, मैं ओमी हूँ।") == "hi")
        #expect(SupertonicSpeechEngine.language(for: "आपकी मीटिंग Google Meet पर है।") == "hi")
        #expect(SupertonicSpeechEngine.language(for: "Your meeting starts at five.") == "en")
        #expect(SupertonicSpeechEngine.language(for: "Haan, bhej diya hai.") == "en", "Roman Hinglish stays English")
        #expect(Supertonic3Constants.availableLanguages.contains("hi"))
    }

    @Test func sentencesSplitOnDanda() {
        let parts = SentenceSplitter.split("नमस्ते, मैं ओमी हूँ। बताइए, क्या करना है?")
        #expect(parts == ["नमस्ते, मैं ओमी हूँ।", "बताइए, क्या करना है?"])
    }

    // MARK: Catalog

    @Test func catalogHasF1AndM1ForHindi() throws {
        let ids = VoiceCatalog.supertonic.voices.map(\.id)
        #expect(ids == ["supertonic:F1", "supertonic:M1"])
        let m1 = try #require(VoiceCatalog.voice("supertonic:M1"))
        #expect(m1.gender == .male && m1.modelVoice == "M1" && m1.options == [.quality])
        #expect(VoiceCatalog.hindiVoices.map(\.voice.id) == ["supertonic:F1", "supertonic:M1"])
        #expect(VoiceCatalog.defaultHindiVoice == "supertonic:F1")
        #expect(VoiceCatalog.defaultPacks.map(\.id) == ["supertonic-3"])
        for v in Self.supertonic { #expect(v.speaksHindi && v.speaks("en-US")) }
        // Pinned style file, same revision as the rest of the pack.
        let style = try #require(VoiceCatalog.supertonic.files.first { $0.path == "supertonic-3/voice_styles/M1.json" })
        #expect(style.size == 291_748)
        #expect(style.sha256 == "e35604687f5d23694b8e91593a93eec0e4eca6c0b02bb8ed69139ab2ea6b0a5b")
        let f1 = try #require(VoiceCatalog.supertonic.files.first { $0.path == "supertonic-3/voice_styles/F1.json" })
        #expect(style.url.deletingLastPathComponent() == f1.url.deletingLastPathComponent())
        // Other library voices stay English only.
        #expect(!VoiceCatalog.kokoro.voices.contains { $0.info.speaksHindi })
    }

    @Test func voiceInfoDecodesWithoutAlsoSpeaks() throws {
        let json = #"{"id":"com.apple.voice.compact.hi-IN.Lekha","name":"Lekha","language":"hi-IN","quality":1,"gender":"female","isNovelty":false,"isPersonal":false}"#
        let v = try JSONDecoder().decode(VoiceInfo.self, from: Data(json.utf8))
        #expect(v.alsoSpeaks.isEmpty && v.speaksHindi)
        let round = try JSONDecoder().decode(VoiceInfo.self, from: JSONEncoder().encode(Self.supertonic[0]))
        #expect(round == Self.supertonic[0])
    }

    // MARK: Routing

    @Test func devanagariGoesToSupertonicF1EnglishStaysOnPhonon() {
        let picker = VoicePicker(voices: [Self.juniper] + Self.supertonic + FakeVoices.withDownloads)
        // Coordinator today keeps Juniper as the Hinglish pick: Devanagari still reaches F1.
        #expect(picker.voice(for: .hindi, text: "नमस्ते, मैं ओमी हूँ।", preferred: Self.juniper.id)?.id == "supertonic:F1")
        #expect(picker.voice(for: .hinglish, text: "ठीक है।", preferred: nil)?.id == "supertonic:F1")
        #expect(picker.voice(for: .english, text: "Your meeting starts soon.", preferred: Self.juniper.id)?.id == Self.juniper.id)
        // The owner's Hindi pick wins.
        #expect(picker.voice(for: .hindi, text: "नमस्ते", preferred: "supertonic:M1")?.id == "supertonic:M1")
        // An Apple hi-IN pick is kept too.
        #expect(picker.voice(for: .hindi, text: "नमस्ते", preferred: "com.apple.voice.compact.hi-IN.Lekha")?.name == "Lekha")
        #expect(picker.ranked(for: .hindi).prefix(2).map(\.id) == ["supertonic:F1", "supertonic:M1"])
    }

    @Test func withoutSupertonicHindiFallsBackToAppleHindi() {
        let picker = VoicePicker(voices: [Self.juniper] + FakeVoices.withDownloads)
        #expect(picker.voice(for: .hindi, text: "नमस्ते", preferred: "supertonic:F1")?.id == "com.apple.voice.enhanced.hi-IN.Lekha")
        #expect(picker.voice(for: .english, text: "Hello there.", preferred: Self.juniper.id)?.id == Self.juniper.id)
    }

    @Test func hindiVoiceDefaultsToF1WhenInstalled() {
        let installed: @Sendable (VoiceID) -> Bool = { _ in true }
        let missing: @Sendable (VoiceID) -> Bool = { VoiceEngineKind.of($0) == nil }
        #expect(SpeechQueueConfiguration.hindiVoice(chosen: nil, ready: installed) == "supertonic:F1")
        #expect(SpeechQueueConfiguration.hindiVoice(chosen: nil, ready: missing) == nil)
        #expect(SpeechQueueConfiguration.hindiVoice(chosen: "supertonic:M1", ready: installed) == "supertonic:M1")
        #expect(SpeechQueueConfiguration.hindiVoice(chosen: "supertonic:M1", ready: missing) == nil)
        // A leftover English "Hinglish voice" (Juniper, Heart) is not a Hindi pick.
        #expect(SpeechQueueConfiguration.hindiVoice(chosen: PhononSpeechEngine.defaultVoice, ready: installed) == "supertonic:F1")
        #expect(SpeechQueueConfiguration.hindiVoice(chosen: "kokoro:af_heart", ready: installed) == "supertonic:F1")
        // Apple voices the owner picked stay.
        #expect(SpeechQueueConfiguration.hindiVoice(chosen: "com.apple.voice.compact.hi-IN.Lekha", ready: missing)
            == "com.apple.voice.compact.hi-IN.Lekha")

        var s = SettingsSnapshot()
        s.ttsVoiceHinglish = ""
        var c = SpeechQueueConfiguration(settings: s, ready: installed)
        #expect(c.hindiVoice == "supertonic:F1" && c.hinglishVoice == "supertonic:F1")
        c.hindiVoice = "supertonic:M1"
        #expect(c.hinglishVoice == "supertonic:M1")
    }

    @Test func queueSpeaksHindiWithF1AndEnglishWithJuniper() async {
        let engine = FakeEngine(voices: [Self.juniper] + Self.supertonic + FakeVoices.compactOnly)
        let config = SpeechQueueConfiguration(englishVoice: Self.juniper.id, hinglishVoice: Self.juniper.id)
        let queue = SpeechQueue(engine: engine, output: FakeOutput(auto: true), configuration: config)
        _ = await queue.speak("नमस्ते, मैं ओमी हूँ। बताइए, क्या करना है?", language: .hindi).outcome()
        _ = await queue.speak("Your meeting starts soon.", language: .english).outcome()
        let voices = await engine.log.requests.map(\.voice.rawValue)
        #expect(voices.first == "supertonic:F1")
        #expect(voices.last == PhononSpeechEngine.defaultVoice.rawValue)
        #expect(Set(voices.dropLast()) == ["supertonic:F1"])
    }

    // MARK: Router fallbacks

    final class Rig: @unchecked Sendable {
        let phonon = FakeLibraryEngine(.phonon, voices: ["Juniper"])
        let kokoro = FakeLibraryEngine(.kokoro, voices: ["af_heart"])
        let supertonic = FakeLibraryEngine(.supertonic, voices: ["F1", "M1"])
        let apple = FakeEngine(voices: FakeVoices.compactOnly)
        let ready = Mutex<Set<VoiceEngineKind>>([.phonon, .kokoro, .supertonic])
        lazy var router: RoutedSpeechEngine = {
            let rig = self
            return RoutedSpeechEngine(
                routes: [.phonon: phonon, .kokoro: kokoro, .supertonic: supertonic], apple: apple,
                library: VoiceLibrary(root: FileManager.default.temporaryDirectory.appendingPathComponent("omi-none-\(UUID())"), packs: []),
                isReady: { kind in rig.ready.withLock { $0.contains(kind) } },
                appleVoices: { FakeVoices.compactOnly })
        }()
    }

    func speak(_ r: RoutedSpeechEngine, _ text: String, _ voice: VoiceID) async -> Int {
        var n = 0
        do { for try await _ in r.synthesize(SynthesisRequest(text: text, voice: voice)) { n += 1 } } catch {}
        return n
    }

    @Test func hindiFallbackSkipsPhononForAppleHindi() async {
        let rig = Rig()
        rig.ready.withLock { $0.remove(.supertonic) }
        let plan = rig.router.plan(for: "supertonic:F1", text: "नमस्ते")
        #expect(plan.map(\.1.rawValue) == ["com.apple.voice.compact.hi-IN.Lekha"])
        // English text keeps the old chain (Juniper, then Apple English).
        #expect(rig.router.plan(for: "kokoro:af_heart", text: "Hello").map(\.0) == [.kokoro, .phonon, nil])
        #expect(await speak(rig.router, "नमस्ते", "supertonic:F1") > 0)
        #expect(await rig.apple.log.requests.map(\.voice.rawValue) == ["com.apple.voice.compact.hi-IN.Lekha"])
        #expect(rig.phonon.requests.withLock { $0 }.isEmpty)
    }

    @Test func hindiRepliesDoNotUnloadTheEnglishVoice() async {
        let rig = Rig()
        let r = rig.router
        _ = await speak(r, "Hello there.", "kokoro:af_heart")
        _ = await speak(r, "नमस्ते", "supertonic:F1")
        _ = await speak(r, "Hello again.", "kokoro:af_heart")
        #expect(rig.kokoro.unloads.withLock { $0 } == 0, "Kokoro stays loaded across a Hindi reply")
        #expect(rig.supertonic.unloads.withLock { $0 } == 0, "Supertonic stays loaded for the next one")
        _ = await speak(r, "Juniper now.", PhononSpeechEngine.defaultVoice)
        #expect(rig.kokoro.unloads.withLock { $0 } == 1, "switching English voices still unloads")
        #expect(Set(r.loadedEngines) == [.phonon, .supertonic])
    }

    // MARK: Pack updates

    @Test func addedFileFetchesOnlyThatFile() async throws {
        let fx = try LibraryFixture()
        defer { fx.cleanup() }
        let model = try fx.file("model.bin", bytes: 400_000)
        let f1 = try fx.file("voice_styles/F1.json", bytes: 3_000, seed: 1)
        let v1 = fx.pack([model, f1])
        try await VoiceLibrary(root: fx.models, packs: [v1], chunkSize: 64 * 1024).install(v1.id)

        // The catalog gains M1 (as Supertonic did): next launch sees an outdated pack.
        let m1 = try fx.file("voice_styles/M1.json", bytes: 2_500, seed: 9)
        let v2 = fx.pack([model, f1, m1])
        let transport = FlakyTransport()
        let lib = VoiceLibrary(root: fx.models, packs: [v2], transport: transport, chunkSize: 64 * 1024)
        #expect(lib.status(v2.id) == .notDownloaded)
        #expect(lib.isOutdated(v2.id))
        #expect(lib.ensureInstalled(defaults: []) == [v2.id], "outdated packs update at launch")
        #expect(await eventually(timeout: .seconds(5)) { lib.status(v2.id) == .ready })
        #expect(transport.bytes.withLock { $0 } == 2_500, "only the new style was downloaded")
        #expect(!lib.isOutdated(v2.id))
        let dir = lib.directory(for: v2.id)
        #expect(try Data(contentsOf: dir.appendingPathComponent("model.bin")).count == 400_000)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("voice_styles/M1.json").path))
    }

    @Test func defaultPacksInstallUnlessRemovedByTheOwner() async throws {
        let fx = try LibraryFixture()
        defer { fx.cleanup() }
        let pack = fx.pack([try fx.file("a.bin", bytes: 10_000)])
        let other = fx.pack([try fx.file("b.bin", bytes: 10_000)], id: "other-pack")
        let lib = VoiceLibrary(root: fx.models, packs: [pack, other], chunkSize: 64 * 1024)
        #expect(lib.ensureInstalled(defaults: [pack], skip: [pack.id]).isEmpty, "owner removed it")
        #expect(lib.ensureInstalled(defaults: [pack]) == [pack.id], "only the default pack, not every pack")
        #expect(await eventually(timeout: .seconds(5)) { lib.status(pack.id) == .ready })
        #expect(lib.status(other.id) == .notDownloaded)
        #expect(lib.ensureInstalled(defaults: [pack]).isEmpty, "already installed")
    }
}
