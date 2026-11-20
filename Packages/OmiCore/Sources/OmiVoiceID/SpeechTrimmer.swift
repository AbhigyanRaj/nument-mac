import Accelerate

/// Keeps only the voiced parts of a clip before embedding (silence and room tone dilute a speaker embedding).
///
/// Energy-based and adaptive: 20 ms frames; a frame is speech when it is within 30 dB of the clip's loud
/// frames (95th percentile), 6 dB above its quiet floor (10th percentile) and above −60 dBFS. Speech frames are
/// padded by 100 ms on both sides. `Tools/voiceid/eval_voiceid.py` mirrors this exactly for the threshold study.
public enum SpeechTrimmer {
    public static let frameSize = 320          // 20 ms at 16 kHz
    static let padFrames = 5                   // 100 ms
    static let belowPeakDB: Float = 30
    static let aboveFloorDB: Float = 6
    static let absoluteFloorDB: Float = -60

    public struct Result: Sendable, Equatable {
        public let samples: [Float]
        /// Seconds of audio kept (speech + padding).
        public let speechSeconds: Double
    }

    public static func trim(_ samples: [Float]) -> Result {
        let frames = samples.count / frameSize
        guard frames >= 3 else { return Result(samples: samples, speechSeconds: Double(samples.count) / 16_000) }
        var db = [Float](repeating: 0, count: frames)
        samples.withUnsafeBufferPointer { p in
            for f in 0..<frames {
                var ms: Float = 0
                vDSP_measqv(p.baseAddress! + f * frameSize, 1, &ms, vDSP_Length(frameSize))
                db[f] = 10 * log10f(ms + 1e-10)
            }
        }
        let sorted = db.sorted()
        let peak = sorted[min(frames - 1, Int(Float(frames - 1) * 0.95))]
        let floor = sorted[Int(Float(frames - 1) * 0.10)]
        let threshold = max(peak - belowPeakDB, floor + aboveFloorDB, absoluteFloorDB)
        var keep = [Bool](repeating: false, count: frames)
        for f in 0..<frames where db[f] >= threshold {
            for g in max(0, f - padFrames)...min(frames - 1, f + padFrames) { keep[g] = true }
        }
        var out: [Float] = []
        out.reserveCapacity(samples.count)
        for f in 0..<frames where keep[f] {
            out.append(contentsOf: samples[(f * frameSize)..<((f + 1) * frameSize)])
        }
        if out.isEmpty {
            // Silence: nothing to score. A clip with no clear quiet part (continuous speech) is used whole.
            guard peak >= absoluteFloorDB else { return Result(samples: [], speechSeconds: 0) }
            out = Array(samples[0..<(frames * frameSize)])
        }
        return Result(samples: out, speechSeconds: Double(out.count) / 16_000)
    }
}
