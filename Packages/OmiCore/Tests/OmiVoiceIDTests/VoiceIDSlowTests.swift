@preconcurrency import AVFoundation
import Foundation
import OmiSecrets
import Testing
@testable import OmiVoiceID

/// Real CAM++ Core ML model (OMI_SLOW=1):
///   cd Packages/OmiCore && OMI_SLOW=1 ../../Scripts/swift-test.sh -j 2 --filter VoiceIDSlow
/// Parity with PyTorch, latency, and owner-vs-other scores on the repo's TTS fixtures (Rishi / Lekha / Tara).
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMI_SLOW"] == "1"))
struct VoiceIDSlowTests {
    static let audio = repoRoot.appendingPathComponent("Tools/omi-spike/fixtures")
    static let cache = FileManager.default.temporaryDirectory.appendingPathComponent("omi-voiceid-test-\(getpid())")

    static func load(_ name: String) throws -> [Float] {
        let f = try AVAudioFile(forReading: audio.appendingPathComponent("\(name).wav"), commonFormat: .pcmFormatFloat32,
                                interleaved: false)
        let buf = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
        try f.read(into: buf)
        return Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
    }

    @Test func matchesPyTorchAndIsFast() async throws {
        let embedder = CoreMLSpeakerEmbedder(cacheDirectory: Self.cache)
        let t0 = ContinuousClock.now
        try await embedder.prewarm()
        let firstLoad = ContinuousClock.now - t0

        let ref = try JSONDecoder().decode([String: [Float]].self,
                                           from: Data(contentsOf: voiceIDFixtures.appendingPathComponent("campplus_reference.json")))
        for (name, expected) in ref {
            let got = try await embedder.embed(Self.load(name))
            let cos = VectorMath.cosine(got, expected)
            print("VOICEID parity \(name) cos=\(cos)")
            #expect(cos > 0.999)
        }

        // Latency: 2 s clip, warm.
        let clip = Array(try Self.load("en-long-tara").prefix(32_000))
        _ = try await embedder.embed(clip)
        var times: [Duration] = []
        for _ in 0..<10 {
            let s = ContinuousClock.now
            _ = try await embedder.embed(clip)
            times.append(ContinuousClock.now - s)
        }
        times.sort()
        let fb = KaldiFbank()
        let f0 = ContinuousClock.now
        for _ in 0..<10 { _ = fb.compute(clip) }
        print("VOICEID fbank only 2 s clip \((ContinuousClock.now - f0) / 10)")
        print("VOICEID first load+compile \(firstLoad), 2 s clip p50 \(times[5]) max \(times[9]), rss \(Self.residentMB()) MB")
        #expect(times[5] < .milliseconds(60))

        await embedder.unload()
        #expect(await embedder.isLoaded == false)
        let t1 = ContinuousClock.now
        try await embedder.prewarm()
        print("VOICEID warm reload (cached .mlmodelc) \(ContinuousClock.now - t1)")
        try? FileManager.default.removeItem(at: Self.cache)
    }

    @Test func ownerVersusOthersOnTTSFixtures() async throws {
        let service = VoiceIDService(embedder: CoreMLSpeakerEmbedder(cacheDirectory: Self.cache),
                                     store: SecretVoicePrintStore(secrets: InMemorySecretStore()))
        // Enroll "Rishi" with three phrases (English, Hinglish, turn-taking).
        try await service.enroll([Self.load("en-medium-rishi"), Self.load("hinglish-medium-rishi"),
                                  Self.load("turn-complete-rishi")], mic: .builtIn)
        let owner = ["en-short-rishi", "hinglish-short-rishi", "turn-incomplete-rishi", "turn-incomplete-hinglish-rishi"]
        let others = ["hinglish-short-lekha", "hinglish-medium-lekha", "hindi-long-lekha", "en-long-tara"]
        for name in owner {
            let r = await service.verify(Array(try Self.load(name).prefix(48_000)))
            print("VOICEID owner \(name) score=\(r.score ?? .nan) \(r.decision)")
            #expect(r.decision == .owner)
        }
        // Lekha (Apple hi-IN) sits close to Rishi (Apple en-IN) — same vendor, Hindi phonetics — and lands in
        // "uncertain": she may talk to Omi but never gets the owner's personal data. Tara is clearly rejected.
        for name in others {
            let r = await service.verify(Array(try Self.load(name).prefix(48_000)))
            print("VOICEID other \(name) score=\(r.score ?? .nan) \(r.decision)")
            #expect(r.decision != .owner)
            if name.contains("tara") { #expect(r.decision == .notOwner) }
        }
        try? FileManager.default.removeItem(at: Self.cache)
    }

    static func residentMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }
}
