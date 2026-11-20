// swift-tools-version: 6.2
import PackageDescription

let v6: [SwiftSetting] = [.swiftLanguageMode(.v6)]

func lib(_ name: String, _ deps: [Target.Dependency] = [], resources: [Resource]? = nil) -> Target {
    .target(name: name, dependencies: deps, resources: resources, swiftSettings: v6)
}
func tests(_ name: String, _ deps: [Target.Dependency] = []) -> Target {
    .testTarget(name: "\(name)Tests", dependencies: [.byName(name: name)] + deps, swiftSettings: v6)
}

let modules = ["OmiFoundation", "OmiSecrets", "OmiStore", "OmiInput", "OmiAudio", "OmiVAD", "OmiWake", "OmiVoiceID", "OmiASR",
               "OmiTTS", "OmiLLM", "OmiPrivacy", "OmiMemory", "OmiResolve", "OmiAX", "OmiTools", "OmiBridge",
               "OmiAgent", "OmiUI", "OmiEvalKit"]

let package = Package(
    name: "OmiCore",
    platforms: [.macOS("26.0")],
    products: modules.map { .library(name: $0, targets: [$0]) },
    dependencies: [
        .package(url: "https://github.com/groue/GRDB.swift", from: "7.0.0"),
        .package(url: "https://github.com/jpsim/Yams", from: "5.1.0"),
        .package(url: "https://github.com/apple/swift-collections", from: "1.1.0"),
        .package(url: "https://github.com/apple/swift-algorithms", from: "1.2.0"),
        // Phonon TTS (MIT/Apache-2.0): Core ML on the Neural Engine, prebuilt core pinned by checksum.
        .package(url: "https://github.com/gradium-ai/xn-ptts.git", exact: "0.7.1"),
        // FluidAudio (Apache-2.0): Core ML ports of Kokoro-82M, Pocket TTS and Supertonic 3 for the optional
        // voice library. TTS trait only (no diarizer, no NeMo Rust normalizer); models come from our own
        // pinned, checksummed downloader, never from FluidAudio's.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.4", traits: ["TTS"]),
    ],
    targets: [
        lib("OmiFoundation"),
        lib("OmiSecrets", ["OmiFoundation"]),
        lib("OmiStore", ["OmiFoundation", .product(name: "GRDB", package: "GRDB.swift")]),
        lib("OmiInput", ["OmiFoundation"]),
        lib("OmiAudio", ["OmiFoundation"]),
        lib("OmiVAD", ["OmiAudio"]),
        lib("OmiWake", ["OmiAudio"]),
        // Voice ID: CAM++ speaker embeddings on Core ML (3D-Speaker, Apache-2.0); model compiled on first use.
        lib("OmiVoiceID", ["OmiFoundation", "OmiSecrets"], resources: [.copy("Resources/CAMPPlus.mlpackage")]),
        lib("OmiLLM", ["OmiFoundation", "OmiSecrets"]),
        // transcribe.cpp C API (vendored header + dlopen shim; the dylib comes from Scripts/build-qwen-asr.sh).
        .target(name: "CTranscribe"),
        lib("OmiASR", ["OmiAudio", "OmiLLM", "CTranscribe"]),
        lib("OmiTTS", ["OmiFoundation", "OmiAudio", .product(name: "ptts", package: "xn-ptts"),
                       .product(name: "FluidAudio", package: "FluidAudio")]),
        lib("OmiPrivacy", ["OmiFoundation", "OmiStore"]),
        lib("OmiMemory", ["OmiStore", "OmiLLM", "OmiPrivacy"]),
        lib("OmiResolve", ["OmiStore", .product(name: "Algorithms", package: "swift-algorithms")]),
        lib("OmiAX", ["OmiFoundation"]),
        lib("OmiBridge", ["OmiFoundation"]),
        lib("OmiTools", ["OmiAX", "OmiStore", "OmiResolve", "OmiPrivacy", "OmiBridge", "OmiLLM", "OmiInput", "OmiAudio", "OmiMemory", "OmiVAD"]),
        lib("OmiAgent", ["OmiLLM", "OmiTools", "OmiMemory", "OmiPrivacy", "OmiResolve", "OmiStore", "OmiBridge", "Yams"]),
        lib("OmiUI", ["OmiFoundation"], resources: [.process("Resources")]),
        lib("OmiEvalKit", ["OmiAgent", "Yams"]),
    ] + modules.map { tests($0) }
)
