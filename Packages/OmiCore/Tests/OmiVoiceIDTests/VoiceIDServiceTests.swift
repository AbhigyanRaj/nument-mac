import Foundation
import OmiSecrets
import Testing
@testable import OmiVoiceID

@Suite struct VoiceIDServiceTests {
    let embedder = FakeEmbedder()
    let secrets = InMemorySecretStore()

    func service(_ configure: (inout VoiceIDService.Configuration) -> Void = { _ in }) -> VoiceIDService {
        var c = VoiceIDService.Configuration()
        configure(&c)
        return VoiceIDService(embedder: embedder, store: SecretVoicePrintStore(secrets: secrets), configuration: c)
    }

    func enrollmentClips(speaker: Int = 3) -> [[Float]] {
        (0..<3).map { TestVoices.utterance(speaker: speaker, seconds: 3.5, take: $0) }
    }

    @Test func enrollThenVerifyOwnerAndStranger() async throws {
        let s = service()
        #expect(await s.isEnrolled == false)
        let print = try await s.enroll(enrollmentClips(), mic: .builtIn)
        #expect(print.enrollment.count == 3)
        #expect(print.dimension == 16)
        #expect(print.enrollmentSelfScore > 0.95)
        #expect(await s.isEnrolled)
        #expect(secrets.keys == [SecretVoicePrintStore.key])

        let owner = await s.verify(TestVoices.utterance(speaker: 3, seconds: 1.5, take: 4))
        #expect(owner.decision == .owner)
        #expect(owner.isOwner)
        #expect(owner.reason == .scored)
        #expect((owner.score ?? 0) > 0.9)
        #expect(VoiceIDPolicy.onWake(owner) == .proceed(personalDataAllowed: true))

        let stranger = await s.verify(TestVoices.utterance(speaker: 7, seconds: 1.5))
        #expect(stranger.decision == .notOwner)
        #expect(stranger.shouldIgnore)
        #expect(VoiceIDPolicy.onWake(stranger) == .ignore)
        #expect(VoiceIDPolicy.onFollowUp(stranger) == .ignore)
    }

    @Test func printSurvivesANewServiceInstance() async throws {
        try await service().enroll(enrollmentClips())
        let fresh = service()
        #expect(await fresh.isEnrolled)
        #expect(await fresh.verify(TestVoices.utterance(speaker: 3, seconds: 2)).isOwner)
    }

    @Test func notEnrolledAndOffFailOpen() async throws {
        let s = service()
        let r = await s.verify(TestVoices.utterance(speaker: 9))
        #expect(r.reason == .notEnrolled)
        #expect(r.decision == .owner)
        #expect(embedder.calls == 0)
        #expect(VoiceIDPolicy.onWake(r) == .proceed(personalDataAllowed: true))

        try await s.enroll(enrollmentClips())
        await s.setStrictness(.off)
        let off = await s.verify(TestVoices.utterance(speaker: 9))
        #expect(off.reason == .checkOff)
        #expect(!off.shouldIgnore)
    }

    @Test func tooShortIsUncertainNeverRejected() async throws {
        let s = service()
        try await s.enroll(enrollmentClips())
        let r = await s.verify(TestVoices.utterance(speaker: 9, seconds: 0.3))
        #expect(r.reason == .tooShort)
        #expect(r.decision == .uncertain)
        #expect(VoiceIDPolicy.onWake(r) == .proceed(personalDataAllowed: false))
        // Pure silence is too short too (nothing to judge), not "someone else".
        let silent = await s.verify([Float](repeating: 0, count: 32_000))
        #expect(silent.decision == .uncertain)
    }

    @Test func modelFailureFailsOpen() async throws {
        let s = service()
        try await s.enroll(enrollmentClips())
        embedder.setFailing(true)
        let r = await s.verify(TestVoices.utterance(speaker: 9))
        #expect(r.reason == .modelUnavailable)
        #expect(!r.shouldIgnore)
    }

    @Test func deleteEnrollment() async throws {
        let s = service()
        try await s.enroll(enrollmentClips())
        try await s.deleteEnrollment()
        #expect(await s.isEnrolled == false)
        #expect(secrets.keys.isEmpty)
        #expect(await s.verify(TestVoices.utterance(speaker: 9)).reason == .notEnrolled)
    }

    @Test func reEnrollReplacesThePrint() async throws {
        let s = service()
        try await s.enroll(enrollmentClips(speaker: 3))
        try await s.enroll(enrollmentClips(speaker: 6))
        #expect(await s.verify(TestVoices.utterance(speaker: 6)).isOwner)
        #expect(await s.verify(TestVoices.utterance(speaker: 3)).shouldIgnore)
    }

