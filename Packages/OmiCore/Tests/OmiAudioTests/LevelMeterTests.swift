import Foundation
import Testing
@testable import OmiAudio

@Suite struct LevelMeterTests {
    private let block = AudioFormat.levelBlockSize  // 20 ms

    @Test func rmsOfSineAndSilence() {
        var meter = LevelMeter()
        let silence = [Float](repeating: 0, count: block)
        let level = meter.process(silence)
        #expect(level.rms == 0)
        #expect(level.dbfs == -60)
        #expect(level.normalized == 0)

        let tone = TestSignals.sine(frequency: 1_000, sampleRate: 16_000, seconds: 0.02, amplitude: 1)
        let l2 = meter.process(tone)
        #expect(abs(l2.rms - 0.7071) < 0.001)
    }

    @Test func attackFollows30MsTimeConstant() {
        var meter = LevelMeter()
        let dc = [Float](repeating: 0.5, count: block)  // RMS 0.5
        let a = Float(exp(-20.0 / 30.0))
        for n in 1...6 {
            let level = meter.process(dc)
            let expected = 0.5 * (1 - pow(a, Float(n)))
            #expect(abs(level.smoothed - expected) < 1e-4, "block \(n)")
        }
        // After ~90 ms (≈3 time constants) it is within 5 % of the target.
        #expect(meter.smoothed > 0.475)
    }

    @Test func releaseFollows250MsTimeConstant() {
        var meter = LevelMeter()
        let dc = [Float](repeating: 0.5, count: block)
        for _ in 0..<50 { _ = meter.process(dc) }  // settle at 0.5
        #expect(abs(meter.smoothed - 0.5) < 1e-4)
        let silence = [Float](repeating: 0, count: block)
        var level = meter.process(silence)
        for _ in 1..<25 { level = meter.process(silence) }  // 500 ms = 2 τ
        let expected = 0.5 * Float(exp(-500.0 / 250.0))
        #expect(abs(level.smoothed - expected) < 1e-4)
    }

    @Test func attackIsFasterThanRelease() {
        var up = LevelMeter()
        var down = LevelMeter()
        let loud = [Float](repeating: 0.5, count: block)
        for _ in 0..<50 { _ = down.process(loud) }
        let rise = up.process(loud).smoothed  // 0 → 0.5
        let fall = 0.5 - down.process([Float](repeating: 0, count: block)).smoothed  // 0.5 → 0
        #expect(rise > fall * 4)
    }

    @Test func dbfsMapping() {
        #expect(LevelMeter.dbfs(1) == 0)
        #expect(abs(LevelMeter.dbfs(0.1) - -20) < 1e-4)
        #expect(LevelMeter.dbfs(0) == -60)
        #expect(LevelMeter.dbfs(1e-6) == -60)
    }
}
