import Foundation
import OmiFoundation
import Synchronization

/// Routes each voice to its engine by id prefix ("phonon:", "kokoro:", "pocket:", "supertonic:", else Apple).
/// One active voice at a time: switching to another engine unloads the previous one; downloaded engines also
/// unload after 5 idle minutes.
///
/// Fallback: a voice whose pack is missing, or whose engine fails before any audio, is spoken with Phonon
/// Juniper instead, and if that fails too, with the best Apple voice. Audio already played is never repeated.
public final class RoutedSpeechEngine: SpeechEngine, @unchecked Sendable {
    public let phonon: PhononSpeechEngine?
    public let library: VoiceLibrary
    private let routes: [VoiceEngineKind: any UnloadableSpeechEngine]
    private let apple: any SpeechEngine
    private let isReady: @Sendable (VoiceEngineKind) -> Bool
    private let fallbackVoice: VoiceID
    private let appleVoices: @Sendable () -> [VoiceInfo]
    /// The non-Apple engine that spoke last.
    private let active = Mutex<VoiceEngineKind?>(nil)

    /// The app's router: Phonon, the voice library's engines, Apple.
    public convenience init(phonon: PhononSpeechEngine = PhononSpeechEngine(), apple: AppleSpeechEngine = AppleSpeechEngine(),
                            library: VoiceLibrary = .shared) {
        let routes: [VoiceEngineKind: any UnloadableSpeechEngine] = [
            .phonon: phonon,
            .kokoro: KokoroSpeechEngine(library: library),
            .pocket: PocketSpeechEngine(library: library),
            .supertonic: SupertonicSpeechEngine(library: library),
        ]
        self.init(
            routes: routes, apple: apple, library: library,
            isReady: { kind in
                kind == .phonon ? PhononSpeechEngine.isInstalled
                    : library.packs.first { $0.engine == kind }.map { library.isReady($0.id) } ?? false
            },
            appleVoices: { AppleSpeechEngine.installedVoices() })
        warmUpNewDownloads()
    }

    /// Right after a pack finishes downloading, load it once so Core ML compiles it for this Mac (Kokoro: about
    /// a minute, once) while the owner is still in Settings, then drop it again unless it's the active voice.
    private func warmUpNewDownloads() {
        let library = library
        Task.detached(priority: .utility) { [weak self] in
            for await event in library.events() where event.status == .ready {
                guard let self, let pack = library.pack(event.pack), let engine = self.routes[pack.engine],
                      let voice = pack.voices.first?.id
                else { continue }
                do { for try await _ in engine.synthesize(SynthesisRequest(text: "Okay.", voice: voice)) {} } catch {}
                if self.active.withLock({ $0 }) != pack.engine { await engine.unload() }
            }
        }
    }

    /// Testable core: any engines, any readiness rule.
    init(routes: [VoiceEngineKind: any UnloadableSpeechEngine], apple: any SpeechEngine, library: VoiceLibrary,
         isReady: @escaping @Sendable (VoiceEngineKind) -> Bool,
         fallbackVoice: VoiceID = PhononSpeechEngine.defaultVoice,
         appleVoices: (@Sendable () -> [VoiceInfo])? = nil) {
        self.routes = routes
        self.apple = apple
        self.library = library
        self.isReady = isReady
        self.fallbackVoice = fallbackVoice
        self.appleVoices = appleVoices ?? { apple.availableVoices() }
        self.phonon = routes[.phonon] as? PhononSpeechEngine
    }

    public func availableVoices() -> [VoiceInfo] {
        let downloaded = VoiceEngineKind.allCases.filter { $0 != .phonon && isReady($0) }.flatMap { routes[$0]?.availableVoices() ?? [] }
        return (routes[.phonon]?.availableVoices() ?? []) + downloaded + apple.availableVoices()
    }

