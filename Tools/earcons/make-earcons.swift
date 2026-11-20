// Synthesizes Omi's seven earcons (implementation.md Step 10.6) as 48 kHz mono .caf files.
// Additive synthesis + exponential envelopes + a very short synthetic room reverb, peak −18 dBFS
// (dictate-insert −21 dBFS: the "softer tick").
//
// Usage: swift Tools/earcons/make-earcons.swift [out-dir]   (default: App/Resources/Earcons; ~35 s interpreted,
//        or `swiftc -O` it first for ~1 s)
import Accelerate
import AVFoundation
import Foundation

let sampleRate = 48_000.0
let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "App/Resources/Earcons")

func dbToGain(_ db: Double) -> Double { pow(10, db / 20) }

// MARK: - Building blocks

/// A sine voice: optional exponential glide, linear attack, exponential decay reaching −40 dB at `decayMs`.
struct Voice {
    var startMs: Double
    var freq: Double
    var endFreq: Double? = nil  // glide target
    var glideMs: Double = 0
    var gainDb: Double = 0
    var attackMs: Double = 4
    var decayMs: Double = 180
    /// Extra harmonics as (multiple, dB relative to the fundamental).
    var harmonics: [(Double, Double)] = []

    func render(into out: inout [Double]) {
        let start = Int(startMs / 1_000 * sampleRate)
        let attack = max(1, Int(attackMs / 1_000 * sampleRate))
        let tau = decayMs / 1_000 / log(100)  // −40 dB at decayMs
        let gain = dbToGain(gainDb)
        var phase = 0.0
        var harmonicPhases = [Double](repeating: 0, count: harmonics.count)
        for i in start..<out.count {
            let n = i - start
            let t = Double(n) / sampleRate
            var f = freq
            if let endFreq, glideMs > 0 {
                let x = min(1, t * 1_000 / glideMs)
                f = freq * pow(endFreq / freq, x)  // exponential (musical) glide
            }
            let env: Double = n < attack ? Double(n) / Double(attack) : exp(-(t - Double(attack) / sampleRate) / tau)
            var s = sin(phase)
            for (k, h) in harmonics.enumerated() {
                s += dbToGain(h.1) * sin(harmonicPhases[k])
                harmonicPhases[k] += 2 * .pi * f * h.0 / sampleRate
            }
            out[i] += gain * env * s
            phase += 2 * .pi * f / sampleRate
        }
    }
}

/// Deterministic white noise.
struct Noise {
    var state: UInt64
    mutating func next() -> Double {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Double(state >> 11) / Double(1 << 53) * 2 - 1
    }
}

/// A band-limited noise burst (one-pole high-pass + low-pass), for the airy dictation ticks.
func noiseBurst(into out: inout [Double], gainDb: Double, attackMs: Double, decayMs: Double, lowHz: Double, highHz: Double, seed: UInt64) {
    var noise = Noise(state: seed)
    let attack = max(1, Int(attackMs / 1_000 * sampleRate))
    let tau = decayMs / 1_000 / log(100)
    let aHP = exp(-2 * .pi * lowHz / sampleRate)
    let aLP = exp(-2 * .pi * highHz / sampleRate)
    var lpPrev = 0.0, hpPrevIn = 0.0, hpPrevOut = 0.0, lp2 = 0.0
    let gain = dbToGain(gainDb)
    for i in 0..<out.count {
        let t = Double(i) / sampleRate
        let env = i < attack ? Double(i) / Double(attack) : exp(-(t - Double(attack) / sampleRate) / tau)
        let x = noise.next()
        let hp = aHP * (hpPrevOut + x - hpPrevIn)
        hpPrevIn = x
        hpPrevOut = hp
        lpPrev = (1 - aLP) * hp + aLP * lpPrev
        lp2 = (1 - aLP) * lpPrev + aLP * lp2  // 2nd pole: softer top
        out[i] += gain * env * lp2 * 4  // compensate band-limiting loss
    }
}

/// Short synthetic room: pre-delay + exponentially decaying low-passed noise, mixed in at `wet`.
func roomReverb(_ dry: [Double], wet: Double = 0.22, preDelayMs: Double = 6, decayMs: Double = 70, seed: UInt64 = 7) -> [Double] {
    let irLength = Int((preDelayMs + decayMs) / 1_000 * sampleRate)
    let pre = Int(preDelayMs / 1_000 * sampleRate)
    var noise = Noise(state: seed)
    var ir = [Float](repeating: 0, count: irLength)
    let tau = decayMs / 1_000 / log(1_000)  // −60 dB over decayMs
    var lp = 0.0
    let aLP = exp(-2 * .pi * 5_000 / sampleRate)  // darker tail
    for i in pre..<irLength {
        lp = (1 - aLP) * noise.next() + aLP * lp
        ir[i] = Float(lp * exp(-Double(i - pre) / sampleRate / tau))
    }
    // Normalize so the IR's mean power gain across its (≈5 kHz) passband is 1 — `wet` is then a real
    // dry/wet ratio and the room colours the partials by only a dB or two.
    let energy = ir.reduce(0) { $0 + Double($1 * $1) }.squareRoot()
    let passbandFraction = 5_000 / (sampleRate / 2)
    if energy > 0 { ir = ir.map { $0 / Float(energy) * Float(passbandFraction.squareRoot()) } }

    // vDSP_conv computes correlation; a reversed filter pointer (stride −1) makes it convolution.
    let n = dry.count
    let padded = [Float](repeating: 0, count: irLength - 1) + dry.map(Float.init)
    var wetSignal = [Float](repeating: 0, count: n)
    ir.withUnsafeBufferPointer { irPtr in
        guard let irBase = irPtr.baseAddress else { return }
        vDSP_conv(padded, 1, irBase + irLength - 1, -1, &wetSignal, 1, vDSP_Length(n), vDSP_Length(irLength))
    }
    return (0..<n).map { dry[$0] * (1 - wet) + Double(wetSignal[$0]) * wet }
}

