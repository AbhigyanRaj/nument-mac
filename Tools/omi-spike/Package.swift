// swift-tools-version: 6.2
// Phase 0 spike tool (implementation.md Step 2). Standalone package: not part of the app build.
// Build: cd Tools/omi-spike && swift build -c release -j 2
// speech-swift is pinned to an exact commit (Apache-2.0). Only its Core ML paths are used at runtime:
// MLX gets compiled and linked (Qwen3ASR/SpeechVAD import it), but there is no mlx.metallib without
// Xcode's Metal toolchain, so nothing here may evaluate an MLXArray.
import PackageDescription

let package = Package(
    name: "omi-spike",
    platforms: [.macOS("26.0")],
    dependencies: [
        .package(url: "https://github.com/soniqo/speech-swift", revision: "acc12681e84cbeab885130fab740a8e3db95a5f1"),
    ],
    targets: [
        .executableTarget(
            name: "omi-spike",
            dependencies: [
                .product(name: "Qwen3ASR", package: "speech-swift"),
                .product(name: "SpeechVAD", package: "speech-swift"),
                .product(name: "KokoroTTS", package: "speech-swift"),
                .product(name: "AudioCommon", package: "speech-swift"),
            ],
            path: "Sources/omi-spike",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
