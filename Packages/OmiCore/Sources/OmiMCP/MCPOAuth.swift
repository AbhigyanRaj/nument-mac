import CryptoKit
import Foundation
import Network
import OmiLLM
import OmiSecrets
import Synchronization

// OAuth 2.1 for remote MCP servers (spec "Authorization", 2025-06-18):
// protected-resource metadata (RFC 9728) → authorization-server metadata (RFC 8414 / OIDC) → dynamic client
// registration (RFC 7591) or a static client → authorization code + PKCE (S256) through a 127.0.0.1 loopback
// redirect → tokens with the `resource` indicator (RFC 8707). Tokens live in the SecretStore, never in logs.

public struct OAuthServerInfo: Codable, Sendable, Equatable {
    public var issuer: String?
    public var authorizationEndpoint: String
    public var tokenEndpoint: String
    public var registrationEndpoint: String?
    public var tokenAuthMethods: [String]?
    /// The MCP server URL the tokens are for (`resource` parameter).
    public var resource: String
    public var scope: String?
}

public struct OAuthClient: Codable, Sendable, Equatable {
    public var clientID: String
    public var clientSecret: String?
    /// The redirect URI the client was registered with (dynamic registration).
    public var redirectURI: String?
    public var dynamic: Bool
}

public struct OAuthTokens: Codable, Sendable, Equatable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?
    public var scope: String?
}

/// Everything needed to refresh without the browser. Stored as JSON under `mcp.<id>.oauth`.
public struct OAuthSession: Codable, Sendable, Equatable {
    public var server: OAuthServerInfo
    public var client: OAuthClient
    public var tokens: OAuthTokens
}

/// Settings for one sign-in.
public struct OAuthOptions: Sendable {
    /// A pre-registered client (servers without dynamic registration, e.g. Slack). Nil → dynamic registration.
    public var clientID: String?
    public var clientSecret: String?
    /// Fixed loopback port (static clients register an exact redirect URI). Nil → any free port.
    public var port: UInt16?
    /// Overrides the scope from the challenge / metadata.
    public var scope: String?
    public var clientName: String
    public var timeout: Duration

    public init(clientID: String? = nil, clientSecret: String? = nil, port: UInt16? = nil, scope: String? = nil,
                clientName: String = "Omi", timeout: Duration = .seconds(300)) {
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.port = port
        self.scope = scope
        self.clientName = clientName
        self.timeout = timeout
    }
}

public struct MCPOAuth: Sendable {
    let session: URLSession
    /// Opens the authorization URL (the app: NSWorkspace; tests: an HTTP client that follows the redirect).
    let openURL: @Sendable (URL) async -> Void

    public init(session: URLSession? = nil, openURL: @escaping @Sendable (URL) async -> Void) {
        self.session = session ?? HTTPBits.shared
        self.openURL = openURL
    }

    // MARK: Discovery

    /// Finds the authorization server for an MCP server URL.
    public func discover(serverURL: URL, resourceMetadata: String? = nil, challengeScope: String? = nil) async throws
        -> OAuthServerInfo
    {
        var candidates: [URL] = []
        if let m = resourceMetadata.flatMap(URL.init(string:)) { candidates.append(m) }
        let origin = Self.origin(serverURL)
        let path = serverURL.path == "/" ? "" : serverURL.path
        if !path.isEmpty, let u = URL(string: origin + "/.well-known/oauth-protected-resource" + path) { candidates.append(u) }
        if let u = URL(string: origin + "/.well-known/oauth-protected-resource") { candidates.append(u) }

        var authServer: String?
        var scopes: [String] = []
        var resource = Self.canonical(serverURL)
        for url in candidates {
            guard let json = try? await getJSON(url), let first = json["authorization_servers"]?.arrayValue?.first?.stringValue else {
                continue
            }
            authServer = first
            scopes = (json["scopes_supported"]?.arrayValue ?? []).compactMap(\.stringValue)
            if let r = json["resource"]?.stringValue, !r.isEmpty { resource = r }
            break
        }
        // 2025-03-26 servers without resource metadata: the MCP server's origin is the authorization server.
        let issuer = authServer ?? origin
        let meta = try await authorizationServerMetadata(issuer)
        var info = OAuthServerInfo(
            issuer: meta?["issuer"]?.stringValue ?? issuer,
            authorizationEndpoint: meta?["authorization_endpoint"]?.stringValue ?? origin + "/authorize",
            tokenEndpoint: meta?["token_endpoint"]?.stringValue ?? origin + "/token",
            registrationEndpoint: meta == nil ? origin + "/register" : meta?["registration_endpoint"]?.stringValue,
            tokenAuthMethods: meta?["token_endpoint_auth_methods_supported"]?.arrayValue?.compactMap(\.stringValue),
            resource: resource, scope: nil)
        // Scope: the challenge's, else everything the resource lists, else none.
        if let s = challengeScope, !s.isEmpty { info.scope = s } else if !scopes.isEmpty { info.scope = scopes.joined(separator: " ") }
        if let methods = meta?["code_challenge_methods_supported"]?.arrayValue?.compactMap(\.stringValue), !methods.contains("S256") {
            throw MCPError.oauth("the server doesn't support PKCE")
        }
        return info
    }

