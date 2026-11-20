import Accelerate

/// 80-bin log-mel filterbank, numerically matching `torchaudio.compliance.kaldi.fbank` with 3D-Speaker's settings
/// (16 kHz, 25 ms Povey window, 10 ms hop, pre-emphasis 0.97, DC removal, power spectrum over a 512-point FFT,
/// 20 Hz–8 kHz Kaldi mel bins, natural log floored at FLT_EPSILON, `snip_edges`, no dither), followed by the
/// per-utterance mean subtraction CAM++ expects.
///
/// Pure Accelerate and fully vectorised (fast even in debug builds). Immutable after init, so one instance can be
/// shared.
final class KaldiFbank: @unchecked Sendable {
    static let sampleRate = 16_000
    static let frameLength = 400   // 25 ms
    static let frameShift = 160    // 10 ms
    static let fftSize = 512
    static let melBins = 80

    private let window: [Float]
    /// Row-major [(fftSize/2 + 1) × melBins] triangular weights, transposed for one matrix multiply per clip
    /// (the Nyquist row is zero, as in torchaudio).
    private let melMatrixT: [Float]
    private let fft: FFTSetup
    private let log2n: vDSP_Length = 9

    init() {
        let n = Self.frameLength
        // Povey window: (0.5 − 0.5 cos(2πi/(N−1)))^0.85.
        window = (0..<n).map { i in
            Float(pow(0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1)), 0.85))
        }
        melMatrixT = Self.makeMelMatrixT()
        fft = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
    }

    deinit { vDSP_destroy_fftsetup(fft) }

    /// Number of frames for `sampleCount` samples (Kaldi `snip_edges`); 0 below one window.
    static func frameCount(_ sampleCount: Int) -> Int {
        sampleCount < frameLength ? 0 : 1 + (sampleCount - frameLength) / frameShift
    }

    /// Log-mel features, row-major [frames × 80]. With `subtractMean` each band's mean over time is removed.
    func compute(_ samples: [Float], subtractMean: Bool = true) -> (frames: Int, features: [Float]) {
        let frames = Self.frameCount(samples.count)
        guard frames > 0 else { return (0, []) }
        let n = Self.frameLength, nfft = Self.fftSize, half = nfft / 2, bins = half + 1, mels = Self.melBins
        var power = [Float](repeating: 0, count: frames * bins)       // [frames × 257]
        var scratch = [Float](repeating: 0, count: nfft + 2 * half)   // frame | real | imag

        samples.withUnsafeBufferPointer { src in
            power.withUnsafeMutableBufferPointer { pw in
                scratch.withUnsafeMutableBufferPointer { sc in
                    let frame = sc.baseAddress!, real = frame + nfft, imag = real + half
                    var packed = DSPSplitComplex(realp: real, imagp: imag)
                    for f in 0..<frames {
                        let x = src.baseAddress! + f * Self.frameShift
                        // Remove DC offset: frame = x − mean(x).
                        var mean: Float = 0
                        vDSP_meanv(x, 1, &mean, vDSP_Length(n))
                        var negMean = -mean
                        vDSP_vsadd(x, 1, &negMean, frame, 1, vDSP_Length(n))
                        // Pre-emphasis y[i] = x[i] − 0.97·x[i−1], x[−1] = x[0] (torchaudio replicate padding).
                        real.update(from: frame, count: n - 1)
                        var coef: Float = -0.97
                        vDSP_vsma(real, 1, &coef, frame + 1, 1, frame + 1, 1, vDSP_Length(n - 1))
                        frame[0] -= 0.97 * frame[0]
                        // Window, zero-pad to 512.
                        vDSP_vmul(frame, 1, window, 1, frame, 1, vDSP_Length(n))
                        vDSP_vclr(frame + n, 1, vDSP_Length(nfft - n))
                        // Packed real FFT: realp[0] = DC, imagp[0] = Nyquist; vDSP's forward real FFT is scaled ×2.
                        frame.withMemoryRebound(to: DSPComplex.self, capacity: half) {
                            vDSP_ctoz($0, 2, &packed, 1, vDSP_Length(half))
                        }
                        vDSP_fft_zrip(fft, &packed, 1, log2n, FFTDirection(FFT_FORWARD))
                        let row = pw.baseAddress! + f * bins
                        let nyquist = imag[0]
                        imag[0] = 0
                        vDSP_zvmags(&packed, 1, row, 1, vDSP_Length(half))   // |X|² for bins 0..<256
                        row[half] = nyquist * nyquist
                        var quarter: Float = 0.25
                        vDSP_vsmul(row, 1, &quarter, row, 1, vDSP_Length(bins))
                    }
                }
            }
        }

        // Mel energies [frames × 80] = power [frames × 257] · melT [257 × 80]; log with FLT_EPSILON floor.
        var out = [Float](repeating: 0, count: frames * mels)
        vDSP_mmul(power, 1, melMatrixT, 1, &out, 1, vDSP_Length(frames), vDSP_Length(mels), vDSP_Length(bins))
        var floor = Float.ulpOfOne   // torch.finfo(float32).eps
        vDSP_vthr(out, 1, &floor, &out, 1, vDSP_Length(out.count))
        var count = Int32(out.count)
        out.withUnsafeMutableBufferPointer { vvlogf($0.baseAddress!, $0.baseAddress!, &count) }

        if subtractMean {
            var means = [Float](repeating: 0, count: mels)
            out.withUnsafeMutableBufferPointer { o in
                means.withUnsafeMutableBufferPointer { mp in
                    for m in 0..<mels {
                        vDSP_meanv(o.baseAddress! + m, vDSP_Stride(mels), mp.baseAddress! + m, vDSP_Length(frames))
                    }
                    for f in 0..<frames {
                        let row = o.baseAddress! + f * mels
                        vDSP_vsub(mp.baseAddress!, 1, row, 1, row, 1, vDSP_Length(mels))   // row − means
                    }
                }
            }
        }
        return (frames, out)
    }

    /// Kaldi mel bins (`torchaudio.compliance.kaldi.get_mel_banks`, no VTLN), padded with a zero Nyquist row,
    /// stored transposed: element [k, m] = weight of FFT bin k in mel band m.
    private static func makeMelMatrixT() -> [Float] {
        func mel(_ hz: Double) -> Double { 1127.0 * log(1.0 + hz / 700.0) }
        let fftBins = fftSize / 2                       // 256 (Nyquist excluded, as torchaudio does)
        let width = Double(sampleRate) / Double(fftSize)
        let lowMel = mel(20), highMel = mel(Double(sampleRate) / 2)
        let delta = (highMel - lowMel) / Double(melBins + 1)
        var matrix = [Float](repeating: 0, count: (fftBins + 1) * melBins)
        for m in 0..<melBins {
            let left = lowMel + Double(m) * delta, center = left + delta, right = center + delta
            for k in 0..<fftBins {
                let x = mel(width * Double(k))
                let up = (x - left) / (center - left), down = (right - x) / (right - center)
                matrix[k * melBins + m] = Float(max(0, min(up, down)))
            }
        }
        return matrix
    }
}
