import Accelerate
import Foundation
import OmiAudio

/// Model-free speech probability from frame energy relative to an adaptive noise floor. The fallback
/// when Silero isn't loaded (first launch, model failure). Weaker than Silero on noise that is as loud
/// as speech (fans, music), so the main path stays Silero.
///
/// probability = logistic((dB − floor − margin) / slope), forced to 0 below `absoluteGateDb`.
/// The floor follows quiet frames quickly downward and creeps upward only while not speaking.
public struct EnergySpeechModel: SpeechProbabilityModel, Sendable {
    public struct Parameters: Sendable, Equatable {
        /// dB above the noise floor at which probability is 0.5.
        public var marginDb: Float = 9
        /// dB per logistic unit (smaller = sharper).
        public var slopeDb: Float = 2
        /// Frames quieter than this are never speech.
        public var absoluteGateDb: Float = -55
        /// Floor rise per frame toward the frame level while not speaking (fraction).
        public var floorRise: Float = 0.05
        /// Floor rise per frame while speaking (lets a sudden steady noise eventually become the floor).
        public var floorRiseInSpeech: Float = 0.002
        /// Floor fall per frame toward a quieter frame (fraction).
        public var floorFall: Float = 0.5
        /// Lowest floor considered.
        public var minFloorDb: Float = -90
        public init() {}
    }

    public let frameSize: Int
    public let parameters: Parameters
    /// Current noise-floor estimate (dBFS); nil until the first frame.
    public private(set) var noiseFloorDb: Float?
    public private(set) var lastLevelDb: Float = -120

    public init(frameSize: Int = AudioFormat.vadFrameSize, parameters: Parameters = Parameters()) {
        self.frameSize = frameSize
        self.parameters = parameters
    }

    public mutating func reset() {
        noiseFloorDb = nil
        lastLevelDb = -120
    }

    public mutating func probability(_ frame: UnsafeBufferPointer<Float>) -> Float {
        var rms: Float = 0
        if let base = frame.baseAddress, frame.count > 0 {
            vDSP_rmsqv(base, 1, &rms, vDSP_Length(frame.count))
        }
        let db: Float = rms > 1e-9 && rms.isFinite ? 20 * log10(rms) : -120
        lastLevelDb = db
        let floor = noiseFloorDb ?? max(db, parameters.minFloorDb)
        let p: Float
        if db < parameters.absoluteGateDb {
            p = 0
        } else {
            p = 1 / (1 + exp(-(db - floor - parameters.marginDb) / parameters.slopeDb))
        }
        // Track the floor.
        var next = floor
        if db < floor {
            next = floor + (db - floor) * parameters.floorFall
        } else {
            next = floor + (db - floor) * (p < 0.35 ? parameters.floorRise : parameters.floorRiseInSpeech)
        }
        noiseFloorDb = max(parameters.minFloorDb, next)
        return p
    }
}

/// Energy-based fallback VAD with the Step 7.1 hysteresis.
public typealias EnergyVAD = HysteresisVAD<EnergySpeechModel>

extension HysteresisVAD where Model == EnergySpeechModel {
    /// Energy VAD with default parameters and thresholds.
    public init(frameSize: Int = AudioFormat.vadFrameSize, thresholds: VADThresholds = VADThresholds()) {
        self.init(model: EnergySpeechModel(frameSize: frameSize), thresholds: thresholds)
    }
}