    /// RFC 8414 then OIDC discovery, path-aware (`https://auth.example.com/tenant` → `/.well-known/…/tenant`).
    func authorizationServerMetadata(_ issuer: String) async throws -> JSONValue? {
        guard let url = URL(string: issuer) else { return nil }
        let origin = Self.origin(url)
        let path = url.path == "/" ? "" : url.path
        var urls: [String] = []
        if path.isEmpty {
            urls = [origin + "/.well-known/oauth-authorization-server", origin + "/.well-known/openid-configuration"]
        } else {
            urls = [origin + "/.well-known/oauth-authorization-server" + path, origin + "/.well-known/openid-configuration" + path,
                    origin + path + "/.well-known/openid-configuration"]
        }
        for s in urls {
            if let u = URL(string: s), let json = try? await getJSON(u), json["authorization_endpoint"] != nil { return json }
        }
        return nil
    }

    // MARK: Sign-in

    /// Interactive sign-in: registers (if needed), opens the browser, waits for the loopback redirect, exchanges the code.
    public func signIn(_ info: OAuthServerInfo, options: OAuthOptions, previous: OAuthClient? = nil) async throws -> OAuthSession {
        let receiver = try await LoopbackRedirect.start(port: options.port)
        defer { receiver.stop() }
        let redirect = "http://127.0.0.1:\(receiver.port)/callback"
        var info = info
        if let s = options.scope { info.scope = s }

        let client: OAuthClient
        if let id = options.clientID, !id.isEmpty {
            client = OAuthClient(clientID: id, clientSecret: options.clientSecret, redirectURI: redirect, dynamic: false)
        } else if let previous, previous.dynamic, previous.redirectURI == redirect {
            client = previous
        } else {
            client = try await register(info, redirect: redirect, name: options.clientName)
        }

        let verifier = Self.randomURLSafe(48)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URLEncoded
        let state = Self.randomURLSafe(16)
        guard var c = URLComponents(string: info.authorizationEndpoint) else { throw MCPError.oauth("bad authorization endpoint") }
        var items = c.queryItems ?? []
        items += [
            .init(name: "response_type", value: "code"), .init(name: "client_id", value: client.clientID),
            .init(name: "redirect_uri", value: redirect), .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"), .init(name: "state", value: state),
            .init(name: "resource", value: info.resource),
        ]
        if let scope = info.scope, !scope.isEmpty { items.append(.init(name: "scope", value: scope)) }
        c.queryItems = items
        guard let url = c.url else { throw MCPError.oauth("bad authorization URL") }
        await openURL(url)
        let code = try await receiver.code(expectedState: state, timeout: options.timeout)
        var form = ["grant_type": "authorization_code", "code": code, "redirect_uri": redirect, "code_verifier": verifier,
                    "resource": info.resource]
        let tokens = try await tokenRequest(info, client: client, form: &form, previous: nil)
        return OAuthSession(server: info, client: client, tokens: tokens)
    }

