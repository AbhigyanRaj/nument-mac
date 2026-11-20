import Accelerate
import Foundation

/// One level reading (Step 6.3: RMS per 20 ms, smoothed).
public struct AudioLevel: Sendable, Equatable {
    /// Ring-buffer index of the block's first sample.
    public let sampleIndex: Int64
    /// Unsmoothed RMS of the block (linear, 0…1 for full-scale).
    public let rms: Float
    /// RMS after attack/release smoothing (linear).
    public let smoothed: Float
    /// `smoothed` in dBFS (clamped to the meter floor).
    public let dbfs: Float
    /// `dbfs` mapped to 0…1 between the floor and 0 dBFS — what the UI draws.
    public let normalized: Float
}

/// RMS level meter with asymmetric one-pole smoothing: fast attack (30 ms), slow release (250 ms).
/// A value type: create one per consumer.
public struct LevelMeter: Sendable {
    public let sampleRate: Double
    public let attackMs: Double
    public let releaseMs: Double
    /// dBFS mapped to `normalized == 0`.
    public let floorDb: Float

    public private(set) var smoothed: Float = 0

    public init(sampleRate: Double = AudioFormat.sampleRate, attackMs: Double = 30, releaseMs: Double = 250, floorDb: Float = -60) {
        self.sampleRate = sampleRate
        self.attackMs = attackMs
        self.releaseMs = releaseMs
        self.floorDb = min(floorDb, -1)
    }

    /// One-pole coefficient for a block of `frames` samples and time constant `ms`.
    public func coefficient(frames: Int, timeConstantMs: Double) -> Float {
        guard timeConstantMs > 0 else { return 0 }
        let blockMs = Double(frames) / sampleRate * 1_000
        return Float(exp(-blockMs / timeConstantMs))
    }

    /// Measures one block (normally 320 samples = 20 ms) and advances the smoothing.
    public mutating func process(_ block: UnsafeBufferPointer<Float>, sampleIndex: Int64 = 0) -> AudioLevel {
        var rms: Float = 0
        if let base = block.baseAddress, block.count > 0 {
            vDSP_rmsqv(base, 1, &rms, vDSP_Length(block.count))
        }
        if !rms.isFinite { rms = 0 }
        let a = coefficient(frames: max(1, block.count), timeConstantMs: rms > smoothed ? attackMs : releaseMs)
        smoothed = a * smoothed + (1 - a) * rms
        let db = Self.dbfs(smoothed, floor: floorDb)
        return AudioLevel(
            sampleIndex: sampleIndex, rms: rms, smoothed: smoothed, dbfs: db,
            normalized: (db - floorDb) / -floorDb)
    }

    /// Convenience for arrays (tests, non-real-time callers).
    public mutating func process(_ block: [Float], sampleIndex: Int64 = 0) -> AudioLevel {
        block.withUnsafeBufferPointer { process($0, sampleIndex: sampleIndex) }
    }

    public mutating func reset() { smoothed = 0 }

    /// Linear amplitude → dBFS, clamped to `floor`.
    public static func dbfs(_ linear: Float, floor: Float = -60) -> Float {
        guard linear > 0 else { return floor }
        return max(floor, min(0, 20 * log10(linear)))
    }
}
