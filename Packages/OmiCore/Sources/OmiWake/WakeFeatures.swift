import Accelerate
import CoreML
import Foundation

/// Log-mel front end, identical to `Tools/wake/features.py` (and to openWakeWord's melspectrogram model):
/// int16-scaled audio → 512-sample frames, hop 160, periodic Hann(400) zero-padded to 512 → |FFT|² →
/// Slaney mel (32 bands, 60–3800 Hz) → log10(max(x, 1e-10)) + 2.
struct MelFrontEnd {
    static let fftSize = 512, hop = 160, windowLength = 400, bands = 32
    static let bins = fftSize / 2 + 1

    /// Shared, read-only FFT setup / window / filterbank (created once per process).
    private final class Tables: @unchecked Sendable {
        let setup: FFTSetup
        let window: [Float]
        let filterbank: [Float]   // [bins × bands], row-major
        init() {
            var w = [Float](repeating: 0, count: MelFrontEnd.fftSize)
            let off = (MelFrontEnd.fftSize - MelFrontEnd.windowLength) / 2
            for n in 0..<MelFrontEnd.windowLength {
                w[off + n] = Float(0.5 - 0.5 * cos(2 * Double.pi * Double(n) / Double(MelFrontEnd.windowLength)))
            }
            window = w
            filterbank = MelFrontEnd.slaneyMel(bands: MelFrontEnd.bands, bins: MelFrontEnd.bins, fmin: 60, fmax: 3_800)
            setup = vDSP_create_fftsetup(9, FFTRadix(kFFTRadix2))!   // 2^9 = 512
        }
    }
    private static let tables = Tables()
    private var window: [Float] { Self.tables.window }
    private var filterbank: [Float] { Self.tables.filterbank }
    private var setup: FFTSetup { Self.tables.setup }
    private var frame = [Float](repeating: 0, count: fftSize)
    private var re = [Float](repeating: 0, count: fftSize / 2)
    private var im = [Float](repeating: 0, count: fftSize / 2)
    private var power = [Float](repeating: 0, count: bins)

    init() {}

    /// Writes one 32-band frame for `samples[start ..< start + 512]` (unscaled −1…1 audio) into `out`.
    mutating func frame(_ samples: UnsafePointer<Float>, into out: UnsafeMutablePointer<Float>) {
        var scale: Float = 32_767
        let window = self.window, filterbank = self.filterbank, setup = self.setup
        frame.withUnsafeMutableBufferPointer { f in
            vDSP_vsmul(samples, 1, &scale, f.baseAddress!, 1, vDSP_Length(Self.fftSize))
            vDSP_vmul(f.baseAddress!, 1, window, 1, f.baseAddress!, 1, vDSP_Length(Self.fftSize))
            re.withUnsafeMutableBufferPointer { r in
                im.withUnsafeMutableBufferPointer { i in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    f.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: Self.fftSize / 2) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(Self.fftSize / 2))
                    }
                    vDSP_fft_zrip(setup, &split, 1, 9, FFTDirection(FFT_FORWARD))
                    // zrip returns 2·X[k]; DC and Nyquist are packed into realp[0] / imagp[0].
                    power[0] = r[0] * r[0] / 4
                    power[Self.bins - 1] = i[0] * i[0] / 4
                    for k in 1..<(Self.fftSize / 2) { power[k] = (r[k] * r[k] + i[k] * i[k]) / 4 }
                }
            }
        }
        // mel[1×32] = power[1×257] · filterbank[257×32]
        vDSP_mmul(power, 1, filterbank, 1, out, 1, 1, vDSP_Length(Self.bands), vDSP_Length(Self.bins))
        var floor: Float = 1e-10
        vDSP_vthr(out, 1, &floor, out, 1, vDSP_Length(Self.bands))
        var n = Int32(Self.bands)
        vvlog10f(out, out, &n)
        var two: Float = 2
        vDSP_vsadd(out, 1, &two, out, 1, vDSP_Length(Self.bands))
    }

    /// librosa-style Slaney mel filterbank with Slaney area normalisation, [bins × bands].
    static func slaneyMel(bands: Int, bins: Int, fmin: Double, fmax: Double) -> [Float] {
        func hzToMel(_ f: Double) -> Double {
            let fsp = 200.0 / 3, minLog = 1_000.0, step = log(6.4) / 27
            return f >= minLog ? minLog / fsp + log(f / minLog) / step : f / fsp
        }
        func melToHz(_ m: Double) -> Double {
            let fsp = 200.0 / 3, minLog = 1_000.0, step = log(6.4) / 27
            return m >= minLog / fsp ? minLog * exp(step * (m - minLog / fsp)) : fsp * m
        }
        let lo = hzToMel(fmin), hi = hzToMel(fmax)
        let pts = (0..<(bands + 2)).map { melToHz(lo + (hi - lo) * Double($0) / Double(bands + 1)) }
        var w = [Float](repeating: 0, count: bins * bands)
        for b in 0..<bands {
            let norm = 2.0 / (pts[b + 2] - pts[b])
            for k in 0..<bins {
                let f = 8_000.0 * Double(k) / Double(bins - 1)
                let lower = (f - pts[b]) / (pts[b + 1] - pts[b])
                let upper = (pts[b + 2] - f) / (pts[b + 2] - pts[b + 1])
                w[k * bands + b] = Float(max(0, min(lower, upper)) * norm)
            }
        }
        return w
    }
}

