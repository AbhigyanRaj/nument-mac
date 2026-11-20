// swift-tools-version: 6.2
// Manual check of the OmiAudio capture path: `swift run -c release audio-check [--seconds 3] [--vp] [--earcon] [--bench]`.
import PackageDescription

let package = Package(
    name: "audio-check",
    platforms: [.macOS("26.0")],
    dependencies: [.package(path: "../../Packages/OmiCore")],
    targets: [
        .executableTarget(
            name: "audio-check",
            dependencies: [
                .product(name: "OmiAudio", package: "OmiCore"),
                .product(name: "OmiVAD", package: "OmiCore"),
                .product(name: "OmiFoundation", package: "OmiCore"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
