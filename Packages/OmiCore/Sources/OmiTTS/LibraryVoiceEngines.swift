@preconcurrency import AVFoundation
@preconcurrency import CoreML
import FluidAudio
import Foundation
import OmiFoundation

/// An engine whose model can be dropped from memory (voice switched away, pack deleted, idle).
public protocol UnloadableSpeechEngine: SpeechEngine {
    func unload() async
    var isLoaded: Bool { get }
}

/// FluidAudio must never fetch anything itself: every file comes from `VoiceLibrary`'s pinned, checksummed
/// download. Pointing its registry at an unroutable host turns a missing file into an error (and a fallback).
enum FluidAudioOffline {
    static let installed: Void = { ModelRegistry.baseURL = "https://omi-offline.invalid" }()
}

/// Shared shape of the downloadable-voice engines: readiness from the library, lazy load + idle unload,
/// the crash guard around synthesis, and conversion to the speech node's rate.
public class LibraryVoiceEngine<Model: Sendable>: @unchecked Sendable {
    public let library: VoiceLibrary
    public let pack: VoicePack
    let model: LazyModel<Model>

    init(library: VoiceLibrary, pack: VoicePack, idleTimeout: Duration,
         load: @escaping @Sendable (URL) async throws -> Model, release: @escaping @Sendable (Model) async -> Void) {
        _ = FluidAudioOffline.installed
        self.library = library
        self.pack = pack
        let dir = library.directory(for: pack.id)
        model = LazyModel(idleTimeout: idleTimeout, load: { try await load(dir) }, release: release)
        let id = pack.id
        library.onRemoval { [weak model] removed in
            if removed == id { await model?.unload() }
        }
    }

    public var isLoaded: Bool { model.isLoaded }
    public func unload() async { await model.unload() }

    public func availableVoices() -> [VoiceInfo] {
        guard library.isReady(pack.id) else { return [] }
        return pack.voices.map(\.info)
    }