/// Speech-embedding CNN (Google speech_embedding via openWakeWord, Apache-2.0) in Core ML: 76×32 log-mel → 96-d.
final class SpeechEmbedding {
    static let frames = 76, dim = 96
    private let model: MLModel
    private let input: MLMultiArray
    private let provider: MLDictionaryFeatureProvider

    init(url: URL, computeUnits: MLComputeUnits) throws {
        let config = MLModelConfiguration()
        config.computeUnits = computeUnits
        model = try MLModel(contentsOf: url, configuration: config)
        input = try MLMultiArray(shape: [1, NSNumber(value: Self.frames), NSNumber(value: MelFrontEnd.bands), 1], dataType: .float32)
        provider = try MLDictionaryFeatureProvider(dictionary: ["mel": MLFeatureValue(multiArray: input)])
    }

    /// `mel` holds 76×32 floats (oldest frame first); writes 96 floats into `out`.
    func embed(_ mel: UnsafePointer<Float>, into out: UnsafeMutablePointer<Float>) throws {
        input.withUnsafeMutableBytes { raw, _ in
            raw.baseAddress!.assumingMemoryBound(to: Float.self).update(from: mel, count: Self.frames * MelFrontEnd.bands)
        }
        // Core ML hands back autoreleased objects; drain them every step (the wake loop never returns to a run loop).
        try autoreleasepool {
            let result = try model.prediction(from: provider)
            guard let e = result.featureValue(for: "embedding")?.multiArrayValue else { throw WakeWordError.badModel("no embedding output") }
            e.withUnsafeBytes { raw in
                let p = raw.baseAddress!.assumingMemoryBound(to: Float.self)
                out.update(from: p, count: Self.dim)
            }
        }
    }
}

/// Streaming features: raw 16 kHz samples in, one 96-d embedding out every 1,280 samples (80 ms).
/// Framing matches the training tool exactly: mel frames start at stream sample 0 with hop 160;
/// embedding i covers mel frames 8i ..< 8i + 76, i.e. audio up to sample (75 + 8i)·160 + 512.
struct WakeFeatureStream {
    static let stride = 8

    private var mel = MelFrontEnd()
    private var pending: [Float] = []      // samples not yet fully consumed by framing
    private var melRing: [Float]           // last 76 frames × 32
    private(set) var melFrames: Int64 = 0  // mel frames produced since reset
    private(set) var consumed: Int64 = 0   // stream samples before pending[0]

    init() { melRing = [Float](repeating: 0, count: SpeechEmbedding.frames * MelFrontEnd.bands) }

    mutating func reset() {
        pending.removeAll(keepingCapacity: true)
        melFrames = 0
        consumed = 0
    }

    /// Feeds samples; calls `emit(melWindow, endSample)` for every new embedding window that became available.
    mutating func push(_ samples: [Float], emit: (UnsafePointer<Float>, Int64) throws -> Void) rethrows {
        pending.append(contentsOf: samples)
        var offset = 0
        let b = MelFrontEnd.bands
        while pending.count - offset >= MelFrontEnd.fftSize {
            // shift the ring by one frame and write the new frame at the end
            melRing.withUnsafeMutableBufferPointer { r in
                let base = r.baseAddress!
                base.update(from: base + b, count: (SpeechEmbedding.frames - 1) * b)
                pending.withUnsafeBufferPointer { p in
                    mel.frame(p.baseAddress! + offset, into: base + (SpeechEmbedding.frames - 1) * b)
                }
            }
            melFrames += 1
            offset += MelFrontEnd.hop
            if melFrames >= Int64(SpeechEmbedding.frames), (melFrames - Int64(SpeechEmbedding.frames)) % Int64(Self.stride) == 0 {
                let end = (melFrames - 1) * Int64(MelFrontEnd.hop) + Int64(MelFrontEnd.fftSize)
                try melRing.withUnsafeBufferPointer { try emit($0.baseAddress!, end) }
            }
        }
        if offset > 0 {
            pending.removeFirst(offset)
            consumed += Int64(offset)
        }
    }
}
