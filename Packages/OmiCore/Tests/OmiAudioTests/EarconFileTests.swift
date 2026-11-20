import AVFoundation
import Foundation
import Testing
@testable import OmiAudio

/// Checks the generated `App/Resources/Earcons/*.caf` (Tools/earcons/make-earcons.swift).
@Suite struct EarconFileTests {
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("App/Resources/Earcons")

    static let expectedMs: [Earcon: Double] = [
        .wake: 220, .listenEnd: 140, .done: 300, .confirm: 260, .error: 220, .dictateStart: 90, .dictateInsert: 70,
    ]

    @Test(arguments: Earcon.allCases)
    func fileIsShortQuietAnd48k(earcon: Earcon) throws {
        let url = Self.directory.appendingPathComponent(earcon.fileName)
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == 48_000)
        #expect(file.fileFormat.channelCount == 1)

        let buffer = try EarconPlayer.readBuffer(url: url, format: AudioFormat.makeMonoFloat(sampleRate: 48_000))
        let ms = Double(buffer.frameLength) / 48
        #expect(abs(ms - (Self.expectedMs[earcon] ?? 0)) < 1)
        #expect(ms <= 300)

        let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData?[0], count: Int(buffer.frameLength)))
        let peakDb = 20 * log10(samples.map(abs).max() ?? 0)
        let target: Float = earcon == .dictateInsert ? -21 : -18
        #expect(abs(peakDb - target) < 0.2, "peak \(peakDb) dBFS")
        #expect(abs(samples.last ?? 1) < 1e-4)  // ends at silence (no click)
        #expect(abs(samples.first ?? 1) < 1e-3)
    }

    @Test func wakeIsAnE6Ting() throws {
        let url = Self.directory.appendingPathComponent(Earcon.wake.fileName)
        let buffer = try EarconPlayer.readBuffer(url: url, format: AudioFormat.makeMonoFloat(sampleRate: 48_000))
        let samples = Array(UnsafeBufferPointer(start: buffer.floatChannelData?[0], count: Int(buffer.frameLength)))
        // Goertzel energy at E6 vs B6 vs an unrelated frequency.
        func power(_ f: Double) -> Double {
            let w = 2 * Double.pi * f / 48_000
            var s1 = 0.0, s2 = 0.0
            for x in samples.prefix(4_800) {
                let s = Double(x) + 2 * cos(w) * s1 - s2
                s2 = s1
                s1 = s
            }
            return s1 * s1 + s2 * s2 - 2 * cos(w) * s1 * s2
        }
        let e6 = power(1_318.51), b6 = power(1_975.53), off = power(700)
        #expect(e6 > b6)
        #expect(b6 > off * 10)
        // B6 sits ~9 dB under E6.
        let ratioDb = 10 * log10(e6 / b6)
        #expect(ratioDb > 6 && ratioDb < 12, "E6/B6 \(ratioDb) dB")
    }
}
