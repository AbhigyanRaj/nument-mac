import OmiAudio

/// Speech/silence transitions (Step 7.1). Samples are ring-buffer indices (16 kHz).
public enum VADEvent: Sendable, Equatable {
    /// Speech began at `sample` (the first frame of the qualifying run).
    case speechStart(sample: Int64)
    /// A pause candidate: probability stayed low since `sample` for `durationMs` (≥ the pause threshold).
    /// End-of-turn detection (Smart Turn) runs on this.
    case pause(sample: Int64, durationMs: Int)
    /// Speech came back after a pause, at `sample`.
    case speechResume(sample: Int64)
}

/// Frame-in, events-out voice activity detector. Implementations: Silero (Core ML, Step 7.1) and
/// `EnergyVAD` (fallback, no model). Stateful: call `reset()` at every session start (stale hidden
/// state causes a false "speech" on the first frames).
public protocol VoiceActivityDetector {
    /// Samples per frame the detector expects (Silero: 512 = 32 ms at 16 kHz).
    var frameSize: Int { get }
    /// Speech probability of the last processed frame.
    var lastProbability: Float { get }
    /// Whether the detector currently considers the user to be speaking.
    var isSpeaking: Bool { get }
    /// Clears all state (model hidden state, hysteresis counters).
    mutating func reset()
    /// Processes one frame starting at ring index `startSample`; returns any transitions.
    mutating func process(_ frame: UnsafeBufferPointer<Float>, startSample: Int64) -> [VADEvent]
}

extension VoiceActivityDetector {
    /// Processes an `AudioFrame` from `AudioProcessingActor` (resets first on a discontinuity).
    public mutating func process(_ frame: AudioFrame) -> [VADEvent] {
        if frame.discontinuity { reset() }
        return frame.samples.withUnsafeBufferPointer { process($0, startSample: frame.startIndex) }
    }
}

/// A per-frame speech-probability model (Silero, energy). Wrapped by `HysteresisVAD`.
public protocol SpeechProbabilityModel {
    var frameSize: Int { get }
    mutating func reset()
    /// P(speech) for one frame, 0…1.
    mutating func probability(_ frame: UnsafeBufferPointer<Float>) -> Float
}

/// Thresholds of Step 7.1.
public struct VADThresholds: Sendable, Equatable {
    /// Probability that counts as speech.
    public var speechProbability: Float = 0.5
    /// Consecutive speech frames needed to start (3 × 32 ms ≈ 96 ms).
    public var startFrames: Int = 3
    /// Probability below which a frame counts as silence.
    public var silenceProbability: Float = 0.35
    /// Silence needed for a pause candidate.
    public var pauseMs: Int = 200

    public init() {}

    public init(speechProbability: Float, startFrames: Int, silenceProbability: Float, pauseMs: Int) {
        self.speechProbability = speechProbability
        self.startFrames = startFrames
        self.silenceProbability = silenceProbability
        self.pauseMs = pauseMs
    }
}

/// Pure hysteresis state machine over per-frame probabilities (unit-tested with synthetic sequences).
///
/// - Speech **start**: probability ≥ 0.5 for 3 consecutive frames → `.speechStart(first frame)`.
/// - **Pause** candidate: probability < 0.35 for ≥ 200 ms → `.pause(first silent frame, ms)`, once.
///   Frames between the thresholds neither start nor break a pause run in speech.
/// - **Resume**: after a pause, the start rule again → `.speechResume(first frame)`.
public struct VADHysteresis: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        /// No speech yet this session.
        case idle
        case speaking
        /// A pause candidate was emitted; waiting for speech to resume.
        case paused
    }

    public let thresholds: VADThresholds
    public let sampleRate: Int
    public private(set) var state: State = .idle

    private var speechRun = 0
    private var speechRunStart: Int64 = 0
    private var silenceSamples: Int64 = 0
    private var silenceStart: Int64 = 0

    public init(thresholds: VADThresholds = VADThresholds(), sampleRate: Int = AudioFormat.samplesPerSecond) {
        self.thresholds = thresholds
        self.sampleRate = sampleRate
    }

    public var isSpeaking: Bool { state == .speaking }

    /// Milliseconds of continuous low-probability audio so far (for the 1,600 ms safety net).
    public var silenceMs: Int { Int(silenceSamples * 1_000 / Int64(sampleRate)) }

    public mutating func reset() {
        state = .idle
        speechRun = 0
        silenceSamples = 0
    }

    /// Feeds one frame's probability. `frameSamples` is the frame length.
    public mutating func update(probability p: Float, startSample: Int64, frameSamples: Int) -> VADEvent? {
        let isSpeech = p >= thresholds.speechProbability
        let isSilence = p < thresholds.silenceProbability

        if isSilence {
            if silenceSamples == 0 { silenceStart = startSample }
            silenceSamples += Int64(frameSamples)
        } else if state == .speaking || isSpeech {
            // In speech, in-between frames break a silence run; outside speech only real speech does.
            silenceSamples = 0
        }

        switch state {
        case .idle, .paused:
            if isSpeech {
                if speechRun == 0 { speechRunStart = startSample }
                speechRun += 1
                if speechRun >= thresholds.startFrames {
                    let wasPaused = state == .paused
                    state = .speaking
                    speechRun = 0
                    silenceSamples = 0
                    return wasPaused ? .speechResume(sample: speechRunStart) : .speechStart(sample: speechRunStart)
                }
            } else {
                speechRun = 0
            }
            return nil
        case .speaking:
            if isSilence, silenceMs >= thresholds.pauseMs {
                state = .paused
                speechRun = 0
                return .pause(sample: silenceStart, durationMs: silenceMs)
            }
            return nil
        }
    }
}

/// A `SpeechProbabilityModel` plus `VADHysteresis` = a full detector.
public struct HysteresisVAD<Model: SpeechProbabilityModel>: VoiceActivityDetector {
    public private(set) var model: Model
    public private(set) var hysteresis: VADHysteresis
    public private(set) var lastProbability: Float = 0

    public init(model: Model, thresholds: VADThresholds = VADThresholds()) {
        self.model = model
        hysteresis = VADHysteresis(thresholds: thresholds)
    }

    public var frameSize: Int { model.frameSize }
    public var isSpeaking: Bool { hysteresis.isSpeaking }
    /// Continuous silence so far, in ms.
    public var silenceMs: Int { hysteresis.silenceMs }

    public mutating func reset() {
        model.reset()
        hysteresis.reset()
        lastProbability = 0
    }

    public mutating func process(_ frame: UnsafeBufferPointer<Float>, startSample: Int64) -> [VADEvent] {
        let p = model.probability(frame)
        lastProbability = p
        if let event = hysteresis.update(probability: p, startSample: startSample, frameSamples: frame.count) {
            return [event]
        }
        return []
    }
}
