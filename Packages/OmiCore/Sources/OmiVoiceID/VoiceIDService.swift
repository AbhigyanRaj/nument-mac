import Foundation
import OmiFoundation
import OmiSecrets

/// Voice ID (implementation.md Step 9.5, D25): is this 16 kHz mono speech the owner?
///
/// - `enroll` turns 2–3 short phrases (≈3–4 s each) into a `VoicePrint` (embeddings only, Keychain only).
/// - `verify` scores 1–3 s of speech against it and decides owner / uncertain / not owner by strictness.
///   It never throws: when Voice ID can't run (off, not enrolled, model error) the result says why and fails
///   open (`decision == .owner`), so a Voice ID problem never locks the owner out.
/// - Optional adaptation (off by default) nudges a per-mic centroid toward high-confidence owner utterances,
///   bounded so it can never drift away from the enrollment.
public actor VoiceIDService {
    public struct Configuration: Sendable, Equatable {
        public var strictness: VoiceIDStrictness = .balanced
        /// Opt-in: refine the print with high-confidence owner utterances.
        public var adaptive = false
        /// EMA weight of one utterance (plan: slow, 0.02–0.05).
        public var adaptRate: Float = 0.03
        /// Only utterances scoring at least this much (and ≥ `adaptMinSpeechSeconds`) adapt the print.
        public var adaptMinScore: Float = 0.60
        public var adaptMinSpeechSeconds: Double = 1.5
        /// An adapted centroid must stay at least this close (cosine) to the enrolled centroid.
        public var adaptMaxDrift: Float = 0.85
        /// After this many updates adaptation stops until the owner re-enrolls.
        public var adaptMaxUpdates = 2_000
        /// Less speech than this can't be judged: `uncertain` / `.tooShort`, never `notOwner`.
        public var minimumSpeechSeconds: Double = 0.6
        /// Each enrollment phrase needs this much speech.
        public var minimumEnrollSpeechSeconds: Double = 1.5
        /// Each enrollment clip must score at least this against the other clips' centroid.
        public var minimumEnrollConsistency: Float = 0.40

        public init() {}
    }

    private let embedder: any SpeakerEmbedder
    private let store: any VoicePrintStore
    public private(set) var configuration: Configuration
    private var cached: VoicePrint??   // nil = not loaded yet; .some(nil) = loaded, none stored

    public init(embedder: any SpeakerEmbedder, store: any VoicePrintStore, configuration: Configuration = Configuration()) {
        self.embedder = embedder
        self.store = store
        self.configuration = configuration
    }

    /// The real thing: CAM++ on Core ML + the Keychain.
    public static func live(secrets: any SecretStore = KeychainStore(), configuration: Configuration = Configuration()) -> VoiceIDService {
        VoiceIDService(embedder: CoreMLSpeakerEmbedder(), store: SecretVoicePrintStore(secrets: secrets),
                       configuration: configuration)
    }

    // MARK: Settings

    public func setStrictness(_ s: VoiceIDStrictness) { configuration.strictness = s }
    public func setAdaptive(_ on: Bool) { configuration.adaptive = on }
    public var thresholds: VoiceIDThresholds { .forStrictness(configuration.strictness) }

    // MARK: Enrollment

    /// True when a usable print (same model) is stored.
    public var isEnrolled: Bool {
        guard let p = currentPrint() else { return false }
        return p.modelID == embedder.modelID
    }

    /// The stored print, if any (embeddings only).
    public var voicePrint: VoicePrint? { currentPrint() }

    /// Quick check of one recorded phrase before moving to the next (no model needed): length, level, clipping.
    public static func validateEnrollmentClip(_ samples: [Float], minimumSpeechSeconds: Double = 1.5) throws {
        try checkLevel(samples)
        guard SpeechTrimmer.trim(samples).speechSeconds >= minimumSpeechSeconds else { throw VoiceIDError.audioTooShort }
    }

    /// Builds and stores the owner's print from 2–3 phrases (16 kHz mono). Replaces any earlier print.
    @discardableResult
    public func enroll(_ clips: [[Float]], mic: MicKind = .unknown) async throws -> VoicePrint {
        guard clips.count >= 2 else { throw VoiceIDError.audioTooShort }
        var embeddings: [[Float]] = []
        for clip in clips {
            try Self.checkLevel(clip)
            let trimmed = SpeechTrimmer.trim(clip)
            guard trimmed.speechSeconds >= configuration.minimumEnrollSpeechSeconds else { throw VoiceIDError.audioTooShort }
            embeddings.append(try await embedder.embed(trimmed.samples))
        }
        // Leave-one-out consistency: each phrase must sound like the others.
        for i in embeddings.indices {
            let others = VectorMath.centroid(embeddings.enumerated().filter { $0.offset != i }.map(\.element))
            if VectorMath.cosine(embeddings[i], others) < configuration.minimumEnrollConsistency {
                Log.event(.wake, "voiceid_enroll_inconsistent", ["clip": .int(Int64(i))])
                throw VoiceIDError.inconsistentEnrollment
            }
        }
        let print = VoicePrint(modelID: embedder.modelID, enrollment: embeddings, mic: mic)
        try store.save(print)
        cached = .some(print)
        Log.event(.wake, "voiceid_enrolled", ["clips": .int(Int64(clips.count)),
                                               "self_score": .double(Double(print.enrollmentSelfScore))])
        return print
    }

    public func deleteEnrollment() throws {
        try store.delete()
        cached = .some(nil)
        Log.event(.wake, "voiceid_deleted")
    }

    // MARK: Verification

    /// Scores 16 kHz mono audio (wake phrase + first words, or a whole follow-up utterance; ~1–3 s).
    public func verify(_ samples: [Float], mic: MicKind = .unknown) async -> VoiceIDResult {
        let seconds = Double(samples.count) / 16_000
        guard configuration.strictness != .off else {
            return VoiceIDResult(score: nil, decision: .owner, speechSeconds: seconds, reason: .checkOff)
        }
        guard let print = currentPrint(), print.modelID == embedder.modelID else {
            return VoiceIDResult(score: nil, decision: .owner, speechSeconds: seconds, reason: .notEnrolled)
        }
        let trimmed = SpeechTrimmer.trim(samples)
        guard trimmed.speechSeconds >= configuration.minimumSpeechSeconds,
              trimmed.samples.count >= CoreMLSpeakerEmbedder.minimumSamples else {
            return VoiceIDResult(score: nil, decision: .uncertain, speechSeconds: trimmed.speechSeconds, reason: .tooShort)
        }
        let embedding: [Float]
        do {
            embedding = try await embedder.embed(trimmed.samples)
        } catch VoiceIDError.audioTooShort, VoiceIDError.audioUnusable {
            return VoiceIDResult(score: nil, decision: .uncertain, speechSeconds: trimmed.speechSeconds, reason: .tooShort)
        } catch {
            Log.error(.wake, OmiError(.internalError, underlying: error), context: "voiceid_embed")
            return VoiceIDResult(score: nil, decision: .owner, speechSeconds: trimmed.speechSeconds, reason: .modelUnavailable)
        }
        let score = print.score(embedding, mic: mic)
        let t = thresholds
        let reject = t.reject(forSpeechSeconds: trimmed.speechSeconds)
        let decision: VoiceIDDecision = score >= t.accept ? .owner : (score < reject ? .notOwner : .uncertain)
        Log.event(.wake, "voiceid_verified", ["score": .double(Double(score)), "speech_s": .double(trimmed.speechSeconds),
                                               "owner": .bool(decision == .owner), "reject": .bool(decision == .notOwner)])
        if configuration.adaptive, decision == .owner { adapt(print, embedding, score: score, speech: trimmed.speechSeconds, mic: mic) }
        return VoiceIDResult(score: score, decision: decision, speechSeconds: trimmed.speechSeconds, reason: .scored)
    }

    /// Loads the model ahead of a likely check (e.g. when wake listening starts or onboarding opens).
    public func prewarm() async {
        if let e = embedder as? CoreMLSpeakerEmbedder { try? await e.prewarm() }
    }

    /// Frees the model now (it also unloads itself after 5 idle minutes).
    public func unload() async { await embedder.unload() }

    // MARK: Private

    private func currentPrint() -> VoicePrint? {
        if let cached { return cached }
        let loaded = (try? store.load()) ?? nil
        cached = .some(loaded)
        return loaded
    }

    private func adapt(_ print: VoicePrint, _ embedding: [Float], score: Float, speech: Double, mic: MicKind) {
        let c = configuration
        guard score >= c.adaptMinScore, speech >= c.adaptMinSpeechSeconds, print.adaptCount < c.adaptMaxUpdates else { return }
        let base = print.adapted[mic] ?? print.centroid
        let mixed = VectorMath.normalized(zip(base, embedding).map { (1 - c.adaptRate) * $0 + c.adaptRate * $1 })
        guard VectorMath.cosine(mixed, print.centroid) >= c.adaptMaxDrift else { return }
        var next = print
        next.adapted[mic] = mixed
        next.adaptCount += 1
        next.updatedAt = Date()
        do {
            try store.save(next)
            cached = .some(next)
        } catch {
            Log.error(.wake, OmiError(.keychainFailed, underlying: error), context: "voiceid_adapt")
        }
    }

    private static func checkLevel(_ samples: [Float]) throws {
        guard !samples.isEmpty else { throw VoiceIDError.audioTooShort }
        var peak: Float = 0, clipped = 0
        for s in samples {
            let a = abs(s)
            if a > peak { peak = a }
            if a >= 0.999 { clipped += 1 }
        }
        // Near-silent (< −45 dBFS peak) or > 1 % hard-clipped samples.
        if peak < 0.0056 || Double(clipped) > Double(samples.count) * 0.01 { throw VoiceIDError.audioUnusable }
    }
}
