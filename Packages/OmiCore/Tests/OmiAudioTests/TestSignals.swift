import AVFoundation
import Foundation
@testable import OmiAudio

/// Synthetic signals and measurements shared by the audio tests.
enum TestSignals {
    static func sine(frequency: Double, sampleRate: Double, seconds: Double, amplitude: Float = 0.5, phase: Double = 0)
        -> [Float]
    {
        let n = Int(sampleRate * seconds)
        return (0..<n).map { amplitude * Float(sin(2 * .pi * frequency * Double($0) / sampleRate + phase)) }
    }

    /// Stepped sweep: consecutive tones, each `segmentSeconds` long, phase-continuous.
    static func steppedSweep(_ frequencies: [Double], sampleRate: Double, segmentSeconds: Double, amplitude: Float = 0.5)
        -> [Float]
    {
        var out: [Float] = []
        var phase = 0.0
        let n = Int(sampleRate * segmentSeconds)
        for f in frequencies {
            for _ in 0..<n {
                out.append(amplitude * Float(sin(phase)))
                phase += 2 * .pi * f / sampleRate
            }
        }
        return out
    }

    /// Linear chirp from f0 to f1.
    static func chirp(from f0: Double, to f1: Double, sampleRate: Double, seconds: Double, amplitude: Float = 0.5) -> [Float] {
        let n = Int(sampleRate * seconds)
        let k = (f1 - f0) / seconds
        return (0..<n).map { i in
            let t = Double(i) / sampleRate
            return amplitude * Float(sin(2 * .pi * (f0 * t + 0.5 * k * t * t)))
        }
    }

    /// Frequency estimate from positive-going zero crossings.
    static func zeroCrossingFrequency(_ x: ArraySlice<Float>, sampleRate: Double) -> Double {
        var crossings: [Int] = []
        var i = x.startIndex + 1
        while i < x.endIndex {
            if x[i - 1] < 0 && x[i] >= 0 { crossings.append(i) }
            i += 1
        }
        guard let first = crossings.first, let last = crossings.last, crossings.count > 1 else { return 0 }
        return Double(crossings.count - 1) * sampleRate / Double(last - first)
    }

    static func rms(_ x: ArraySlice<Float>) -> Float {
        guard !x.isEmpty else { return 0 }
        return (x.reduce(Float(0)) { $0 + $1 * $1 } / Float(x.count)).squareRoot()
    }

    /// Non-interleaved Float32 format; > 2 channels need an explicit (discrete) layout.
    static func format(sampleRate: Double, channels: Int) -> AVAudioFormat? {
        if channels <= 2 {
            return AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: AVAudioChannelCount(channels),
                interleaved: false)
        }
        guard let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)) else {
            return nil
        }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false, channelLayout: layout)
    }

    /// Builds a non-interleaved Float32 buffer: channel k is `samples × gains[k]`.
    static func buffer(_ samples: ArraySlice<Float>, sampleRate: Double, gains: [Float] = [1]) -> AVAudioPCMBuffer? {
        guard
            let format = format(sampleRate: sampleRate, channels: gains.count),
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
            let data = buffer.floatChannelData
        else { return nil }
        for (ch, gain) in gains.enumerated() {
            for (i, s) in samples.enumerated() { data[ch][i] = s * gain }
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return buffer
    }

    /// Runs `samples` through a converter in tap-sized buffers; returns the 16 kHz output.
    static func convert(_ samples: [Float], sampleRate: Double, tapSize: Int, gains: [Float] = [1]) throws -> [Float] {
        guard let format = format(sampleRate: sampleRate, channels: gains.count) else { return [] }
        let converter = try CaptureConverter(inputFormat: format)
        var out: [Float] = []
        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + tapSize)
            guard let buf = buffer(samples[offset..<end], sampleRate: sampleRate, gains: gains) else { break }
            converter.process(buf) { out.append(contentsOf: $0) }
            offset = end
        }
        return out
    }
}