    /// Uses the refresh token. Throws `.needsSignIn` when the grant is gone.
    public func refresh(_ session: OAuthSession) async throws -> OAuthSession {
        guard let refresh = session.tokens.refreshToken else { throw MCPError.needsSignIn }
        var form = ["grant_type": "refresh_token", "refresh_token": refresh, "resource": session.server.resource]
        var s = session
        s.tokens = try await tokenRequest(session.server, client: session.client, form: &form, previous: session.tokens)
        return s
    }

    func register(_ info: OAuthServerInfo, redirect: String, name: String) async throws -> OAuthClient {
        guard let endpoint = info.registrationEndpoint.flatMap(URL.init(string:)) else {
            throw MCPError.oauth("this server needs a client ID (it doesn't support automatic registration)")
        }
        var body: JSONObject = [
            "client_name": .string(name), "redirect_uris": [.string(redirect)],
            "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
            "token_endpoint_auth_method": "none", "application_type": "native",
        ]
        if let scope = info.scope { body["scope"] = .string(scope) }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = JSONValue.object(body).serializedData()
        let (data, response) = try await session.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code), let json = try? JSONValue.parse(data), let id = json["client_id"]?.stringValue else {
            throw MCPError.oauth("client registration failed (HTTP \(code))")
        }
        return OAuthClient(clientID: id, clientSecret: json["client_secret"]?.stringValue, redirectURI: redirect, dynamic: true)
    }

    private func tokenRequest(_ info: OAuthServerInfo, client: OAuthClient, form: inout [String: String], previous: OAuthTokens?)
        async throws -> OAuthTokens
    {
        guard let url = URL(string: info.tokenEndpoint) else { throw MCPError.oauth("bad token endpoint") }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        form["client_id"] = client.clientID
        if let secret = client.clientSecret {
            let methods = info.tokenAuthMethods ?? ["client_secret_post"]
            if methods.contains("client_secret_post") || !methods.contains("client_secret_basic") {
                form["client_secret"] = secret
            } else {
                let raw = "\(Self.formEncode(client.clientID)):\(Self.formEncode(secret))"
                req.setValue("Basic \(Data(raw.utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
            }
        }
        req.httpBody = Data(form.sorted { $0.key < $1.key }.map { "\($0.key)=\(Self.formEncode($0.value))" }
            .joined(separator: "&").utf8)
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONValue.parse(data)) ?? .null
        // Slack's user-token endpoint nests the token under `authed_user`.
        let body = json["authed_user"]?["access_token"] != nil ? json["authed_user"] ?? json : json
        guard (200..<300).contains(status), let access = body["access_token"]?.stringValue else {
            let error = json["error"]?.stringValue ?? "HTTP \(status)"
            if error == "invalid_grant" || error == "invalid_token" { throw MCPError.needsSignIn }
            throw MCPError.oauth("token request failed: \(error)")
        }
        let expires = body["expires_in"]?.doubleValue.map { Date().addingTimeInterval($0) }
        return OAuthTokens(accessToken: access, refreshToken: body["refresh_token"]?.stringValue ?? previous?.refreshToken,
                           expiresAt: expires, scope: body["scope"]?.stringValue)
    }

    private func getJSON(_ url: URL) async throws -> JSONValue {
        var req = URLRequest(url: url)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(MCPProtocol.latestVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        req.timeoutInterval = 15
        let (data, response) = try await session.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MCPError.notFound(url.absoluteString) }
        return try JSONValue.parse(data)
    }

    // MARK: Helpers

    static func origin(_ url: URL) -> String {
        var s = "\(url.scheme ?? "https")://\(url.host ?? "")"
        if let port = url.port { s += ":\(port)" }
        return s
    }

    /// RFC 8707 canonical resource URI: lower-case scheme and host, no fragment.
    static func canonical(_ url: URL) -> String {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        let scheme = c.scheme?.lowercased(), host = c.host?.lowercased()
        c.scheme = scheme
        c.host = host
        c.fragment = nil
        return c.string ?? url.absoluteString
    }

    static func randomURLSafe(_ n: Int) -> String {
        var b = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
        return Data(b).base64URLEncoded
    }

    static func formEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

