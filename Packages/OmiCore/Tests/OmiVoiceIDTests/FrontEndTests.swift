import Foundation
import OmiSecrets
import Testing
@testable import OmiVoiceID

/// Repo root (`Tools/voiceid/fixtures` holds reference values made by `Tools/voiceid/make_fixtures.py`).
let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let voiceIDFixtures = repoRoot.appendingPathComponent("Tools/voiceid/fixtures")

@Suite struct KaldiFbankTests {
    /// Same synthetic signal as make_fixtures.py: two tones + a chirp, 0.5 s.
    static func synthetic(_ n: Int = 8_000) -> [Float] {
        (0..<n).map { i in
            let t = Double(i) / 16_000
            return Float(0.3 * sin(2 * .pi * 440 * t) + 0.2 * sin(2 * .pi * 1234.5 * t + 0.5)
                + 0.1 * sin(2 * .pi * (200 + 3000 * t) * t))
        }
    }

    @Test func frameCountMatchesKaldiSnipEdges() {
        #expect(KaldiFbank.frameCount(399) == 0)
        #expect(KaldiFbank.frameCount(400) == 1)
        #expect(KaldiFbank.frameCount(8_000) == 48)
        #expect(KaldiFbank.frameCount(32_000) == 198)
    }

    @Test func matchesTorchaudioKaldiFbank() throws {
        struct Ref: Decodable { let frames: Int; let raw: [Float] }
        let ref = try JSONDecoder().decode(Ref.self, from: Data(contentsOf: voiceIDFixtures.appendingPathComponent("fbank_synthetic.json")))
        let fbank = KaldiFbank()
        let (frames, raw) = fbank.compute(Self.synthetic(), subtractMean: false)
        #expect(frames == ref.frames)
        var worst: Float = 0
        for i in raw.indices { worst = max(worst, abs(raw[i] - ref.raw[i])) }
        #expect(worst < 2e-3, "max |Δ| = \(worst)")

        // Mean subtraction: every band averages to 0.
        let (_, norm) = fbank.compute(Self.synthetic())
        for m in 0..<80 {
            let mean = stride(from: m, to: norm.count, by: 80).map { norm[$0] }.reduce(0, +) / Float(frames)
            #expect(abs(mean) < 1e-4)
        }
    }

    /// Log-mel is gain-invariant after mean subtraction except where a band sits on the log floor (very quiet
    /// low bands after pre-emphasis) — torchaudio behaves the same. Compare the bands well above the floor.
    @Test func gainDoesNotChangeNormalisedFeatures() {
        var seed: UInt32 = 1
        let signal = Self.synthetic().map { x -> Float in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return x + 0.01 * (Float(seed >> 8) / Float(1 << 24) - 0.5)
        }
        let fbank = KaldiFbank()
        let rawA = fbank.compute(signal, subtractMean: false).features
        let rawB = fbank.compute(signal.map { $0 * 0.25 }, subtractMean: false).features
        let shift = 2 * log(Float(0.25))
        var compared = 0, worst: Float = 0
        for i in rawA.indices where rawB[i] > -12 {
            worst = max(worst, abs(rawA[i] + shift - rawB[i]))
            compared += 1
        }
        #expect(compared > rawA.count / 2)
        #expect(worst < 1e-3)
    }
}

@Suite struct SpeechTrimmerTests {
    @Test func dropsSilenceAroundSpeech() {
        let clip = TestVoices.utterance(speaker: 1, seconds: 1.0)   // 0.2 s silence + 1 s tone + 0.2 s silence
        let r = SpeechTrimmer.trim(clip + [Float](repeating: 0, count: 16_000))
        // 1 s of tone + ≤ 100 ms padding each side.
        #expect(r.speechSeconds >= 1.0 && r.speechSeconds <= 1.22)
    }

    @Test func continuousSpeechIsKept() {
        let tone = (0..<32_000).map { Float(0.3 * sin(Double($0) * 0.2)) }
        #expect(SpeechTrimmer.trim(tone).samples.count == 32_000)
    }

    @Test func silenceTrimsToNothing() {
        let r = SpeechTrimmer.trim([Float](repeating: 0.0001, count: 32_000))
        #expect(r.samples.isEmpty && r.speechSeconds == 0)
    }

    @Test func tinyClipsPassThrough() {
        #expect(SpeechTrimmer.trim([0.1, 0.2]).samples == [0.1, 0.2])
    }
}

@Suite struct VoicePrintTests {
    @Test func keychainFormRoundTrips() throws {
        var p = VoicePrint(modelID: "m", enrollment: [[1, 0, 0], [0.8, 0.6, 0]], mic: .bluetooth,
                           now: Date(timeIntervalSince1970: 1_000))
        p.adapted[.builtIn] = [0, 1, 0]
        let data = try JSONEncoder.voicePrint.encode(p)
        let back = try JSONDecoder.voicePrint.decode(VoicePrint.self, from: data)
        #expect(back == p)
        #expect(data.count < 1_000)
    }

    @Test func scoresTheBestOfEnrolledAndAdaptedForThatMic() {
        var p = VoicePrint(modelID: "m", enrollment: [[1, 0], [1, 0]], mic: .builtIn)
        #expect(abs(p.score([0, 1], mic: .bluetooth)) < 1e-6)
        p.adapted[.bluetooth] = [0.6, 0.8]
        #expect(abs(p.score([0, 1], mic: .bluetooth) - 0.8) < 1e-6)
        #expect(abs(p.score([0, 1], mic: .builtIn)) < 1e-6)
    }

    @Test func corruptKeychainItemReadsAsNotEnrolled() throws {
        let secrets = InMemorySecretStore(["voiceid.print": "{not json"])
        #expect(try SecretVoicePrintStore(secrets: secrets).load() == nil)
    }
}

