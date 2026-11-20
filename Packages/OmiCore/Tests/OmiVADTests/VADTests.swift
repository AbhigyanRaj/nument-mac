import Foundation
import OmiAudio
import Testing
@testable import OmiVAD

@Suite struct VADHysteresisTests {
    /// Runs probabilities through the hysteresis with 512-sample frames; returns (frame index, event).
    private func run(_ probabilities: [Float], into h: inout VADHysteresis) -> [(Int, VADEvent)] {
        var events: [(Int, VADEvent)] = []
        for (i, p) in probabilities.enumerated() {
            if let e = h.update(probability: p, startSample: Int64(i * 512), frameSamples: 512) {
                events.append((i, e))
            }
        }
        return events
    }

    private func run(_ probabilities: [Float]) -> [(Int, VADEvent)] {
        var h = VADHysteresis()
        return run(probabilities, into: &h)
    }

    private func rep(_ p: Float, _ n: Int) -> [Float] { Array(repeating: p, count: n) }

    @Test func startNeedsThreeConsecutiveSpeechFrames() {
        // Two frames, a dip, then three frames.
        var probabilities: [Float] = rep(0.1, 5)
        probabilities += [0.9, 0.8, 0.2, 0.6, 0.5, 0.7]
        probabilities += rep(0.9, 3)
        let events = run(probabilities)
        #expect(events.count == 1)
        #expect(events.first?.0 == 10)  // detected on the third frame
        #expect(events.first?.1 == .speechStart(sample: 8 * 512))  // stamped at the run's first frame
    }

    @Test func blipsNeverStartSpeech() {
        var pattern: [Float] = []
        for _ in 0..<20 { pattern += [0.9, 0.9, 0.1] }
        #expect(run(pattern).isEmpty)
    }

    @Test func pauseAfter200MsOfLowProbability() {
        // 200 ms = 6.25 frames of 32 ms → fires on the 7th silent frame (224 ms).
        let events = run(rep(0.9, 5) + rep(0.1, 10))
        #expect(events.count == 2)
        #expect(events[1].0 == 5 + 6)
        #expect(events[1].1 == .pause(sample: 5 * 512, durationMs: 224))
    }

    @Test func shortGapsDoNotPause() {
        // 6 silent frames = 192 ms < 200 ms, then speech again: no pause, no resume.
        let events = run(rep(0.9, 5) + rep(0.1, 6) + rep(0.9, 5) + rep(0.1, 6))
        #expect(events.map(\.1) == [.speechStart(sample: 0)])
    }

    @Test func inBetweenProbabilitiesBreakSilenceRunInSpeech() {
        // 0.4 is neither speech (≥ 0.5) nor silence (< 0.35): it resets the silence count while speaking.
        let events = run(rep(0.9, 3) + rep(0.1, 5) + [0.4] + rep(0.1, 5) + [0.4] + rep(0.1, 5))
        #expect(events.count == 1)
    }

    @Test func resumeAfterPause() {
        var h = VADHysteresis()
        var probabilities: [Float] = rep(0.9, 4)
        probabilities += rep(0.1, 12)
        probabilities += rep(0.9, 3)
        probabilities += rep(0.1, 7)
        let events = run(probabilities, into: &h).map(\.1)
        let expected: [VADEvent] = [
            .speechStart(sample: 0), .pause(sample: 2_048, durationMs: 224), .speechResume(sample: 8_192),
            .pause(sample: 9_728, durationMs: 224),
        ]
        #expect(events == expected)
        #expect(h.state == .paused)
        #expect(h.silenceMs == 224)
    }

    @Test func silenceKeepsCountingForSafetyNet() {
        var h = VADHysteresis()
        _ = run(rep(0.9, 3) + rep(0.05, 50), into: &h)  // 1,600 ms of silence
        #expect(h.silenceMs == 1_600)
        h.reset()
        #expect(h.state == .idle)
        #expect(h.silenceMs == 0)
    }
}

@Suite struct EnergyVADTests {
    private let frame = AudioFormat.vadFrameSize

    /// Deterministic noise (LCG) at a given RMS-ish amplitude.
    private func noise(count: Int, amplitude: Float, seed: inout UInt64) -> [Float] {
        (0..<count).map { _ in
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return amplitude * (Float(seed >> 40) / Float(1 << 24) * 2 - 1)
        }
    }

    /// "Speech": a 220 Hz + harmonics voiced tone, amplitude-modulated at 4 Hz like syllables.
    private func voiced(seconds: Double, amplitude: Float) -> [Float] {
        let n = Int(16_000 * seconds)
        return (0..<n).map { i in
            let t = Double(i) / 16_000
            let syllable = 0.6 + 0.4 * sin(2 * .pi * 4 * t)
            let v = sin(2 * .pi * 220 * t) + 0.5 * sin(2 * .pi * 440 * t) + 0.25 * sin(2 * .pi * 660 * t)
            return amplitude * Float(syllable * v)
        }
    }

