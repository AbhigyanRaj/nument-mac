@preconcurrency import AVFoundation
import Foundation
import OmiAudio
import OmiFoundation

/// Apple voices through `AVSpeechSynthesizer.write(_:toBufferCallback:)` (Step 10.2, spike decision: the
/// default engine; ~80–90 ms to the first buffer warm on the M1). Never calls `speak()`: buffers go through
/// our audio engine so echo cancellation sees them.
public final class AppleSpeechEngine: SpeechEngine {
    /// Locales Omi offers (spike: en-IN, en-US, en-GB, hi-IN).
    public static let supportedLanguages = ["en-IN", "en-US", "en-GB", "hi-IN"]

    /// Abort when the voice produces nothing within this time (missing voice asset, stuck daemon).
    public let firstBufferTimeout: Duration

    public init(firstBufferTimeout: Duration = .seconds(5)) {
        self.firstBufferTimeout = firstBufferTimeout
    }

    public func availableVoices() -> [VoiceInfo] {
        Self.installedVoices(languages: Self.supportedLanguages)
    }

    /// Installed voices for `languages` (all languages when nil), including novelty/low-fidelity ones
    /// (the picker filters them).
    public static func installedVoices(languages: [String]? = supportedLanguages) -> [VoiceInfo] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { voice in languages.map { $0.contains(voice.language) } ?? true }
            .map(Self.info(for:))
    }

    static func info(for voice: AVSpeechSynthesisVoice) -> VoiceInfo {
        let quality: VoiceQuality
        switch voice.quality {
        case .premium: quality = .premium
        case .enhanced: quality = .enhanced
        default: quality = .standard
        }
        let gender: VoiceInfo.Gender
        switch voice.gender {
        case .female: gender = .female
        case .male: gender = .male
        default: gender = .unspecified
        }
        return VoiceInfo(
            id: VoiceID(voice.identifier), name: voice.name, language: voice.language, quality: quality,
            gender: gender, isNovelty: voice.voiceTraits.contains(.isNoveltyVoice),
            isPersonal: voice.voiceTraits.contains(.isPersonalVoice))
    }

    /// `AVSpeechUtterance.rate` for a speed multiplier (1.0 = the voice's default rate).
    public static func utteranceRate(multiplier: Double) -> Float {
        let rate = AVSpeechUtteranceDefaultSpeechRate * Float(max(0.5, min(multiplier, 2)))
        return min(max(rate, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
    }

    public func synthesize(_ request: SynthesisRequest) -> AsyncThrowingStream<SpeechAudio, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: SpeechAudio.self, throwing: (any Error).self)
        let job = AppleSynthesisJob(request: request, continuation: continuation)
        continuation.onTermination = { _ in job.cancel() }
        job.start(timeout: firstBufferTimeout)
        return stream
    }

    /// Renders a short phrase and discards it: the first `write` in a process takes 0.15–2.6 s (spike).
    /// Call at app launch / session start.
    public func prewarm(voice: VoiceID) async {
        do {
            for try await _ in synthesize(SynthesisRequest(text: "Okay.", voice: voice, rate: 1, sampleRate: 48_000)) {}
        } catch {
            Log.event(.tts, "tts_prewarm_failed", level: .notice)
        }
    }
}

/// One `write` call: owns the synthesizer and a streaming converter from the voice's format to ours.
///
/// `@unchecked Sendable`: every mutable field is behind `lock`; AVFoundation calls the buffer
/// callback serially on its own queue.
private final class AppleSynthesisJob: @unchecked Sendable {
    private struct State {
        var synthesizer: AVSpeechSynthesizer?
        var converter: AVAudioConverter?
        var finished = false
        var sawAudio = false
    }

    private let request: SynthesisRequest
    private let continuation: AsyncThrowingStream<SpeechAudio, any Error>.Continuation
    private let outputFormat: AVAudioFormat
    private let lock = NSLock()
    private var state = State()

