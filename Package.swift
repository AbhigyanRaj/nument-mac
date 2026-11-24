// swift-tools-version: 6.2
// Root package: the Nument app (assistant "Omi") and the Chrome native-messaging host. Built with SwiftPM (no Xcode
// needed); `make bundle` wraps the binaries into Nument.app. Shared code lives in Packages/OmiCore.
import PackageDescription

let core = "OmiCore"
let package = Package(
    name: "Omi",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "Omi", targets: ["OmiApp"]),
        .executable(name: "omi-native-host", targets: ["OmiNativeHost"]),
    ],
    dependencies: [
        .package(path: "Packages/OmiCore"),
        // In-app updates (MIT). Scripts/bundle.sh embeds Sparkle.framework in Contents/Frameworks.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        .executableTarget(
            name: "OmiApp",
            dependencies: ["OmiFoundation", "OmiStore", "OmiSecrets", "OmiInput", "OmiAudio", "OmiVAD", "OmiWake",
                           "OmiASR", "OmiTTS", "OmiLLM", "OmiPrivacy", "OmiMemory", "OmiResolve", "OmiAX",
                           "OmiTools", "OmiBridge", "OmiMCP", "OmiComputer", "OmiAgent", "OmiUI", "OmiVoiceID", "OmiAccount"].map { .product(name: $0, package: core) }
                + [.product(name: "Sparkle", package: "Sparkle")],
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
