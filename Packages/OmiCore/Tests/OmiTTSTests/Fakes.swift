@preconcurrency import AVFoundation
import Foundation
import OmiAudio
import OmiFoundation
@testable import OmiTTS

/// Records synthesis requests.
actor RequestLog {
    private(set) var requests: [SynthesisRequest] = []
    func add(_ r: SynthesisRequest) -> Int {
        requests.append(r)
        return requests.count
    }
    var count: Int { requests.count }
    var texts: [String] { requests.map(\.text) }
}

/// Produces `buffersPerChunk` buffers per request. Every sample of request k's buffers equals k (1-based), so
/// the fake output can tell chunks (and silent gaps = 0) apart.
struct FakeEngine: SpeechEngine {
    let log = RequestLog()
    var buffersPerChunk = 2
    var framesPerBuffer = 1_000
    var delay: Duration = .zero
    var voices: [VoiceInfo] = FakeVoices.compactOnly

    func availableVoices() -> [VoiceInfo] { voices }

    func synthesize(_ request: SynthesisRequest) -> AsyncThrowingStream<SpeechAudio, any Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: SpeechAudio.self, throwing: (any Error).self)
        let task = Task { [log, buffersPerChunk, framesPerBuffer, delay] in
            let index = await log.add(request)
            if request.text.contains("FAIL") {
                continuation.finish(throwing: OmiError(.voiceFailed, underlying: "fake failure"))
                return
            }
            for _ in 0..<buffersPerChunk {
                if delay > .zero { try? await Task.sleep(for: delay) }
                if Task.isCancelled { break }
                guard let buffer = Self.buffer(value: Float(index), frames: framesPerBuffer, rate: request.sampleRate)
                else { continue }
                continuation.yield(SpeechAudio(buffer))
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }

    static func buffer(value: Float, frames: Int, rate: Double) -> AVAudioPCMBuffer? {
        let format = AudioFormat.makeMonoFloat(sampleRate: rate)
        guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
            let data = b.floatChannelData?[0]
        else { return nil }
        data.update(repeating: value, count: frames)
        b.frameLength = AVAudioFrameCount(frames)
        return b
    }
}

/// A player stand-in. Manual mode: the test plays buffers with `playNext`. Auto mode: buffers finish on
/// their own shortly after being scheduled.
actor FakeOutput: SpeechOutput {
    nonisolated let events: AsyncStream<SpeechPlaybackEvent>
    private let sink: AsyncStream<SpeechPlaybackEvent>.Continuation
    private let auto: Bool
    private var nextID = 0
    private var pending: [Int] = []
    /// Marker (first sample) of every buffer ever scheduled, in order.
    private(set) var markers: [Float] = []
    /// Markers of buffers that actually played.
    private(set) var played: [Float] = []
    private var markerByID: [Int: Float] = [:]
    private(set) var stopFades: [Int] = []

    init(auto: Bool) {
        self.auto = auto
        (events, sink) = AsyncStream.makeStream(of: SpeechPlaybackEvent.self)
    }

    func sampleRate() async -> Double { 24_000 }

    func enqueue(_ audio: SpeechAudio) async throws -> Int {
        nextID += 1
        let id = nextID
        let marker = audio.buffer.floatChannelData?[0][0] ?? -1
        markers.append(marker)
        markerByID[id] = marker
        if pending.isEmpty { sink.yield(.started) }
        pending.append(id)
        if auto {
            Task {
                try? await Task.sleep(for: .milliseconds(1))
                self.finish(id)
            }
        }
        return id
    }

    private func finish(_ id: Int) {
        guard let index = pending.firstIndex(of: id) else { return }
        pending.remove(at: index)
        played.append(markerByID[id] ?? -1)
        sink.yield(.finished(id: id))
        if pending.isEmpty { sink.yield(.drained) }
    }

    /// Plays the oldest scheduled buffer. Returns false when nothing is pending.
    @discardableResult
    func playNext() -> Bool {
        guard let id = pending.first else { return false }
        finish(id)
        return true
    }

    func playAll() { while playNext() {} }

    var pendingCount: Int { pending.count }

    func stop(fadeMs: Int) async {
        stopFades.append(fadeMs)
        guard !pending.isEmpty else { return }
        let dropped = pending.count
        pending.removeAll()
        sink.yield(.stopped(pending: dropped))
    }

    /// Simulates an engine rebuild dropping everything (not our stop).
    func externalStop() {
        let dropped = pending.count
        pending.removeAll()
        sink.yield(.stopped(pending: dropped))
    }
}

enum FakeVoices {
    static func v(
        _ id: String, _ name: String, _ lang: String, _ q: VoiceQuality = .standard, novelty: Bool = false,
        personal: Bool = false
    ) -> VoiceInfo {
        VoiceInfo(id: VoiceID(id), name: name, language: lang, quality: q, isNovelty: novelty, isPersonal: personal)
    }

    /// What's installed on the owner's Mac today (spike): compact voices only, plus Eloquence/legacy/novelty.
    static let compactOnly: [VoiceInfo] = [
        v("com.apple.voice.compact.en-US.Samantha", "Samantha", "en-US"),
        v("com.apple.eloquence.en-US.Eddy", "Eddy", "en-US"),
        v("com.apple.speech.synthesis.voice.Fred", "Fred", "en-US"),
        v("com.apple.speech.synthesis.voice.Bells", "Bells", "en-US", novelty: true),
        v("com.apple.voice.super-compact.en-GB.Daniel", "Daniel", "en-GB"),
        v("com.apple.voice.compact.en-IN.Rishi", "Rishi", "en-IN"),
        v("com.apple.voice.compact.hi-IN.Lekha", "Lekha", "hi-IN"),
        v("com.apple.speech.personalvoice.1", "My Voice", "en-IN", .premium, personal: true),
    ]

    /// After the owner downloads better voices.
    static let withDownloads: [VoiceInfo] =
        compactOnly + [
            v("com.apple.voice.premium.en-US.Ava", "Ava", "en-US", .premium),
            v("com.apple.voice.enhanced.en-IN.Isha", "Isha", "en-IN", .enhanced),
            v("com.apple.voice.enhanced.hi-IN.Lekha", "Lekha", "hi-IN", .enhanced),
        ]
}

/// Polls `condition` until true or the timeout passes.
func eventually(timeout: Duration = .seconds(3), _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return await condition()
}

/// A text stream the test feeds piece by piece.
func textStream() -> (AsyncStream<String>, AsyncStream<String>.Continuation) {
    AsyncStream.makeStream(of: String.self)
}
