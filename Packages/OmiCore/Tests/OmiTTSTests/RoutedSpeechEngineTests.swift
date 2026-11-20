import Foundation
import OmiFoundation
import Synchronization
import Testing
@testable import OmiTTS

/// An unloadable fake: yields `buffers` buffers, or fails before/after the first one.
final class FakeLibraryEngine: UnloadableSpeechEngine, @unchecked Sendable {
    enum Mode { case ok, failBeforeAudio, failAfterAudio }
    let kind: VoiceEngineKind
    let mode: Mutex<Mode>
    let requests = Mutex<[VoiceID]>([])
    let unloads = Mutex(0)
    let loaded = Mutex(false)
    let voices: [VoiceInfo]

    init(_ kind: VoiceEngineKind, mode: Mode = .ok, voices: [String]) {
        self.kind = kind
        self.mode = Mutex(mode)
        self.voices = voices.map { VoiceInfo(id: VoiceID("\(kind.rawValue):\($0)"), name: $0, language: "en-US", quality: .premium) }
    }

    var isLoaded: Bool { loaded.withLock { $0 } }
    func unload() async {
        unloads.withLock { $0 += 1 }
        loaded.withLock { $0 = false }
    }
    func availableVoices() -> [VoiceInfo] { voices }

    func synthesize(_ request: SynthesisRequest) -> AsyncThrowingStream<SpeechAudio, any Error> {
        requests.withLock { $0.append(request.voice) }
        loaded.withLock { $0 = true }
        let mode = self.mode.withLock { $0 }
        return AsyncThrowingStream { c in
            if mode == .failBeforeAudio { c.finish(throwing: OmiError(.voiceFailed, underlying: "fake")); return }
            if let b = FakeEngine.buffer(value: 1, frames: 100, rate: request.sampleRate) { c.yield(SpeechAudio(b)) }
            if mode == .failAfterAudio { c.finish(throwing: OmiError(.voiceFailed, underlying: "fake late")); return }
            c.finish()
        }
    }
}

@Suite struct RoutedSpeechEngineTests {
    final class Rig: @unchecked Sendable {
        let phonon = FakeLibraryEngine(.phonon, voices: ["Juniper"])
        let kokoro = FakeLibraryEngine(.kokoro, voices: ["af_heart", "af_bella"])
        let pocket = FakeLibraryEngine(.pocket, voices: ["alba"])
        let apple = FakeEngine(voices: FakeVoices.compactOnly)
        let ready = Mutex<Set<VoiceEngineKind>>([.phonon, .kokoro, .pocket])
        var router: RoutedSpeechEngine {
            let rig = self
            return RoutedSpeechEngine(
                routes: [.phonon: phonon, .kokoro: kokoro, .pocket: pocket], apple: apple,
                library: VoiceLibrary(root: FileManager.default.temporaryDirectory.appendingPathComponent("omi-none-\(UUID())"), packs: []),
                isReady: { kind in rig.ready.withLock { $0.contains(kind) } })
        }
    }

    func speak(_ r: RoutedSpeechEngine, _ voice: VoiceID) async -> (buffers: Int, error: (any Error)?) {
        var n = 0
        do {
            for try await _ in r.synthesize(SynthesisRequest(text: "Hello there.", voice: voice)) { n += 1 }
            return (n, nil)
        } catch { return (n, error) }
    }

    @Test func routesByPrefix() async {
        let rig = Rig()
        let r = rig.router
        _ = await speak(r, "kokoro:af_heart")
        _ = await speak(r, "pocket:alba")
        _ = await speak(r, "phonon:Miles")
        #expect(rig.kokoro.requests.withLock { $0 } == ["kokoro:af_heart"])
        #expect(rig.pocket.requests.withLock { $0 } == ["pocket:alba"])
        #expect(rig.phonon.requests.withLock { $0 } == ["phonon:Miles"])
        let appleVoice = FakeVoices.compactOnly[0].id
        _ = await speak(r, appleVoice)
        #expect(await rig.apple.log.requests.map(\.voice) == [appleVoice])
    }

