import OmiAudio

/// Semantic end-of-turn model (Smart Turn v3.2, Step 7.2). Implementations live behind their own actor.
public protocol EndOfTurnDetector: Sendable {
    /// P(the speaker has finished) for the current utterance: 16 kHz mono samples sliced from the
    /// speech-start index (last ≤ `EndOfTurnPolicy.maxWindowSeconds`), not just the last pause.
    func completionProbability(utterance: [Float]) async throws -> Float
}

/// Why a turn ended.
public enum EndOfTurnReason: String, Sendable, Equatable {
    /// Smart Turn said complete on a pause candidate.
    case model
    /// Silence ≥ 1,600 ms after speech.
    case silence
    /// Utterance reached 30 s.
    case maxLength
    /// The owner tapped Control.
    case tap
}

/// Thresholds and safety nets of Step 7.2.
public struct EndOfTurnPolicy: Sendable, Equatable {
    /// `P(complete)` at or above which a pause ends the turn.
    public var completeThreshold: Float = 0.5
    /// Silence after speech that ends the turn regardless of the model.
    public var maxSilenceMs: Int = 1_600
    /// Utterance length that ends a command turn.
    public var maxUtteranceMs: Int = 30_000
    /// Audio window given to the model.
    public var maxWindowSeconds: Int = 8
    /// Extra silence required when the last word is a continuation filler ("matlab…", "toh…").
    public var fillerExtraMs: Int = 400

    public init() {}

    /// Samples in the model window.
    public var maxWindowSamples: Int { maxWindowSeconds * AudioFormat.samplesPerSecond }
}

/// Session timeouts of Step 7.3.
public struct SessionTimeouts: Sendable, Equatable {
    /// No speech this long after activation → close quietly (listen-end earcon).
    public var noSpeechAfterActivation: Duration = .seconds(4)
    /// Listening without a wake word after Omi answers.
    public var followUpWindow: Duration = .seconds(8)
    /// Dictation safety stop (keeps the text).
    public var dictationMaxDuration: Duration = .seconds(600)
    /// Dictation safety stop on silence.
    public var dictationMaxSilence: Duration = .seconds(60)

    public init() {}
}
