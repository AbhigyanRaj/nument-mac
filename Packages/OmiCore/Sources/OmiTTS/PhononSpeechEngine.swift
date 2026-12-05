@preconcurrency import AVFoundation
import Foundation
import OmiFoundation
import PhononTTS

/// Phonon 31M (Gradium, MIT/Apache-2.0): natural voices on the Neural Engine, ~95 MB while speaking,
/// streams 80 ms chunks so speech starts almost at once. Omi's default voice.
public final class PhononSpeechEngine: UnloadableSpeechEngine, @unchecked Sendable {
    public static let defaultVoice = VoiceID("phonon:Juniper")
    /// Everyday voices from the bundle (the fantasy/character voices are left out).
    public static let everydayVoices: [(name: String, gender: VoiceInfo.Gender)] = [
        ("Juniper", .female), ("Miles", .male), ("Harper", .female), ("Hugh", .male), ("Imogen", .female),
        ("Easton", .male), ("Freya", .female), ("Spencer", .male), ("Zoey", .female), ("Russell", .male),
        ("Everly", .female), ("Micah", .male), ("Maeve", .female), ("Preston", .male),
    ]

    public static var modelDirectory: URL { AppPaths.standard.models.appendingPathComponent("phonon-31m-en", isDirectory: true) }
    public static var isInstalled: Bool { isInstalled(at: modelDirectory) }
    /// The Phonon core uses Core ML stateful models (MLState, macOS 15+); on macOS 14 it counts as not installed so
    /// routing falls back to the other voices.
    public static var isSupported: Bool { if #available(macOS 15, *) { true } else { false } }
    public static func isInstalled(at directory: URL) -> Bool { isSupported && PhononModels.isInstalled(at: directory) }
    /// The model's own sampling temperature (bundle.json), the middle of the Expressiveness slider.
    public static let defaultTemperature: Float = 0.3

    private let directory: URL
    private let loader = Mutex<Task<Phonon, any Error>?>(nil)
    /// Expressiveness (sampling temperature) set directly; nil keeps the model default.
    private let temperature = Mutex<Float?>(nil)
    /// Temperature last sent to the model.
    private let appliedTemperature = Mutex<Float?>(nil)

    public init(directory: URL = PhononSpeechEngine.modelDirectory) {
        self.directory = directory
    }

    /// Loads once and keeps the instance (first load after install compiles the models, ~10 s once).
    func model() async throws -> Phonon {
        let task = loader.withLock { current -> Task<Phonon, any Error> in
            if let current { return current }
            let dir = directory
            let t = Task { try await Phonon.load(models: dir, language: .english) }
            current = t
            return t
        }
        do { return try await task.value } catch {
            loader.withLock { $0 = nil }
            throw OmiError(.voiceFailed, underlying: "phonon load: \(error)")
        }
    }

    public func prewarm(voice: VoiceID = PhononSpeechEngine.defaultVoice) async {
        guard let tts = try? await model() else { return }
        try? await select(voice, on: tts)
        _ = try? await tts.synthesize("Okay.")
    }

    public func setExpressiveness(_ value: Float?) { temperature.withLock { $0 = value } }

    public var isLoaded: Bool { loader.withLock { $0 != nil } }

    /// Drops the model (another voice became active). The next request reloads it (compiled once, then fast).
    public func unload() async {
        loader.withLock { $0 = nil }
        appliedTemperature.withLock { $0 = nil }
    }

    private func select(_ voice: VoiceID, options: VoiceOptions = VoiceOptions(), on tts: Phonon) async throws {
        let name = Self.name(of: voice)
        if tts.voice != name, tts.voices.contains(name) { try await tts.setVoice(name) }
        let wanted = VoiceOptions.temperature(expressiveness: options.expressiveness, base: Self.defaultTemperature)
            ?? temperature.withLock({ $0 }) ?? Self.defaultTemperature
        if appliedTemperature.withLock({ $0 }) != wanted {
            try? await tts.setTemperature(wanted)
            appliedTemperature.withLock { $0 = wanted }
        }
    }

    static func name(of voice: VoiceID) -> String {
        let raw = voice.rawValue
        return raw.hasPrefix("phonon:") ? String(raw.dropFirst("phonon:".count)) : "Juniper"
    }

    public func synthesize(_ request: SynthesisRequest) -> AsyncThrowingStream<SpeechAudio, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let tts = try await self.model()
                    try await self.select(request.voice, options: request.options, on: tts)
                    let outFormat = AudioFormatFactory.monoFloat(sampleRate: request.sampleRate)
                    let inFormat = AudioFormatFactory.monoFloat(sampleRate: Phonon.sampleRate)
                    let converter = AVAudioConverter(from: inFormat, to: outFormat)
                    for try await chunk in tts.stream(request.text) {
                        try Task.checkCancellation()
                        guard !chunk.isEmpty, let buffer = Self.convert(chunk, converter, inFormat, outFormat) else { continue }
                        continuation.yield(SpeechAudio(buffer))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error as? OmiError ?? OmiError(.voiceFailed, underlying: "\(error)"))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func availableVoices() -> [VoiceInfo] {
        guard Self.isInstalled else { return [] }
        return Self.everydayVoices.map {
            VoiceInfo(id: VoiceID("phonon:\($0.name)"), name: $0.name, language: "en-US", quality: .premium, gender: $0.gender)
        }
    }

    private static func convert(_ samples: [Float], _ converter: AVAudioConverter?, _ inFormat: AVAudioFormat,
                                _ outFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let input = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return nil }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in input.floatChannelData?[0].update(from: src.baseAddress!, count: samples.count) }
        if inFormat.sampleRate == outFormat.sampleRate { return input }
        guard let converter else { return nil }
        let ratio = outFormat.sampleRate / inFormat.sampleRate
        guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: AVAudioFrameCount(Double(samples.count) * ratio) + 64)
        else { return nil }
        var fed = false
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return input
        }
        return err == nil ? out : nil
    }
}
