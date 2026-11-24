import Foundation
import OmiFoundation

/// Where the Nument backend lives. Production by default; `NUMENT_API` / `NUMENT_WEB` (environment) or the
/// `nument.api` / `nument.web` defaults point a build at a test server.
public struct NumentConfig: Sendable, Equatable {
    public static let defaultAPI = URL(string: "https://api.nument.in")!
    public static let defaultWeb = URL(string: "https://nument.in")!
    /// Where the browser sends the sign-in result (registered as the app's URL scheme).
    public static let redirect = "nument://auth"
    public static let apiDefaultsKey = "nument.api"
    public static let webDefaultsKey = "nument.web"

    public var api: URL
    public var web: URL

    public init(api: URL = NumentConfig.defaultAPI, web: URL = NumentConfig.defaultWeb) {
        self.api = api
        self.web = web
    }

    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment,
                               defaults: UserDefaults? = OmiIdentifiers.defaults) -> NumentConfig {
        func pick(_ env: String, _ key: String, _ fallback: URL) -> URL {
            let raw = environment[env] ?? defaults?.string(forKey: key)
            guard let raw, let url = URL(string: raw.trimmingCharacters(in: .whitespaces)), url.scheme == "https" || url.host == "localhost" || url.host == "127.0.0.1" else {
                return fallback
            }
            return url
        }
        return NumentConfig(api: pick("NUMENT_API", apiDefaultsKey, defaultAPI), web: pick("NUMENT_WEB", webDefaultsKey, defaultWeb))
    }

    /// `api` + `path` (path starts with `/`).
    public func endpoint(_ path: String) -> URL {
        var base = api.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        return URL(string: base + path) ?? api
    }

    /// Managed AI: OpenAI Responses and Gemini behind the Nument proxy (the device token is the API key).
    public var openAIBase: URL { endpoint("/v1/ai/openai") }
    public var geminiBase: URL { endpoint("/v1/ai/gemini") }
    /// Sparkle appcast.
    public var appcast: URL { endpoint("/v1/updates/appcast.xml") }
}
