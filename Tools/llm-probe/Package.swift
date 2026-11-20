// swift-tools-version: 6.2
// Gateway latency/compatibility probe for the LLM layer (Step 2.8 / 11). Reads credentials from `.env.local`
// at runtime; prints numbers only. Run: `cd Tools/llm-probe && swift run -j 2 llm-probe`.
import PackageDescription

let package = Package(
    name: "llm-probe",
    platforms: [.macOS("26.0")],
    dependencies: [.package(path: "../../Packages/OmiCore")],
    targets: [
        .executableTarget(
            name: "llm-probe",
            dependencies: [
                .product(name: "OmiLLM", package: "OmiCore"), .product(name: "OmiSecrets", package: "OmiCore"),
                .product(name: "OmiFoundation", package: "OmiCore"),
            ],
            swiftSettings: [.swiftLanguageMode(.v6)])
    ]
)