    @Test func missingPackFallsBackToJuniper() async {
        let rig = Rig()
        rig.ready.withLock { $0.remove(.kokoro) }
        let (n, err) = await speak(rig.router, "kokoro:af_heart")
        #expect(err == nil && n == 1)
        #expect(rig.kokoro.requests.withLock { $0 }.isEmpty)
        #expect(rig.phonon.requests.withLock { $0 } == [PhononSpeechEngine.defaultVoice])
    }

    @Test func failureBeforeAudioFallsBackToJuniperThenApple() async {
        let rig = Rig()
        rig.kokoro.mode.withLock { $0 = .failBeforeAudio }
        var (n, err) = await speak(rig.router, "kokoro:af_bella")
        #expect(err == nil && n == 1)
        #expect(rig.phonon.requests.withLock { $0 } == [PhononSpeechEngine.defaultVoice])

        rig.phonon.mode.withLock { $0 = .failBeforeAudio }
        (n, err) = await speak(rig.router, "kokoro:af_bella")
        #expect(err == nil && n > 0)
        #expect(await rig.apple.log.count == 1, "Apple spoke last")
    }

    @Test func noPhononMeansStraightToApple() async {
        let rig = Rig()
        rig.ready.withLock { $0 = [] }
        let (n, err) = await speak(rig.router, "pocket:alba")
        #expect(err == nil && n > 0)
        #expect(rig.phonon.requests.withLock { $0 }.isEmpty)
        #expect(await rig.apple.log.count == 1)
    }

    @Test func failureAfterAudioDoesNotRepeatTheLine() async {
        let rig = Rig()
        rig.pocket.mode.withLock { $0 = .failAfterAudio }
        let (n, err) = await speak(rig.router, "pocket:alba")
        #expect(n == 1 && err != nil)
        #expect(rig.phonon.requests.withLock { $0 }.isEmpty)
    }

    @Test func switchingVoicesUnloadsThePreviousEngine() async {
        let rig = Rig()
        let r = rig.router
        _ = await speak(r, "kokoro:af_heart")
        _ = await speak(r, "kokoro:af_bella")
        #expect(rig.kokoro.unloads.withLock { $0 } == 0, "same engine stays loaded")
        _ = await speak(r, "pocket:alba")
        #expect(rig.kokoro.unloads.withLock { $0 } == 1)
        #expect(r.loadedEngines == [.pocket])
    }

    @Test func listsOnlyReadyVoices() {
        let rig = Rig()
        rig.ready.withLock { $0.remove(.pocket) }
        let ids = rig.router.availableVoices().map(\.id.rawValue)
        #expect(ids.contains("kokoro:af_heart") && ids.contains("phonon:Juniper"))
        #expect(!ids.contains("pocket:alba"))
    }

    @Test func missingLibraryVoicePicksJuniper() {
        let voices = ["Easton", "Juniper"].map { VoiceInfo(id: VoiceID("phonon:\($0)"), name: $0, language: "en-US", quality: .premium) }
        let picker = VoicePicker(voices: voices)
        #expect(picker.voice(for: .english, preferred: "kokoro:af_heart")?.name == "Juniper")
        #expect(picker.voice(for: .english, preferred: "phonon:Easton")?.name == "Easton")
    }

    @Test func queuePassesPerEngineOptions() async throws {
        var s = SettingsSnapshot()
        s.voiceSupertonicSteps = 3
        s.voicePhononExpressiveness = 0.8
        let c = SpeechQueueConfiguration(settings: s)
        #expect(c.options(for: "supertonic:F1").qualitySteps == 3)
        #expect(c.options(for: "phonon:Juniper").expressiveness == 0.8)
        #expect(c.options(for: "com.apple.voice.premium.en-US.Ava") == VoiceOptions())
    }
}
