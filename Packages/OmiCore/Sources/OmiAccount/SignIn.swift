import CryptoKit
import Foundation

/// PKCE (RFC 7636, S256): the browser gets only the challenge; the app keeps the verifier for the code exchange.
public struct PKCE: Sendable, Equatable {
    public static let method = "S256"
    public let verifier: String
    public let challenge: String

    public init(verifier: String) {
        self.verifier = verifier
        self.challenge = Self.challenge(for: verifier)
    }

    /// 32 random bytes → a 43-character base64url verifier.
    public static func generate() -> PKCE { PKCE(verifier: randomURLSafe(bytes: 32)) }

    public static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    public static func randomURLSafe(bytes: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL(Data((0..<bytes).map { _ in UInt8.random(in: 0...255, using: &generator) }))
    }

    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

public enum SignInError: Error, Equatable, Sendable {
    /// Not a `nument://auth` link.
    case notAuthCallback
    /// A link from another sign-in attempt (or forged): its `state` doesn't match.
    case stateMismatch
    case missingCode
    /// The website said no (`error=` in the callback), e.g. `access_denied`, `not_invited`.
    case denied(String)
    /// The code exchange failed (network or server).
    case exchangeFailed(String)

    public var userMessage: String {
        switch self {
        case .notAuthCallback, .stateMismatch, .missingCode:
            return "That sign-in link didn't match. Try signing in again."
        case .denied(let reason):
            return reason == "not_invited" ? "This email isn't on the tester list yet. Ask the Nument team for an invite."
                : "Sign-in was cancelled. Try again when you're ready."
        case .exchangeFailed:
            return "Couldn't finish signing in. Check your internet and try again."
        }
    }
}

/// One browser sign-in attempt (like Claude Code's): open the login page with a fresh state and PKCE challenge,
/// then accept only the `nument://auth?code=…&state=…` callback that carries the same state.
public struct SignInRequest: Sendable, Equatable {
    public let state: String
    public let pkce: PKCE
    public let deviceID: String
    public let deviceName: String
    public let appVersion: String

    public init(deviceID: String, deviceName: String, appVersion: String,
                state: String = PKCE.randomURLSafe(bytes: 24), pkce: PKCE = .generate()) {
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.appVersion = appVersion
        self.state = state
        self.pkce = pkce
    }

    /// `https://nument.in/login?state=&challenge=&device=&name=&v=&redirect=nument://auth`
    public func loginURL(web: URL) -> URL {
        var base = web.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        var c = URLComponents(string: base + "/login") ?? URLComponents()
        c.queryItems = [
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "challenge", value: pkce.challenge),
            URLQueryItem(name: "device", value: deviceID),
            URLQueryItem(name: "name", value: deviceName),
            URLQueryItem(name: "v", value: appVersion),
            URLQueryItem(name: "redirect", value: NumentConfig.redirect),
        ]
        // `+` is legal in a query but read as a space by many servers.
        c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return c.url ?? web
    }

    /// Whether a URL is a sign-in callback at all (scheme `nument`, host `auth`).
    public static func isCallback(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "nument" && (url.host?.lowercased() == "auth" || url.path == "auth" || url.path == "/auth")
    }

    /// The authorization code from the callback, after checking the state.
    public func code(from url: URL) throws(SignInError) -> String {
        guard Self.isCallback(url) else { throw .notAuthCallback }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard value("state") == state else { throw .stateMismatch }
        if let error = value("error"), !error.isEmpty { throw .denied(error) }
        guard let code = value("code"), !code.isEmpty else { throw .missingCode }
        return code
    }
}