    /// Runs `body` with the loaded model inside the crash guard and streams what it yields.
    func stream(_ request: SynthesisRequest,
                _ body: @escaping @Sendable (Model, SynthesisRequest, @Sendable (SpeechAudio) -> Void) async throws -> Void)
        -> AsyncThrowingStream<SpeechAudio, any Error>
    {
        let library = library, pack = pack, model = model
        return AsyncThrowingStream { continuation in
            let task = Task {
                guard library.isReady(pack.id) else {
                    continuation.finish(throwing: OmiError(.voiceFailed, underlying: "\(pack.id) not installed"))
                    return
                }
                library.beginSynthesis(pack.id)
                defer { library.endSynthesis(pack.id) }
                do {
                    let m = try await model.acquire()
                    defer { model.done() }
                    try await body(m, request) { continuation.yield($0) }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error as? OmiError ?? OmiError(.voiceFailed, underlying: "\(pack.id): \(error)"))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - Kokoro-82M

/// Kokoro-82M through FluidAudio's Core ML port (7 graphs, Neural Engine + GPU) with its Misaki-lexicon G2P and a
/// BART fallback for unknown words (says "Hmm" right, unlike espeak). Renders a sentence at a time.
public final class KokoroSpeechEngine: LibraryVoiceEngine<KokoroAneManager>, UnloadableSpeechEngine, @unchecked Sendable {
    public init(library: VoiceLibrary = .shared, idleTimeout: Duration = .seconds(300),
                computeUnits: KokoroAneComputeUnits = .default) {
        let voices = VoiceCatalog.kokoro.voices.map(\.modelVoice)
        super.init(
            library: library, pack: library.pack(VoiceCatalog.kokoro.id) ?? VoiceCatalog.kokoro, idleTimeout: idleTimeout,
            load: { dir in
                try KokoroSpeechEngine.prepareVoicePacks(voices, in: dir)
                let m = KokoroAneManager(variant: .english, directory: dir, computeUnits: computeUnits)
                try await m.initialize(preloadVoices: Set(voices))
                return m
            },
            release: { await $0.cleanup() })
    }

    /// Upstream ships only af_heart as a ready `.bin`; other voices come as checksummed JSON in `voices/` and are
    /// converted once here, exactly as FluidAudio would after fetching them.
    static func prepareVoicePacks(_ voices: [String], in dir: URL) throws {
        let root = dir.appendingPathComponent("kokoro-82m-coreml", isDirectory: true)
        for v in voices {
            let bin = root.appendingPathComponent("ANE/\(v).bin")
            let json = root.appendingPathComponent("voices/\(v).json")
            guard !FileManager.default.fileExists(atPath: bin.path), FileManager.default.fileExists(atPath: json.path)
            else { continue }
            let pack = try KokoroAneVoicePack.load(fromJSON: Data(contentsOf: json))
            try pack.binaryData.write(to: bin, options: .atomic)
        }
    }

    public func synthesize(_ request: SynthesisRequest) -> AsyncThrowingStream<SpeechAudio, any Error> {
        let voice = LibraryVoice.modelVoice(of: request.voice, default: "af_heart")
        return stream(request) { m, req, yield in
            let resampler = PCMResampler(from: Double(KokoroAneConstants.sampleRate), to: req.sampleRate)
            for sentence in SentenceSplitter.split(req.text) {
                try Task.checkCancellation()
                let result = try await m.synthesizeDetailed(text: sentence, voice: voice)
                try Task.checkCancellation()
                if let buffer = resampler.convert(result.samples) { yield(SpeechAudio(buffer)) }
            }
        }
    }

    public func prewarm(voice: VoiceID) async {
        do { for try await _ in synthesize(SynthesisRequest(text: "Okay.", voice: voice)) {} } catch {}
    }
}

// MARK: - Pocket TTS

/// Kyutai Pocket TTS (100M) through FluidAudio's Core ML port: streams 80 ms frames as they're generated.
public final class PocketSpeechEngine: LibraryVoiceEngine<PocketTtsManager>, UnloadableSpeechEngine, @unchecked Sendable {
    /// M1: GPU + CPU beats the default ANE routing (first audio 162 vs 257 ms, same RTF 0.69, measured on the Air)
    /// and avoids the M1-family ANE abort in `flow_decoder_fused` (FluidAudio #881). Newer chips keep the default.
    public static var defaultComputeUnits: PocketTtsComputeUnits {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
        return String(cString: buf).contains("M1") ? .avoidNeuralEngine : .default
    }

    public init(library: VoiceLibrary = .shared, idleTimeout: Duration = .seconds(300),
                computeUnits: PocketTtsComputeUnits = PocketSpeechEngine.defaultComputeUnits) {
        super.init(
            library: library, pack: library.pack(VoiceCatalog.pocket.id) ?? VoiceCatalog.pocket, idleTimeout: idleTimeout,
            load: { dir in
                let m = PocketTtsManager(defaultVoice: "alba", language: .english, directory: dir, computeUnits: computeUnits)
                try await m.initialize()
                return m
            },
            release: { await $0.cleanup() })
    }

    public func synthesize(_ request: SynthesisRequest) -> AsyncThrowingStream<SpeechAudio, any Error> {
        let voice = LibraryVoice.modelVoice(of: request.voice, default: "alba")
        let temperature = VoiceOptions.temperature(
            expressiveness: request.options.expressiveness, base: PocketTtsLanguage.english.defaultTemperature)
        return stream(request) { m, req, yield in
            let resampler = PCMResampler(from: Double(PocketTtsConstants.audioSampleRate), to: req.sampleRate)
            let frames = try await m.synthesizeStreaming(text: req.text, voice: voice, temperature: temperature)
            // Two frames (160 ms) per buffer: fewer scheduling hops, first audio still early.
            var pending: [Float] = []
            for try await frame in frames {
                try Task.checkCancellation()
                pending += frame.samples
                if pending.count >= 2 * PocketTtsConstants.samplesPerFrame {
                    if let b = resampler.convert(pending) { yield(SpeechAudio(b)) }
                    pending.removeAll(keepingCapacity: true)
                }
            }
            if let b = resampler.convert(pending) { yield(SpeechAudio(b)) }
        }
    }

    public func prewarm(voice: VoiceID) async {
        do { for try await _ in synthesize(SynthesisRequest(text: "Okay.", voice: voice)) {} } catch {}
    }
}

// MARK: - Supertonic 3

/// Supertone's Supertonic 3 through FluidAudio's Core ML port (ANE, int4 vector estimator). No streaming inside
/// a sentence; "Quality vs speed" sets the flow-matching steps.
public final class SupertonicSpeechEngine: LibraryVoiceEngine<SupertonicSpeechEngine.Loaded>, UnloadableSpeechEngine, @unchecked Sendable {
    public struct Loaded: Sendable {
        let manager: Supertonic3Manager
        let styles: [String: Supertonic3VoiceStyle]
    }

    /// Upstream's default; even 8 steps start in ~0.15 s on the M1, so "Best" is the default.
    public static let defaultSteps = 8
    public static let stepRange = 2...8

    public init(library: VoiceLibrary = .shared, idleTimeout: Duration = .seconds(300)) {
        let voices = VoiceCatalog.supertonic.voices.map(\.modelVoice)
        super.init(
            library: library, pack: library.pack(VoiceCatalog.supertonic.id) ?? VoiceCatalog.supertonic,
            idleTimeout: idleTimeout,
            load: { dir in
                let m = Supertonic3Manager(directory: dir)
                try await m.initialize()
                // One missing style (a pack installed before M1 was added) must not take the others down.
                var styles: [String: Supertonic3VoiceStyle] = [:]
                var lastError: (any Error)?
                for v in voices {
                    guard let voice = Supertonic3Voice(name: v) else { continue }
                    do { styles[v] = try await Supertonic3ResourceDownloader.loadVoiceStyle(voice, directory: dir) }
                    catch { lastError = error }
                }
                if styles.isEmpty, let lastError { throw lastError }
                return Loaded(manager: m, styles: styles)
            },
            release: { await $0.manager.cleanup() })
    }

    /// Supertonic's language code for one sentence: Hindi when it has any Devanagari ("मीटिंग Google पर है"),
    /// otherwise English. Roman Hinglish stays "en" (the Hindi front end only reads Devanagari).
    public static func language(for text: String) -> String {
        SpeechText.containsDevanagari(text) ? "hi" : "en"
    }

    public func synthesize(_ request: SynthesisRequest) -> AsyncThrowingStream<SpeechAudio, any Error> {
        let voice = LibraryVoice.modelVoice(of: request.voice, default: "F1")
        let steps = min(max(request.options.qualitySteps ?? Self.defaultSteps, Self.stepRange.lowerBound), Self.stepRange.upperBound)
        return stream(request) { loaded, req, yield in
            guard let style = loaded.styles[voice] ?? loaded.styles["F1"] ?? loaded.styles.values.first else {
                throw OmiError(.voiceFailed, underlying: "supertonic style \(voice) missing")
            }
            let resampler = PCMResampler(from: Double(Supertonic3Constants.sampleRate), to: req.sampleRate)
            for sentence in SentenceSplitter.split(req.text) {
                try Task.checkCancellation()
                let out = try await loaded.manager.synthesize(
                    text: sentence, language: Self.language(for: sentence), style: style, totalSteps: steps, speed: 1.0)
                try Task.checkCancellation()
                if let b = resampler.convert(out.samples) { yield(SpeechAudio(b)) }
            }
        }
    }

    public func prewarm(voice: VoiceID) async {
        do { for try await _ in synthesize(SynthesisRequest(text: "Okay.", voice: voice)) {} } catch {}
    }
}

extension LibraryVoice {
    /// "af_heart" from "kokoro:af_heart"; `fallback` for ids from another engine.
    static func modelVoice(of id: VoiceID, default fallback: String) -> String {
        let raw = id.rawValue
        guard let colon = raw.firstIndex(of: ":") else { return fallback }
        let name = String(raw[raw.index(after: colon)...])
        return name.isEmpty ? fallback : name
    }
}