    private func withState<T>(_ body: (inout State) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&state)
    }

    init(request: SynthesisRequest, continuation: AsyncThrowingStream<SpeechAudio, any Error>.Continuation) {
        self.request = request
        self.continuation = continuation
        self.outputFormat = AudioFormatFactory.monoFloat(sampleRate: request.sampleRate)
    }

    /// Speech is on the critical path: start synthesis at user-interactive QoS.
    static let queue = DispatchQueue(label: "omi.tts.apple", qos: .userInteractive)

    func start(timeout: Duration) {
        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            finish(error: nil)
            return
        }
        Self.queue.async { [self] in
            guard let voice = AVSpeechSynthesisVoice(identifier: request.voice.rawValue) else {
                finish(error: OmiError(.voiceFailed, underlying: "voice not installed", context: ["voice": request.voice.rawValue]))
                return
            }
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = voice
            utterance.rate = AppleSpeechEngine.utteranceRate(multiplier: request.rate)
            let synthesizer = AVSpeechSynthesizer()
            // Cancelled before we got here: don't start (and don't keep the synthesizer alive).
            let proceed = withState { s -> Bool in
                guard !s.finished else { return false }
                s.synthesizer = synthesizer
                return true
            }
            guard proceed else { return }
            synthesizer.write(utterance) { [self] buffer in
                self.receive(buffer)
            }
        }
        let deadline = DispatchTime.now() + .milliseconds(Int(timeout.milliseconds))
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: deadline) { [weak self] in
            guard let self else { return }
            let stuck = self.withState { !$0.finished && !$0.sawAudio }
            if stuck {
                self.finish(error: OmiError(.voiceFailed, underlying: "no audio from voice", context: ["voice": self.request.voice.rawValue]))
            }
        }
    }

    func cancel() {
        let synthesizer = withState { s -> AVSpeechSynthesizer? in
            guard !s.finished else { return nil }
            s.finished = true
            defer { s.synthesizer = nil }
            return s.synthesizer
        }
        synthesizer?.stopSpeaking(at: .immediate)
    }

    private func receive(_ buffer: AVAudioBuffer) {
        guard let pcm = buffer as? AVAudioPCMBuffer else { return }
        if pcm.frameLength == 0 {
            // End of the utterance: flush the resampler's tail.
            if let tail = convert(nil) { continuation.yield(SpeechAudio(tail)) }
            finish(error: nil)
            return
        }
        guard !withState({ $0.finished }) else { return }
        withState { $0.sawAudio = true }
        if let out = convert(pcm), out.frameLength > 0 {
            continuation.yield(SpeechAudio(out))
        }
    }

    /// Streaming conversion: one converter per job keeps resampler state across buffers (no clicks).
    /// `input == nil` flushes.
    private func convert(_ input: AVAudioPCMBuffer?) -> AVAudioPCMBuffer? {
        withState { s -> AVAudioPCMBuffer? in
            if s.converter == nil {
                guard let input else { return nil }
                s.converter = AVAudioConverter(from: input.format, to: outputFormat)
                // No priming: output starts with the first input buffer instead of waiting for look-ahead.
                s.converter?.primeMethod = .none
            }
            guard let converter = s.converter else { return nil }
            let inFrames = Double(input?.frameLength ?? 0)
            let inRate = input?.format.sampleRate ?? converter.inputFormat.sampleRate
            let capacity = AVAudioFrameCount((inFrames * outputFormat.sampleRate / inRate).rounded(.up)) + 2_048
            guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return nil }
            let feed = StreamFeed(input)
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, outStatus in feed.next(outStatus) }
            if status == .error {
                Log.event(.tts, "tts_convert_failed", level: .error)
                return nil
            }
            return out
        }
    }

    private func finish(error: (any Error)?) {
        let (first, synthesizer) = withState { s -> (Bool, AVSpeechSynthesizer?) in
            guard !s.finished else { return (false, nil) }
            s.finished = true
            defer { s.synthesizer = nil }
            return (true, s.synthesizer)
        }
        guard first else { return }
        if error != nil { synthesizer?.stopSpeaking(at: .immediate) }
        if let error { continuation.finish(throwing: error) } else { continuation.finish() }
    }

    /// Hands the converter one buffer, then "no data now" (keeps state) — or end of stream when flushing.
    private final class StreamFeed: @unchecked Sendable {
        // @unchecked: used synchronously within one `convert` call.
        private let buffer: AVAudioPCMBuffer?
        private var given = false
        init(_ buffer: AVAudioPCMBuffer?) { self.buffer = buffer }

        func next(_ status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            guard let buffer else {
                status.pointee = .endOfStream
                return nil
            }
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return buffer
        }
    }
}

/// Adapts the shared `SpeechPlayer` (OmiAudio) to `SpeechOutput`.
public struct SpeechPlayerOutput: SpeechOutput {
    public let player: SpeechPlayer

    public init(player: SpeechPlayer) {
        self.player = player
    }

    public var events: AsyncStream<SpeechPlaybackEvent> { player.events }

    public func enqueue(_ audio: SpeechAudio) async throws -> Int {
        try await Self.enqueue(audio, on: player)
    }

    @AudioActor private static func enqueue(_ audio: SpeechAudio, on player: SpeechPlayer) throws(OmiError) -> Int {
        try player.enqueue(audio.buffer)
    }

    public func stop(fadeMs: Int) async {
        await player.stop(fadeMs: fadeMs)
    }

    public func sampleRate() async -> Double {
        await Self.rate(of: player)
    }

    @AudioActor private static func rate(of player: SpeechPlayer) -> Double { player.format.sampleRate }
}