    /// The engine kinds a request tries, in order (the requested one first when ready). Devanagari text skips
    /// Phonon (English only) and falls back to Apple's best hi-IN voice.
    func plan(for voice: VoiceID, text: String = "") -> [(VoiceEngineKind?, VoiceID)] {
        var steps: [(VoiceEngineKind?, VoiceID)] = []
        let kind = VoiceEngineKind.of(voice)
        let hindi = SpeechText.containsDevanagari(text)
        if let kind {
            if routes[kind] != nil, isReady(kind) { steps.append((kind, voice)) }
            if !hindi, kind != .phonon || voice != fallbackVoice, routes[.phonon] != nil, isReady(.phonon) {
                steps.append((.phonon, fallbackVoice))
            }
        } else {
            steps.append((nil, voice))
        }
        if let appleVoice = bestAppleVoice(hindi: hindi), kind != nil { steps.append((nil, appleVoice)) }
        return steps
    }

    private func bestAppleVoice(hindi: Bool = false) -> VoiceID? {
        let language: SpokenLanguage = hindi ? .hindi : .english
        return VoicePicker(voices: appleVoices().filter { !$0.isLowFidelity }).voice(for: language)?.id
            ?? VoicePicker(voices: appleVoices()).voice(for: language)?.id
    }

    public func synthesize(_ request: SynthesisRequest) -> AsyncThrowingStream<SpeechAudio, any Error> {
        let steps = plan(for: request.voice, text: request.text)
        return AsyncThrowingStream { continuation in
            let task = Task {
                var lastError: (any Error)?
                for (kind, voice) in steps {
                    if Task.isCancelled { break }
                    let engine: any SpeechEngine = kind.flatMap { routes[$0] } ?? apple
                    if let kind { await self.activate(kind) }
                    var req = request
                    req.voice = voice
                    var sent = false
                    do {
                        for try await audio in engine.synthesize(req) {
                            sent = true
                            continuation.yield(audio)
                        }
                        if sent || Task.isCancelled || request.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            continuation.finish()
                            return
                        }
                        lastError = OmiError(.voiceFailed, underlying: "\(voice.rawValue) produced no audio")
                    } catch {
                        lastError = error
                        if sent || Task.isCancelled {
                            // Part of the line already played: don't start it over in another voice.
                            continuation.finish(throwing: error)
                            return
                        }
                        Log.event(.tts, "tts_voice_fallback", ["from": .identifier(voice.rawValue)], level: .notice)
                    }
                }
                if Task.isCancelled { continuation.finish(); return }
                continuation.finish(throwing: lastError ?? OmiError(.voiceFailed, underlying: "no voice available"))
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Supertonic is the Hindi voice and costs about 10 MB in Omi (its weights live with the Neural Engine
    /// service), so it stays loaded next to the English voice: a Hindi reply between two English ones reloads nothing.
    static let companions: Set<VoiceEngineKind> = [.supertonic]

    /// Makes `kind` the active engine; the previously active one is unloaded (one English model in memory at a
    /// time). Companion engines neither unload others nor get unloaded by a switch.
    private func activate(_ kind: VoiceEngineKind) async {
        guard !Self.companions.contains(kind) else { return }
        let previous = active.withLock { current -> VoiceEngineKind? in
            defer { current = kind }
            return current == kind ? nil : current
        }
        if let previous, let engine = routes[previous] { await engine.unload() }
    }

    /// Loads and warms the voice's engine (app start, voice switch).
    public func prewarm(voice: VoiceID) async {
        guard let (kind, v) = plan(for: voice).first else { return }
        guard let kind, let engine = routes[kind] else {
            if let a = apple as? AppleSpeechEngine { await a.prewarm(voice: v) }
            return
        }
        await activate(kind)
        if let p = engine as? PhononSpeechEngine {
            await p.prewarm(voice: v)
        } else {
            do { for try await _ in engine.synthesize(SynthesisRequest(text: "Okay.", voice: v)) {} } catch {}
        }
    }

    /// Which engine kinds currently hold a model in memory (diagnostics, tests).
    public var loadedEngines: [VoiceEngineKind] { VoiceEngineKind.allCases.filter { routes[$0]?.isLoaded == true } }
}
