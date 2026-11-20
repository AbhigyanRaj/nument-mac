import Foundation
import Synchronization
@testable import OmiVoiceID

/// Test audio: "speaker k" is a tone at 200 + 40·k Hz with a small per-utterance wobble, between short silences.
enum TestVoices {
    static func utterance(speaker: Int, seconds: Double = 2.0, take: Int = 0, amplitude: Float = 0.3) -> [Float] {
        let n = Int(seconds * 16_000)
        let f = 200 + 40 * Double(speaker) + Double(take % 5)
        let silence = 3_200   // 0.2 s each side
        return (0..<(n + 2 * silence)).map { i in
            guard i >= silence, i < silence + n else { return 0 }
            return amplitude * Float(sin(2 * Double.pi * f * Double(i) / 16_000))
        }
    }
}

/// Fake embedder: estimates the tone frequency by zero crossings and maps "speaker k" to a fixed direction, plus a
/// small take-dependent wobble. Same speaker → cosine ≈ 0.97+; different speakers → ≈ 0.
final class FakeEmbedder: SpeakerEmbedder, @unchecked Sendable {
    let modelID: String
    let dimension = 16
    private let state = Mutex<(calls: Int, unloads: Int, fail: Bool)>((0, 0, false))

    init(modelID: String = "fake-v1") { self.modelID = modelID }

    var calls: Int { state.withLock { $0.calls } }
    var unloads: Int { state.withLock { $0.unloads } }
    func setFailing(_ on: Bool) { state.withLock { $0.fail = on } }

    func embed(_ samples: [Float]) async throws -> [Float] {
        let fail = state.withLock { s -> Bool in s.calls += 1; return s.fail }
        if fail { throw VoiceIDError.modelFailed("fake failure") }
        guard samples.count >= CoreMLSpeakerEmbedder.minimumSamples else { throw VoiceIDError.audioTooShort }
        // Frequency from the first to the last sign change (silence padding doesn't count).
        var first = -1, last = -1, crossings = 0
        for i in 1..<samples.count where (samples[i - 1] < 0) != (samples[i] < 0) && samples[i] != 0 {
            if first < 0 { first = i }
            last = i
            crossings += 1
        }
        guard crossings > 2 else { throw VoiceIDError.audioUnusable }
        let hz = Double(crossings - 1) / 2 / (Double(last - first) / 16_000)
        let speaker = Int(((hz - 200) / 40).rounded())
        let wobble = Float(hz - (200 + 40 * Double(speaker))) * 0.05
        var v = [Float](repeating: 0, count: dimension)
        v[((speaker % dimension) + dimension) % dimension] = 1
        v[(((speaker + 1) % dimension) + dimension) % dimension] = 0.15 + wobble
        return VectorMath.normalized(v)
    }

    func unload() async { state.withLock { $0.unloads += 1 } }
}

/// Store that can be made to fail.
final class FailingStore: VoicePrintStore, @unchecked Sendable {
    func load() throws -> VoicePrint? { throw VoiceIDError.storeFailed("locked") }
    func save(_ print: VoicePrint) throws { throw VoiceIDError.storeFailed("locked") }
    func delete() throws { throw VoiceIDError.storeFailed("locked") }
}
