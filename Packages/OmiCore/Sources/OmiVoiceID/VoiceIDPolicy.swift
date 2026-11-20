/// How strict the owner-only check is. Settings → Voice → "Only my voice" maps on → `.balanced`, off → `.off`.
public enum VoiceIDStrictness: String, Sendable, Codable, CaseIterable {
    /// No check: everyone can wake Omi and talk to it.
    case off
    /// Only clearly different voices are ignored (fewest owner rejections).
    case relaxed
    /// Default: unknown voices are ignored, the owner is almost never rejected.
    case balanced
    /// Ignores anything that isn't clearly the owner (more "say that again" for the owner in noise / AirPods).
    case strict

    public init(onlyMyVoice: Bool) { self = onlyMyVoice ? .balanced : .off }
}

/// Cosine thresholds against the voice print. Scores ≥ `accept` → owner; < `reject` → not the owner; between →
/// uncertain (allowed to talk, but not to personal data — D25). Under `shortSpeechSeconds` of speech the score is
/// noisier, so `rejectShort` (lower) applies instead of `reject`.
public struct VoiceIDThresholds: Sendable, Equatable, Codable {
    public var accept: Float
    public var reject: Float
    public var rejectShort: Float
    public static let shortSpeechSeconds = 1.2

    public init(accept: Float, reject: Float, rejectShort: Float? = nil) {
        self.accept = accept
        self.reject = min(reject, accept)
        self.rejectShort = min(rejectShort ?? reject, self.reject)
    }

    public func reject(forSpeechSeconds s: Double) -> Float { s < Self.shortSpeechSeconds ? rejectShort : reject }

    /// Calibrated on 68 TTS stand-in speakers × 5 rooms/channels × 1–3 s clips (docs/spike-voiceid.md). On that
    /// set `.balanced` ignores 0.6 % of owner clips (0.26 % at 2 s) and 89 % of other voices, and accepts 1 % of
    /// other voices as the owner. Real voices vary more than TTS, hence the low `reject`.
    public static func forStrictness(_ s: VoiceIDStrictness) -> VoiceIDThresholds {
        switch s {
        case .off: return VoiceIDThresholds(accept: -1, reject: -1)
        case .relaxed: return VoiceIDThresholds(accept: 0.45, reject: 0.22, rejectShort: 0.18)
        case .balanced: return VoiceIDThresholds(accept: 0.45, reject: 0.28, rejectShort: 0.23)
        case .strict: return VoiceIDThresholds(accept: 0.50, reject: 0.36, rejectShort: 0.32)
        }
    }
}

public enum VoiceIDDecision: String, Sendable, Codable {
    case owner, uncertain, notOwner
}

public struct VoiceIDResult: Sendable, Equatable {
    /// Best cosine similarity to the voice print (−1…1); `nil` when no check ran (off / not enrolled / too short).
    public let score: Float?
    public let decision: VoiceIDDecision
    /// Seconds of speech actually scored after trimming silence.
    public let speechSeconds: Double
    public let reason: Reason

    public enum Reason: String, Sendable, Codable {
        case scored, checkOff, notEnrolled, tooShort, modelUnavailable
    }

    /// Clearly the owner: personal data and tools allowed.
    public var isOwner: Bool { decision == .owner }
    /// Clearly someone else: stay silent on a wake, drop a follow-up.
    public var shouldIgnore: Bool { decision == .notOwner }

    public init(score: Float?, decision: VoiceIDDecision, speechSeconds: Double, reason: Reason) {
        self.score = score
        self.decision = decision
        self.speechSeconds = speechSeconds
        self.reason = reason
    }
}

/// What the app does with a result. Pure; the coordinator applies it.
public enum VoiceIDPolicy {
    public enum Action: Sendable, Equatable {
        /// Proceed (wake opens / follow-up becomes a turn).
        case proceed(personalDataAllowed: Bool)
        /// Stay silent (wake) or drop the utterance (follow-up).
        case ignore
    }

    /// Wake: anything but a clear "not the owner" opens Omi — never block the owner on a borderline score.
    public static func onWake(_ r: VoiceIDResult) -> Action {
        if r.shouldIgnore { return .ignore }
        switch r.reason {
        case .scored: return .proceed(personalDataAllowed: r.isOwner)
        // Too little speech to judge: talk, but personal data waits for a longer utterance that verifies.
        case .tooShort: return .proceed(personalDataAllowed: false)
        // No check configured, or Voice ID itself is broken: behave as before Voice ID existed (fail open).
        case .checkOff, .notEnrolled, .modelUnavailable: return .proceed(personalDataAllowed: true)
        }
    }

    /// Follow-up (no wake word): same rule. A conversation the owner started stays open to the owner.
    public static func onFollowUp(_ r: VoiceIDResult) -> Action { onWake(r) }
}
