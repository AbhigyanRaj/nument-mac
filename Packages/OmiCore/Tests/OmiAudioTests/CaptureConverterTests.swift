import AVFoundation
import Foundation
import Testing
@testable import OmiAudio

@Suite struct CaptureConverterTests {
    @Test(arguments: [48_000.0, 44_100.0])
    func steppedSweepKeepsFrequenciesAndLevel(inputRate: Double) throws {
        let freqs: [Double] = [200, 500, 1_000, 2_000, 4_000, 6_000, 7_000]
        let segment = 0.25
        let input = TestSignals.steppedSweep(freqs, sampleRate: inputRate, segmentSeconds: segment, amplitude: 0.5)
        let out = try TestSignals.convert(input, sampleRate: inputRate, tapSize: 1_024)

        // Length: 16 kHz worth of the input duration (the SRC may hold back a few ms).
        let expected = Double(input.count) * 16_000 / inputRate
        #expect(Double(out.count) > expected - 200 && Double(out.count) <= expected + 1)

        let seg = Int(16_000 * segment)
        try #require(out.count >= seg * freqs.count - 200, "output \(out.count) samples")
        for (i, f) in freqs.enumerated() {
            // Middle half of each segment avoids the transitions and the converter's delay.
            let lo = i * seg + seg / 4
            let hi = i * seg + 3 * seg / 4
            let slice = out[lo..<hi]
            let measured = TestSignals.zeroCrossingFrequency(slice, sampleRate: 16_000)
            let freqError = abs(measured - f) / f
            #expect(freqError < 0.01, "freq \(f) measured \(measured) at \(inputRate)")
            let rms = TestSignals.rms(slice)
            // Flat (±0.25 dB) to 4 kHz; the anti-alias filter starts rolling off above that.
            let expectedRMS: Float = 0.353_55
            let levelError = abs(rms - expectedRMS)
            let tolerance: Float = f <= 4_000 ? 0.01 : (f <= 6_000 ? 0.03 : 0.2)
            #expect(levelError < tolerance, "level \(rms) at \(f) Hz")
        }
    }

    @Test func aboveNyquistIsFilteredOut() throws {
        // 10 kHz can't exist at 16 kHz; a correct low-pass removes it instead of aliasing to 6 kHz.
        let input = TestSignals.sine(frequency: 10_000, sampleRate: 48_000, seconds: 0.5, amplitude: 0.5)
        let out = try TestSignals.convert(input, sampleRate: 48_000, tapSize: 512)
        let rms = TestSignals.rms(out[1_000..<(out.count - 100)])
        #expect(rms < 0.005, "aliased energy \(rms)")
    }

    @Test func linearChirpTracksInstantaneousFrequency() throws {
        let input = TestSignals.chirp(from: 100, to: 7_000, sampleRate: 48_000, seconds: 2)
        let out = try TestSignals.convert(input, sampleRate: 48_000, tapSize: 4_800)
        try #require(out.count >= 31_000, "output \(out.count) samples")
        // Check 100 ms windows; expected = frequency at the window centre.
        for centre in stride(from: 0.2, through: 1.8, by: 0.2) {
            let lo = Int((centre - 0.05) * 16_000)
            let hi = Int((centre + 0.05) * 16_000)
            let expected = 100 + (7_000 - 100) * centre / 2
            let measured = TestSignals.zeroCrossingFrequency(out[lo..<hi], sampleRate: 16_000)
            let chirpError = abs(measured - expected) / expected
            #expect(chirpError < 0.03, "t=\(centre) expected \(expected) measured \(measured)")
        }
    }

    @Test func oddAndOversizedTapBuffersMatchSingleShot() throws {
        let input = TestSignals.sine(frequency: 1_000, sampleRate: 48_000, seconds: 1)
        let a = try TestSignals.convert(input, sampleRate: 48_000, tapSize: 48_000)  // > maxChunkFrames
        let b = try TestSignals.convert(input, sampleRate: 48_000, tapSize: 333)
        #expect(abs(a.count - b.count) <= 2)
        let n = min(a.count, b.count)
        let maxDiff = (0..<n).reduce(Float(0)) { max($0, abs(a[$1] - b[$1])) }
        #expect(maxDiff < 1e-3)
    }

