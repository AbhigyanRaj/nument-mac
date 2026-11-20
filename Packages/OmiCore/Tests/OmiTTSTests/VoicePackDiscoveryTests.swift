import FluidAudio
import Foundation
import Testing

/// Maintainer tool, not a test: lets FluidAudio fetch exactly the files each voice pack needs, pinned to the catalog's
/// Hugging Face commits, into `$OMI_TTS_DISCOVER/<pack>/`. `Scripts/voice-pack-manifest.sh` then turns those folders
/// into the checksummed file lists in `VoiceCatalog+Files.swift`.
///
///   cd Packages/OmiCore && OMI_TTS_DISCOVER=/tmp/omi-voice-discover ../../Scripts/swift-test.sh -j 2 --filter VoicePackDiscovery
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["OMI_TTS_DISCOVER"] != nil))
struct VoicePackDiscoveryTests {
    static let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["OMI_TTS_DISCOVER"] ?? "/dev/null")

    init() {
        ModelRegistry.revisionOverrides = [
            "FluidInference/kokoro-82m-coreml": "51c072023b254cd02368102ab88bcfbff6cad4cd",
            "FluidInference/pocket-tts-coreml": "c2e998e269e4d4b51f74061faddb8450cd8f9a9a",
            "FluidInference/supertonic-3-coreml": "2b5b939dfa1bca362c5212dcafeb8aadde90b1bc",
        ]
    }

    @Test func kokoro() async throws {
        let dir = Self.root.appendingPathComponent("kokoro-82m")
        let m = KokoroAneManager(variant: .english, directory: dir)
        try await m.initialize(preloadVoices: ["af_heart", "af_bella"])
        for v in ["af_heart", "af_bella"] {
            let r = try await m.synthesizeDetailed(text: "Hmm, let me check. Your meeting starts at 4 p.m.", voice: v)
            print("DISCOVER kokoro \(v) samples \(r.samples.count)")
        }
    }

    @Test func pocket() async throws {
        let dir = Self.root.appendingPathComponent("pocket-tts")
        let m = PocketTtsManager(defaultVoice: "alba", language: .english, directory: dir)
        try await m.initialize()
        let r = try await m.synthesizeDetailed(text: "Hmm, let me check. Your meeting starts at four.", voice: "alba")
        print("DISCOVER pocket samples \(r.samples.count)")
    }

    @Test func supertonic() async throws {
        let dir = Self.root.appendingPathComponent("supertonic-3")
        let m = Supertonic3Manager(directory: dir)
        try await m.initialize()
        let style = try await Supertonic3ResourceDownloader.loadVoiceStyle(.f1, directory: dir)
        let r = try await m.synthesize(text: "Hmm, let me check. Your meeting starts at four.", language: "en", style: style)
        print("DISCOVER supertonic samples \(r.samples.count)")
    }
}
