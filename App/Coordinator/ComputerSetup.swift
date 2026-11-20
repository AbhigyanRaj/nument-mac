import Foundation
import OmiBridge
import OmiComputer
import OmiFoundation
import OmiLLM
import OmiSecrets

/// Builds the computer-use agent (`computer.do`, `screen.read`) from the app's services, and exposes the Screen
/// Recording permission for Settings / onboarding. Kept apart from VoiceCoordinator on purpose.
@MainActor
enum ComputerSetup {
    /// Skills cache and audit log live under ~/Library/Application Support/Omi.
    static var skillsURL: URL { AppPaths.standard.skills.appendingPathComponent("computer-skills.json") }
    static var auditURL: URL { AppPaths.standard.root.appendingPathComponent("computer-audit.jsonl") }

    /// nil-safe: without a Gemini base URL the computer-use (hardest) layer is simply off.
    static func makeAgent(llm: LLMClient, secrets: any SecretStore, bridge: BridgeServer?) -> ComputerAgent {
        var gemini: GeminiProvider?
        if let s = OmiIdentifiers.defaults.string(forKey: Brain.geminiBaseKey), let base = URL(string: s) {
            gemini = GeminiProvider(endpoint: ProviderEndpoint(baseURL: base, secrets: secrets, secretKey: SecretKey.providerAPIKey("gemini")),
                                    transport: URLSessionTransport())
        }
        let deps = ComputerDependencies(
            llm: llm, gemini: gemini, browser: bridge.map(BridgeBrowserLink.init(bridge:)),
            skills: SkillCache(url: skillsURL), audit: ComputerAuditLog(url: auditURL),
            // The `computer.do` tool passes the turn's confirmation card; anything else is refused.
            confirm: { _ in false })
        return ComputerAgent(dependencies: deps)
    }

    /// Screen Recording lets Omi look at windows when Accessibility shows too little (canvas apps, images).
    static var screenRecordingGranted: Bool { ScreenCapture.hasPermission }

    /// Shows macOS's own prompt once (afterwards: System Settings, Privacy and Security, Screen Recording). Omi
    /// must be relaunched after the owner allows it.
    @discardableResult
    static func requestScreenRecording() -> Bool { ScreenCapture.requestPermission() }
}