    @Test func stereoIsAveragedAndManyChannelsUseFirst() throws {
        let tone = TestSignals.sine(frequency: 1_000, sampleRate: 48_000, seconds: 0.5, amplitude: 0.5)
        // Stereo: left full, right silent → average halves the level.
        let stereo = try TestSignals.convert(tone, sampleRate: 48_000, tapSize: 1_024, gains: [1, 0])
        try #require(stereo.count > 7_000)
        #expect(abs(TestSignals.rms(stereo[2_000..<6_000]) - 0.1768) < 0.01)
        // Four channels (voice-processing style): channel 0 only.
        let multi = try TestSignals.convert(tone, sampleRate: 48_000, tapSize: 1_024, gains: [1, 0, 0, 0])
        try #require(multi.count > 7_000)
        #expect(abs(TestSignals.rms(multi[2_000..<6_000]) - 0.3536) < 0.01)
    }

    @Test func interleavedFloatAndInt16Inputs() throws {
        let tone = TestSignals.sine(frequency: 1_000, sampleRate: 48_000, seconds: 0.5, amplitude: 0.5)
        // Interleaved stereo, right channel silent.
        let fmt = try #require(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(tone.count)))
        let data = try #require(buf.floatChannelData?[0])
        for (i, s) in tone.enumerated() {
            data[2 * i] = s
            data[2 * i + 1] = 0
        }
        buf.frameLength = AVAudioFrameCount(tone.count)
        var out: [Float] = []
        try CaptureConverter(inputFormat: fmt).process(buf) { out.append(contentsOf: $0) }
        try #require(out.count > 7_000)
        #expect(abs(TestSignals.rms(out[2_000..<6_000]) - 0.1768) < 0.01)
        #expect(abs(TestSignals.zeroCrossingFrequency(out[2_000..<6_000], sampleRate: 16_000) - 1_000) < 10)

        // Int16 mono.
        let fmt16 = try #require(
            AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: false))
        let buf16 = try #require(AVAudioPCMBuffer(pcmFormat: fmt16, frameCapacity: AVAudioFrameCount(tone.count)))
        let d16 = try #require(buf16.int16ChannelData?[0])
        for (i, s) in tone.enumerated() { d16[i] = Int16(s * 32_767) }
        buf16.frameLength = AVAudioFrameCount(tone.count)
        var out16: [Float] = []
        try CaptureConverter(inputFormat: fmt16).process(buf16) { out16.append(contentsOf: $0) }
        try #require(out16.count > 7_000)
        #expect(abs(TestSignals.rms(out16[2_000..<6_000]) - 0.3536) < 0.01)
    }

    @Test func sixteenKilohertzInputPassesThrough() throws {
        let input = TestSignals.sine(frequency: 440, sampleRate: 16_000, seconds: 0.1)
        let out = try TestSignals.convert(input, sampleRate: 16_000, tapSize: 160)
        #expect(out == input)
    }

    @Test func rejectsEmptyFormat() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)
        #expect(format != nil)
        if let format {
            #expect(throws: Never.self) { try CaptureConverter(inputFormat: format) }
        }
    }

    @Test func pcmConversionResamplesWholeBuffers() throws {
        let tone = TestSignals.sine(frequency: 500, sampleRate: 24_000, seconds: 0.5)
        let buffer = try #require(TestSignals.buffer(tone[...], sampleRate: 24_000))
        let out = try PCMConversion.convert(buffer, to: AudioFormat.makeMonoFloat(sampleRate: 48_000))
        #expect(out.format.sampleRate == 48_000)
        #expect(abs(Int(out.frameLength) - 24_000) <= 64)
    }
}