    private func run(_ signal: [Float], vad: inout EnergyVAD) -> [VADEvent] {
        var events: [VADEvent] = []
        var i = 0
        while i + frame <= signal.count {
            let slice = Array(signal[i..<(i + frame)])
            events += slice.withUnsafeBufferPointer { vad.process($0, startSample: Int64(i)) }
            i += frame
        }
        return events
    }

    private func sampleOf(_ e: VADEvent) -> Int64 {
        switch e {
        case .speechStart(let s), .speechResume(let s): return s
        case .pause(let s, _): return s
        }
    }

    @Test func detectsSpeechPauseAndResumeOverRoomNoise() {
        var seed: UInt64 = 42
        let quiet = { (s: Double, seed: inout UInt64) in self.noise(count: Int(16_000 * s), amplitude: 0.003, seed: &seed) }
        // 1 s room noise (~ -55 dBFS), 0.8 s speech (~ -20 dBFS), 0.5 s noise, 0.6 s speech, 0.5 s noise.
        var signal = quiet(1.0, &seed)
        let speech1Start = signal.count
        signal += zip(voiced(seconds: 0.8, amplitude: 0.1), quiet(0.8, &seed)).map(+)
        let gap1Start = signal.count
        signal += quiet(0.5, &seed)
        let speech2Start = signal.count
        signal += zip(voiced(seconds: 0.6, amplitude: 0.1), quiet(0.6, &seed)).map(+)
        let gap2Start = signal.count
        signal += quiet(0.5, &seed)

        var vad = EnergyVAD()
        let events = run(signal, vad: &vad)
        #expect(events.count == 4, "\(events)")
        guard events.count == 4 else { return }
        let tolerance = Int64(2 * frame)  // within 64 ms of the true boundary
        if case .speechStart = events[0] {} else { Issue.record("first event \(events[0])") }
        if case .pause(_, let ms) = events[1] { #expect(ms >= 200 && ms < 260) } else { Issue.record("\(events[1])") }
        if case .speechResume = events[2] {} else { Issue.record("third event \(events[2])") }
        if case .pause = events[3] {} else { Issue.record("fourth event \(events[3])") }
        #expect(abs(sampleOf(events[0]) - Int64(speech1Start)) <= tolerance)
        #expect(abs(sampleOf(events[1]) - Int64(gap1Start)) <= tolerance)
        #expect(abs(sampleOf(events[2]) - Int64(speech2Start)) <= tolerance)
        #expect(abs(sampleOf(events[3]) - Int64(gap2Start)) <= tolerance)
    }

    @Test func steadyNoiseAloneIsNotSpeech() {
        var seed: UInt64 = 7
        var vad = EnergyVAD()
        // A fan at ~ -35 dBFS: loud, but constant → the floor adapts and nothing starts.
        let fan = noise(count: 16_000 * 3, amplitude: 0.03, seed: &seed)
        #expect(run(fan, vad: &vad).isEmpty)
        #expect(vad.isSpeaking == false)
    }

    @Test func digitalSilenceIsNeverSpeech() {
        var vad = EnergyVAD()
        #expect(run([Float](repeating: 0, count: 16_000), vad: &vad).isEmpty)
        #expect(vad.lastProbability == 0)
    }

    @Test func resetClearsState() {
        var seed: UInt64 = 3
        var vad = EnergyVAD()
        let signal = noise(count: 16_000, amplitude: 0.002, seed: &seed) + voiced(seconds: 0.5, amplitude: 0.1)
        #expect(run(signal, vad: &vad).count == 1)
        #expect(vad.isSpeaking)
        vad.reset()
        #expect(vad.isSpeaking == false)
        #expect(vad.model.noiseFloorDb == nil)
    }

    @Test func discontinuousFrameResets() {
        var vad = EnergyVAD()
        var seed: UInt64 = 9
        let loud = voiced(seconds: 0.2, amplitude: 0.1)
        _ = run(noise(count: 16_000, amplitude: 0.002, seed: &seed) + loud, vad: &vad)
        #expect(vad.isSpeaking)
        let frame = AudioFrame(startIndex: 99_999, samples: [Float](repeating: 0, count: 512), discontinuity: true)
        _ = vad.process(frame)
        #expect(vad.isSpeaking == false)
    }

    @Test func policyDefaultsMatchSpec() {
        let p = EndOfTurnPolicy()
        #expect(p.completeThreshold == 0.5)
        #expect(p.maxSilenceMs == 1_600)
        #expect(p.maxUtteranceMs == 30_000)
        #expect(p.maxWindowSamples == 128_000)
        let t = SessionTimeouts()
        #expect(t.noSpeechAfterActivation == .seconds(4))
        #expect(t.followUpWindow == .seconds(8))
    }
}
