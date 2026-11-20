// swift-tools-version: 6.2
// Root package: the Omi app and the Chrome native-messaging host. Built with SwiftPM (no Xcode needed);
// `make bundle` wraps the binaries into Omi.app. Shared code lives in Packages/OmiCore.
import PackageDescription

let core = "OmiCore"
let package = Package(
    name: "Omi",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "Omi", targets: ["OmiApp"]),
        .executable(name: "omi-native-host", targets: ["OmiNativeHost"]),
    ],
    dependencies: [.package(path: "Packages/OmiCore")],
    targets: [
        .executableTarget(
            name: "OmiApp",
            dependencies: ["OmiFoundation", "OmiStore", "OmiSecrets", "OmiInput", "OmiAudio", "OmiVAD", "OmiWake",
                           "OmiASR", "OmiTTS", "OmiLLM", "OmiPrivacy", "OmiMemory", "OmiResolve", "OmiAX",
                           "OmiTools", "OmiBridge", "OmiMCP", "OmiComputer", "OmiAgent", "OmiUI", "OmiVoiceID"].map { .product(name: $0, package: core) },
            path: "App",
            exclude: ["Info.plist", "Omi.entitlements", "Resources", "LaunchAgents"],
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
        .executableTarget(
            name: "OmiNativeHost",
            dependencies: [.product(name: "OmiBridge", package: core), .product(name: "OmiFoundation", package: core)],
            path: "NativeHost",
            swiftSettings: [.swiftLanguageMode(.v6)]
        ),
    ]
)
