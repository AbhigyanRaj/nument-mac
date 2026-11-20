import Foundation
import Testing
import OmiAudio
@testable import OmiWake

enum WakeFixtures {
    static let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")

    /// Same formula as Tools/wake/make_fixtures.py `signal()`.
    static func parity(_ n: Int) -> [Float] {
        (0..<n).map { i in
            let t = Double(i) / 16_000
            var x = 0.25 * sin(2 * .pi * (300 + 400 * t) * t) + 0.15 * sin(2 * .pi * 1234 * t + 0.5) * (1 + sin(2 * .pi * 3 * t))
            if t > 1.0 { x += 0.05 * sin(2 * .pi * 2900 * t) }
            return Float(x)
        }
    }

    /// 16-bit mono WAV → floats (fixtures are 16 kHz).
    static func wav(_ name: String) throws -> [Float] {
        let d = try Data(contentsOf: dir.appendingPathComponent(name))
        guard d.count > 44 else { return [] }
        // find the "data" chunk
        var i = 12
        while i + 8 <= d.count {
            let id = String(decoding: d[i..<(i + 4)], as: UTF8.self)
            let size = Int(d[i + 4]) | Int(d[i + 5]) << 8 | Int(d[i + 6]) << 16 | Int(d[i + 7]) << 24
            if id == "data" {
                let body = d[(i + 8)..<min(d.count, i + 8 + size)]
                return body.withUnsafeBytes { raw in raw.bindMemory(to: Int16.self).map { Float($0) / 32_768 } }
            }
            i += 8 + size
        }
        return []
    }

    static func silence(_ n: Int, seed: UInt64 = 1) -> [Float] {
        var r = SplitMix(seed: seed)
        return (0..<n).map { _ in Float(r.gaussian()) * 3e-4 }
    }
}

@Suite(.serialized) struct WakeWordModelTests {
    struct Parity: Decodable {
        var samples: Int
        var mel_first3: [[Float]]
        var embedding_first: [Float]
        var embedding_count: Int
        var scores: [[Float]]
    }

    @Test func melMatchesPythonRecipe() throws {
        let fx = try JSONDecoder().decode(Parity.self, from: Data(contentsOf: WakeFixtures.dir.appendingPathComponent("parity.json")))
        let x = WakeFixtures.parity(fx.samples)
        var mel = MelFrontEnd()
        var out = [Float](repeating: 0, count: 32)
        for f in 0..<3 {
            x.withUnsafeBufferPointer { p in out.withUnsafeMutableBufferPointer { mel.frame(p.baseAddress! + f * 160, into: $0.baseAddress!) } }
            let diff = zip(out, fx.mel_first3[f]).map { abs($0 - $1) }.max() ?? 1
            #expect(diff < 1e-2, "frame \(f) max diff \(diff)")
        }
    }

    @Test func endToEndScoresMatchPython() throws {
        let fx = try JSONDecoder().decode(Parity.self, from: Data(contentsOf: WakeFixtures.dir.appendingPathComponent("parity.json")))
        let model = try WakeWordModel()
        let scores = try model.trace(WakeFixtures.parity(fx.samples)).map { ($0.scores[0], $0.scores[1]) }
        // The head emits once per embedding after the 16th; compare the tail we got with Python's.
        #expect(fx.scores.count > 0)
        #expect(scores.count == fx.scores.count)
        // Swift reports scores averaged over the model card's `smoothing` steps; the fixture holds raw scores.
        let k = model.smoothing
        let smoothed: [[Float]] = fx.scores.indices.map { i in
            let w = fx.scores[max(0, i - max(1, k) + 1)...i]
            return [w.map { $0[0] }.reduce(0, +) / Float(w.count), w.map { $0[1] }.reduce(0, +) / Float(w.count)]
        }
        for (g, e) in zip(scores, smoothed) {
            #expect(abs(g.0 - e[0]) < 0.02 && abs(g.1 - e[1]) < 0.02, "swift \(g) python \(e)")
        }
    }

    @Test func thresholdsFollowSensitivity() throws {
        let model = try WakeWordModel()
        var c = model.configuration
        var last: (omi: Float, hey: Float) = (2, 2)
        for s in stride(from: Float(0), through: 1, by: 0.25) {
            c.omiSensitivity = s
            c.heySensitivity = s
            model.configuration = c
            let t = model.thresholds()
            #expect(t.omi <= last.omi && t.hey <= last.hey, "higher sensitivity must not raise thresholds")
            #expect(t.omi > 0 && t.omi < 1 && t.hey > 0 && t.hey < 1)
            last = t
        }
    }

    @Test func silenceNeverWakesAndUnloadReloads() throws {
        let model = try WakeWordModel()
        #expect(!model.isLoaded)
        let quiet = WakeFixtures.silence(1_280 * 60)
        var i = 0
        while i < quiet.count {
            #expect(model.process(Array(quiet[i..<(i + 1_280)])) == nil)
            i += 1_280
        }
        #expect(model.isLoaded)
        model.unload()
        #expect(!model.isLoaded)
        #expect(model.process(Array(quiet[0..<1_280])) == nil)
        #expect(model.isLoaded)
    }

    @Test func audioFrameIndicesAndDiscontinuity() throws {
        let model = try WakeWordModel()
        let x = WakeFixtures.parity(16_000 * 3)
        var start: Int64 = 1_000_000
        var i = 0
        while i + 1_280 <= x.count {
            _ = model.process(AudioFrame(startIndex: start, samples: Array(x[i..<(i + 1_280)])))
            start += 1_280
            i += 1_280
        }
        // a jump in indices resets the stream instead of mixing unrelated audio
        _ = model.process(AudioFrame(startIndex: start + 99_999, samples: Array(x[0..<1_280]), discontinuity: true))
        #expect(model.isLoaded)
    }

    @Test func calibrationNeedsSomethingWakeLike() throws {
        let model = try WakeWordModel()
        #expect(throws: WakeWordError.noUsableSamples) { try model.calibrate(with: []) }
        #expect(throws: WakeWordError.noUsableSamples) { try model.calibrate(with: [[Float](repeating: 0, count: 100)]) }
    }

    @Test func calibrationNeverRaisesThresholds() throws {
        // Synthetic stand-ins: the parity signal is not a wake word, but calibration must stay safe:
        // owner thresholds never exceed the global ones, and templates are unit vectors.
        let model = try WakeWordModel()
        let samples = (0..<3).map { k in Array(WakeFixtures.parity(24_000 + k * 1_600)) }
        if let cal = try? model.calibrate(with: samples) {
            let t = model.thresholds()
            #expect(cal.ownerThresholdOmi <= t.omi && cal.ownerThresholdHey <= t.hey)
            #expect(cal.templateSimilarity >= 0.75 && cal.templateSimilarity <= 0.95)
            for v in cal.templates { #expect(abs(v.reduce(0) { $0 + $1 * $1 } - 1) < 1e-3) }
            #expect(model.calibration == cal)
        }
    }

    @Test func secondStageCanVeto() throws {
        let model = try WakeWordModel()
        model.setSecondStage { _, _ in false }
        let x = WakeFixtures.parity(16_000 * 3)
        var i = 0
        while i + 1_280 <= x.count {
            #expect(model.process(Array(x[i..<(i + 1_280)])) == nil)
            i += 1_280
        }
    }
}