    @Test func enrollmentRejectsBadClips() async throws {
        let s = service()
        // Someone else said one of the phrases.
        var mixed = enrollmentClips(speaker: 3)
        mixed[1] = TestVoices.utterance(speaker: 8, seconds: 3.5)
        await #expect(throws: VoiceIDError.inconsistentEnrollment) { try await s.enroll(mixed) }
        // Too short, silent, too few.
        await #expect(throws: VoiceIDError.audioTooShort) {
            try await s.enroll([TestVoices.utterance(speaker: 3, seconds: 0.8), TestVoices.utterance(speaker: 3)])
        }
        await #expect(throws: VoiceIDError.audioUnusable) {
            try await s.enroll([[Float](repeating: 0, count: 48_000), TestVoices.utterance(speaker: 3)])
        }
        await #expect(throws: VoiceIDError.audioTooShort) { try await s.enroll([TestVoices.utterance(speaker: 3)]) }
        #expect(await s.isEnrolled == false)

        #expect(throws: VoiceIDError.audioUnusable) {
            try VoiceIDService.validateEnrollmentClip(TestVoices.utterance(speaker: 3, amplitude: 0.001))
        }
        #expect(throws: VoiceIDError.audioUnusable) {
            try VoiceIDService.validateEnrollmentClip(TestVoices.utterance(speaker: 3, amplitude: 4).map { max(-1, min(1, $0)) })
        }
        try VoiceIDService.validateEnrollmentClip(TestVoices.utterance(speaker: 3, seconds: 3))
    }

    @Test func printFromAnotherModelNeedsReEnrollment() async throws {
        try await service().enroll(enrollmentClips())
        let other = VoiceIDService(embedder: FakeEmbedder(modelID: "fake-v2"), store: SecretVoicePrintStore(secrets: secrets))
        #expect(await other.isEnrolled == false)
        #expect(await other.verify(TestVoices.utterance(speaker: 3)).reason == .notEnrolled)
    }

    @Test func adaptationIsOptInAndBounded() async throws {
        let off = service()
        try await off.enroll(enrollmentClips())
        _ = await off.verify(TestVoices.utterance(speaker: 3, take: 4))
        #expect(await off.voicePrint?.adaptCount == 0)

        let s = service { $0.adaptive = true; $0.adaptRate = 0.5; $0.adaptMaxUpdates = 3 }
        for take in 0..<6 { _ = await s.verify(TestVoices.utterance(speaker: 3, seconds: 2, take: take)) }
        let print = try #require(await s.voicePrint)
        #expect(print.adaptCount == 3)
        let adapted = try #require(print.adapted[.unknown])
        #expect(VectorMath.cosine(adapted, print.centroid) >= 0.85)
        // Strangers never adapt the print.
        _ = await s.verify(TestVoices.utterance(speaker: 9))
        #expect(await s.voicePrint?.adaptCount == 3)
        // The adapted centroid is per mic.
        #expect(print.adapted[.bluetooth] == nil)
    }

    @Test func storeFailureSurfacesOnEnroll() async {
        let s = VoiceIDService(embedder: embedder, store: FailingStore())
        await #expect(throws: VoiceIDError.self) { try await s.enroll(enrollmentClips()) }
        #expect(await s.isEnrolled == false)
    }

    @Test func strictnessThresholds() {
        let relaxed = VoiceIDThresholds.forStrictness(.relaxed)
        let balanced = VoiceIDThresholds.forStrictness(.balanced)
        let strict = VoiceIDThresholds.forStrictness(.strict)
        #expect(relaxed.reject <= balanced.reject && balanced.reject <= strict.reject)
        #expect(balanced.reject < balanced.accept)
        #expect(balanced.rejectShort <= balanced.reject)
        #expect(balanced.reject(forSpeechSeconds: 0.9) == balanced.rejectShort)
        #expect(balanced.reject(forSpeechSeconds: 2.0) == balanced.reject)
        #expect(VoiceIDStrictness(onlyMyVoice: true) == .balanced)
        #expect(VoiceIDStrictness(onlyMyVoice: false) == .off)
    }

    @Test func uncertainOpensWithoutPersonalData() {
        let r = VoiceIDResult(score: 0.35, decision: .uncertain, speechSeconds: 1.2, reason: .scored)
        #expect(VoiceIDPolicy.onWake(r) == .proceed(personalDataAllowed: false))
        #expect(!r.isOwner && !r.shouldIgnore)
    }
}