extension Data {
    var base64URLEncoded: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Token holder

/// Hands out a valid access token for one server, refreshing (and saving) it as needed.
public actor OAuthTokenProvider: MCPAuthorizer {
    private var session: OAuthSession
    private let oauth: MCPOAuth
    private let save: @Sendable (OAuthSession) -> Void

    public init(session: OAuthSession, oauth: MCPOAuth, save: @escaping @Sendable (OAuthSession) -> Void) {
        self.session = session
        self.oauth = oauth
        self.save = save
    }

    public func authorization() async throws -> String? {
        if let exp = session.tokens.expiresAt, exp.timeIntervalSinceNow < 60, session.tokens.refreshToken != nil {
            try await refreshNow()
        }
        return "Bearer \(session.tokens.accessToken)"
    }

    /// After a 401: refresh once. Throws `.needsSignIn` when that isn't possible.
    public func refreshNow() async throws {
        session = try await oauth.refresh(session)
        save(session)
    }
}

// MARK: - Loopback redirect

/// A one-shot HTTP listener on 127.0.0.1 that captures `?code=…&state=…` (RFC 8252 loopback redirect).
final class LoopbackRedirect: Sendable {
    let port: UInt16
    private let listener: NWListener
    private let results: AsyncThrowingStream<[URLQueryItem], any Error>
    private let sink: AsyncThrowingStream<[URLQueryItem], any Error>.Continuation

    private init(port: UInt16, listener: NWListener, results: AsyncThrowingStream<[URLQueryItem], any Error>,
                 sink: AsyncThrowingStream<[URLQueryItem], any Error>.Continuation) {
        self.port = port
        self.listener = listener
        self.results = results
        self.sink = sink
    }

    static func start(port fixed: UInt16?) async throws -> LoopbackRedirect {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: fixed.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any)
        params.allowLocalEndpointReuse = true
        let listener: NWListener
        do { listener = try NWListener(using: params) } catch { throw MCPError.oauth("couldn't open the sign-in listener") }
        let (results, sink) = AsyncThrowingStream.makeStream(of: [URLQueryItem].self)
        let (ready, readySink) = AsyncStream.makeStream(of: UInt16?.self)
        listener.stateUpdateHandler = { st in
            switch st {
            case .ready:
                readySink.yield(listener.port?.rawValue)
                readySink.finish()
            case .failed:
                readySink.yield(nil)
                readySink.finish()
            default: break
            }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: .global())
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let text = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                let target = text.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let items = URLComponents(string: "http://127.0.0.1\(target)")?.queryItems ?? []
                let isCallback = target.hasPrefix("/callback")
                let ok = items.contains { $0.name == "code" }
                let message = ok ? "Omi is connected. You can close this tab." : "Sign-in didn't finish. Try again from Omi."
                let html = "<html><head><meta charset=\"utf-8\"><title>Omi</title></head>"
                    + "<body style=\"font:16px -apple-system;padding:40px\">\(message)</body></html>"
                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\n"
                    + "Connection: close\r\n\r\n" + html
                conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in conn.cancel() })
                if isCallback, !items.isEmpty { sink.yield(items) }
            }
        }
        listener.start(queue: .global())
        var port: UInt16?
        for await p in ready { port = p }
        guard let port else {
            listener.cancel()
            throw MCPError.oauth(fixed.map { "port \($0) is busy" } ?? "couldn't open the sign-in listener")
        }
        return LoopbackRedirect(port: port, listener: listener, results: results, sink: sink)
    }

    func code(expectedState: String, timeout: Duration) async throws -> String {
        let sink = self.sink
        let timer = Task {
            try? await Task.sleep(for: timeout)
            sink.finish(throwing: MCPError.timeout("Sign-in"))
        }
        defer { timer.cancel() }
        for try await items in results {
            func value(_ n: String) -> String? { items.first { $0.name == n }?.value }
            if let error = value("error") {
                throw error == "access_denied" ? MCPError.cancelled : MCPError.oauth(value("error_description") ?? error)
            }
            guard value("state") == expectedState else { continue }   // stray or forged request
            if let code = value("code") { return code }
        }
        throw MCPError.cancelled
    }

    func stop() {
        sink.finish()
        listener.cancel()
    }
}