/// Fades the last `ms` to silence (so the file ends at exactly zero) and normalizes the peak.
func finish(_ x: [Double], peakDb: Double, fadeMs: Double = 12) -> [Float] {
    var y = x
    let fade = min(y.count, Int(fadeMs / 1_000 * sampleRate))
    for k in 0..<fade {
        let i = y.count - fade + k
        let g = 0.5 * (1 + cos(.pi * Double(k + 1) / Double(fade)))  // raised-cosine to 0
        y[i] *= g
    }
    let peak = y.reduce(0) { max($0, abs($1)) }
    let scale = peak > 0 ? dbToGain(peakDb) / peak : 0
    return y.map { Float($0 * scale) }
}

func render(lengthMs: Double, peakDb: Double = -18, reverb: Bool = true, _ build: (inout [Double]) -> Void) -> [Float] {
    var x = [Double](repeating: 0, count: Int(lengthMs / 1_000 * sampleRate))
    build(&x)
    return finish(reverb ? roomReverb(x) : x, peakDb: peakDb)
}

// MARK: - The set (Step 10.6)

// Note frequencies (A4 = 440 Hz).
let F4 = 349.23, A4 = 440.0, G5 = 783.99, A5 = 880.0, B5 = 987.77, C6 = 1_046.50, E6 = 1_318.51, B6 = 1_975.53
let warm: [(Double, Double)] = [(2, -22)]  // a whisper of 2nd harmonic for body on laptop speakers

let earcons: [(String, [Float])] = [
    // "Ting": E6 + B6 (−9 dB), 4 ms attack, 180 ms decay.
    ("wake", render(lengthMs: 220) { x in
        Voice(startMs: 0, freq: E6, attackMs: 4, decayMs: 180).render(into: &x)
        Voice(startMs: 0, freq: B6, gainDb: -9, attackMs: 4, decayMs: 180).render(into: &x)
    }),
    // Soft descending B5 → G5 glide.
    ("listen-end", render(lengthMs: 140) { x in
        Voice(startMs: 0, freq: B5, endFreq: G5, glideMs: 110, attackMs: 10, decayMs: 150, harmonics: warm).render(into: &x)
    }),
    // Ascending chime G5 → C6, 90 ms apart; the resolving note slightly brighter.
    ("done", render(lengthMs: 300) { x in
        Voice(startMs: 0, freq: G5, gainDb: -2, attackMs: 4, decayMs: 190, harmonics: warm).render(into: &x)
        Voice(startMs: 90, freq: C6, attackMs: 4, decayMs: 200, harmonics: warm).render(into: &x)
    }),
    // Two gentle mid taps A5, A5.
    ("confirm", render(lengthMs: 260) { x in
        Voice(startMs: 0, freq: A5, gainDb: -1, attackMs: 3, decayMs: 110, harmonics: warm).render(into: &x)
        Voice(startMs: 120, freq: A5, attackMs: 3, decayMs: 120, harmonics: warm).render(into: &x)
    }),
    // Low double tick A4 → F4 (harmonics keep it audible on small speakers).
    ("error", render(lengthMs: 220) { x in
        let body: [(Double, Double)] = [(2, -10), (3, -18)]
        Voice(startMs: 0, freq: A4, attackMs: 2, decayMs: 90, harmonics: body).render(into: &x)
        Voice(startMs: 100, freq: F4, attackMs: 2, decayMs: 100, harmonics: body).render(into: &x)
    }),
    // Airy tick: filtered noise burst + C6 partial.
    ("dictate-start", render(lengthMs: 90) { x in
        noiseBurst(into: &x, gainDb: -8, attackMs: 1, decayMs: 30, lowHz: 2_500, highHz: 7_000, seed: 11)
        Voice(startMs: 0, freq: C6, attackMs: 3, decayMs: 80).render(into: &x)
    }),
    // Softer tick: less noise, shorter, 3 dB quieter.
    ("dictate-insert", render(lengthMs: 70, peakDb: -21) { x in
        noiseBurst(into: &x, gainDb: -14, attackMs: 1, decayMs: 20, lowHz: 2_000, highHz: 5_000, seed: 23)
        Voice(startMs: 0, freq: C6, attackMs: 3, decayMs: 60).render(into: &x)
    }),
]

// MARK: - Write

do {
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
        fatalError("format")
    }
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsNonInterleaved: false,
    ]
    for (name, samples) in earcons {
        let url = outDir.appendingPathComponent("\(name).caf")
        try? FileManager.default.removeItem(at: url)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { fatalError("buffer") }
        for (i, s) in samples.enumerated() { channel[i] = s }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
        let peak = samples.reduce(Float(0)) { max($0, abs($1)) }
        print(String(format: "%-15@ %4.0f ms  peak %.1f dBFS  -> %@", name as NSString,
                     Double(samples.count) / sampleRate * 1_000, 20 * log10(Double(peak)), url.path))
    }
} catch {
    FileHandle.standardError.write("make-earcons: \(error)\n".data(using: .utf8) ?? Data())
    exit(1)
}
