import Foundation
import OmiFoundation
import OmiLLM
import OmiSecrets

/// One configured MCP server. Secrets (tokens, client secrets, env values) are in the SecretStore, never here.
public struct MCPServerConfig: Codable, Sendable, Equatable, Identifiable {
    public enum Transport: Codable, Sendable, Equatable {
        /// Streamable HTTP at `url`; `sseURL` is the legacy HTTP+SSE endpoint to fall back to (default: `url`).
        case http(url: String, sseURL: String?)
        /// A local process started with `/bin/zsh -c command`.
        case stdio(command: String)
    }

    public enum Auth: Codable, Sendable, Equatable {
        case none
        /// OAuth 2.1. `clientID` nil → dynamic client registration. `port` fixes the loopback redirect port.
        case oauth(clientID: String?, port: UInt16?, scope: String?)
        /// A static bearer token (personal access token, API key) from the SecretStore.
        case bearer
    }

    /// Short slug ("notion"); also the tool pack and the tool-name prefix.
    public var id: String
    public var name: String
    public var transport: Transport
    public var auth: Auth
    /// Words that pre-load this server's tools ("notion", "jira").
    public var keywords: [String]
    public var presetID: String?
    /// Tools from the last successful `tools/list` (prompts are built from this without connecting).
    public var tools: [MCPTool]
    public var lastError: String?

    public init(id: String, name: String, transport: Transport, auth: Auth = .none, keywords: [String] = [],
                presetID: String? = nil, tools: [MCPTool] = [], lastError: String? = nil) {
        self.id = id
        self.name = name
        self.transport = transport
        self.auth = auth
        self.keywords = keywords
        self.presetID = presetID
        self.tools = tools
        self.lastError = lastError
    }

    public var detail: String {
        switch transport {
        case .http(let url, _): url
        case .stdio(let command): command
        }
    }
}

/// Secrets supplied when adding a server.
public struct ConnectorSecrets: Sendable {
    public var bearer: String?
    public var clientSecret: String?
    public var environment: [String: String]
    public init(bearer: String? = nil, clientSecret: String? = nil, environment: [String: String] = [:]) {
        self.bearer = bearer
        self.clientSecret = clientSecret
        self.environment = environment
    }
}

public struct ConnectorStatus: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        /// Configured, not connected right now (connects on first use).
        case idle
        case connecting
        case connected
        case needsSignIn
        case error(String)
    }
    public var id: String
    public var name: String
    public var detail: String
    public var state: State
    public var toolCount: Int
    public var presetID: String?

    /// One short line for Settings ("Connected, 12 tools").
    public var summary: String {
        let tools = toolCount == 1 ? "1 tool" : "\(toolCount) tools"
        switch state {
        case .connected: return "Connected, \(tools)"
        case .idle: return toolCount > 0 ? "Ready, \(tools)" : "Not connected"
        case .connecting: return "Connecting…"
        case .needsSignIn: return "Sign in again"
        case .error(let e): return e
        }
    }

    public var ok: Bool {
        switch state {
        case .connected: true
        case .idle: toolCount > 0
        default: false
        }
    }
}

public enum ConnectorSecretKey {
    public static func bearer(_ id: String) -> String { "mcp.\(id).bearer" }
    public static func clientSecret(_ id: String) -> String { "mcp.\(id).clientSecret" }
    public static func environment(_ id: String) -> String { "mcp.\(id).env" }
    public static func oauth(_ id: String) -> String { "mcp.\(id).oauth" }
    static func all(_ id: String) -> [String] { [bearer(id), clientSecret(id), environment(id), oauth(id)] }
}

/// Owns the configured MCP servers: persistence, sign-in, lazy connections, reconnects and tool calls.
public actor ConnectorManager {
    private let storeURL: URL?
    private let secrets: any SecretStore
    private let oauth: MCPOAuth
    private let environment: @Sendable () -> [String: String]
    private let session: URLSession?
    private let requestTimeout: Duration
    private var configs: [MCPServerConfig] = []
    private var clients: [String: MCPClient] = [:]
    private var pendingConnects: [String: Task<MCPClient, any Error>] = [:]
    private var states: [String: ConnectorStatus.State] = [:]
    private var observers: [UUID: @Sendable () -> Void] = [:]
    /// Connections unused this long are closed (local servers are processes; RAM is tight). Reopened on next use.
    private let idleTimeout: Duration
    private var idleTimers: [String: Task<Void, Never>] = [:]

    public init(storeURL: URL?, secrets: any SecretStore, oauth: MCPOAuth,
                environment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
                session: URLSession? = nil, requestTimeout: Duration = .seconds(30), idleTimeout: Duration = .seconds(600)) {
        self.idleTimeout = idleTimeout
        self.storeURL = storeURL
        self.secrets = secrets
        self.oauth = oauth
        self.environment = environment
        self.session = session
        self.requestTimeout = requestTimeout
        if let storeURL, let data = try? Data(contentsOf: storeURL),
           let saved = try? JSONDecoder().decode([MCPServerConfig].self, from: data) {
            configs = saved
        }
    }

    // MARK: Reading

    public func servers() -> [MCPServerConfig] { configs }

    public func server(_ id: String) -> MCPServerConfig? { configs.first { $0.id == id } }

    public func statuses() -> [ConnectorStatus] {
        configs.map { c in
            var state = states[c.id] ?? .idle
            if case .idle = state, let e = c.lastError { state = .error(e) }
            return ConnectorStatus(id: c.id, name: c.name, detail: c.detail, state: state, toolCount: c.tools.count,
                                   presetID: c.presetID)
        }
    }

    /// Called after any status or tool-list change (Settings refreshes).
    @discardableResult
    public func observe(_ f: @escaping @Sendable () -> Void) -> UUID {
        let id = UUID()
        observers[id] = f
        return id
    }

    // MARK: Changing

    /// A free slug for a new server ("notion", "my_server_2").
    public func makeID(for name: String) -> String {
        let base = Self.slug(name)
        var id = base
        var n = 2
        while configs.contains(where: { $0.id == id }) {
            id = "\(base)_\(n)"
            n += 1
        }
        return id
    }

    /// Saves a server (replacing one with the same id) and its secrets, then connects (signing in if needed).
    public func add(_ config: MCPServerConfig, secrets new: ConnectorSecrets = ConnectorSecrets()) async -> ConnectorStatus {
        await drop(config.id)
        for key in ConnectorSecretKey.all(config.id) { try? secrets.delete(key) }
        if let b = new.bearer?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty {
            try? secrets.set(ConnectorSecretKey.bearer(config.id), b)
        }
        if let s = new.clientSecret?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            try? secrets.set(ConnectorSecretKey.clientSecret(config.id), s)
        }
        if !new.environment.isEmpty, let data = try? JSONEncoder().encode(new.environment) {
            try? secrets.set(ConnectorSecretKey.environment(config.id), String(decoding: data, as: UTF8.self))
        }
        configs.removeAll { $0.id == config.id }
        configs.append(config)
        save()
        return await connect(config.id, interactive: true)
    }

    /// Connects now (Settings "Connect" / "Retry") and refreshes the tool list.
    @discardableResult
    public func connect(_ id: String, interactive: Bool = true) async -> ConnectorStatus {
        guard configs.contains(where: { $0.id == id }) else {
            return ConnectorStatus(id: id, name: id, detail: "", state: .error("Not configured"), toolCount: 0)
        }
        do {
            let client = try await client(id, interactive: interactive)
            let tools = try await client.listTools()
            update(id) { $0.tools = tools; $0.lastError = nil }
            setState(id, .connected)
        } catch {
            fail(id, error)
        }
        return statuses().first { $0.id == id }
            ?? ConnectorStatus(id: id, name: id, detail: "", state: .error("Removed"), toolCount: 0)
    }

    /// Signs out and forgets the server and all its secrets.
    public func remove(_ id: String) async {
        await drop(id)
        for key in ConnectorSecretKey.all(id) { try? secrets.delete(key) }
        configs.removeAll { $0.id == id }
        states[id] = nil
        save()
        changed()
    }

    /// Closes every connection (app quit).
    public func shutdown() async {
        for id in Array(clients.keys) { await drop(id) }
    }

    // MARK: Using

    /// The cached tool list; connects and lists when the cache is empty and the server is reachable without sign-in.
    public func tools(_ id: String) async -> [MCPTool] {
        guard let c = server(id) else { return [] }
        if !c.tools.isEmpty { return c.tools }
        _ = await connect(id, interactive: false)
        return server(id)?.tools ?? []
    }

    /// Calls a tool, connecting lazily. Retries once after a dropped session or an expired token.
    public func callTool(server id: String, tool: String, arguments: JSONValue, timeout: Duration = .seconds(60)) async throws
        -> MCPToolResult
    {
        guard configs.contains(where: { $0.id == id }) else { throw MCPError.notFound(id) }
        var attempt = 0
        while true {
            attempt += 1
            do {
                let client = try await client(id, interactive: false)
                let result = try await client.callTool(tool, arguments: arguments, timeout: timeout)
                touch(id)
                setState(id, .connected)
                return result
            } catch let error as MCPError {
                guard attempt == 1 else { fail(id, error); throw error }
                switch error {
                case .unauthorized:
                    await drop(id)
                    guard await refreshToken(id) else { fail(id, MCPError.needsSignIn); throw MCPError.needsSignIn }
                case .sessionExpired, .sendFailed, .transportClosed:
                    // transportClosed may have reached the server; only reconnect, don't resend.
                    await drop(id)
                    if case .transportClosed = error { fail(id, error); throw error }
                default:
                    fail(id, error)
                    throw error
                }
            }
        }
    }

    public func readResource(server id: String, uri: String) async throws -> String {
        try await client(id, interactive: false).readResource(uri)
    }

    public func listResources(server id: String) async throws -> [MCPResource] {
        try await client(id, interactive: false).listResources()
    }

    // MARK: Connections

    private func client(_ id: String, interactive: Bool) async throws -> MCPClient {
        if let c = clients[id], await c.isAlive { return c }
        if let task = pendingConnects[id] { return try await task.value }
        guard let config = server(id) else { throw MCPError.notFound(id) }
        setState(id, .connecting)
        let task = Task { try await self.open(config, interactive: interactive) }
        pendingConnects[id] = task
        defer { pendingConnects[id] = nil }
        do {
            let client = try await task.value
            clients[id] = client
            touch(id)
            return client
        } catch {
            if states[id] == .connecting { states[id] = .idle }
            throw error
        }
    }

    private func open(_ config: MCPServerConfig, interactive: Bool) async throws -> MCPClient {
        let id = config.id
        switch config.transport {
        case .stdio(let command):
            var env = environment()
            if let json = try? secrets.get(ConnectorSecretKey.environment(id)), let data = json.data(using: .utf8),
               let extra = try? JSONDecoder().decode([String: String].self, from: data) {
                env.merge(extra) { _, new in new }
            }
            return try await start(StdioTransport(command: command, environment: env), id: id)
        case .http(let urlString, let sse):
            guard let url = URL(string: urlString), url.scheme == "https" || url.host == "127.0.0.1" || url.host == "localhost"
            else { throw MCPError.invalidConfig("Use an https:// address.") }
            let authorizer = try await authorizer(config, url: url, interactive: interactive)
            do {
                return try await startHTTP(url: url, sse: sse, authorizer: authorizer, id: id)
            } catch MCPError.unauthorized(let meta, let scope) {
                guard case .oauth = config.auth else { throw MCPError.needsSignIn }
                // Stale token: refresh, else sign in again when the owner is present.
                if authorizer != nil, await refreshToken(id) {
                    return try await startHTTP(url: url, sse: sse, authorizer: try await self.authorizer(config, url: url, interactive: false),
                                               id: id)
                }
                guard interactive else { throw MCPError.needsSignIn }
                let fresh = try await signIn(config, url: url, resourceMetadata: meta, scope: scope)
                return try await startHTTP(url: url, sse: sse, authorizer: fresh, id: id)
            }
        }
    }

    /// Streamable HTTP first; a 400/404/405 on initialize means an older HTTP+SSE server.
    private func startHTTP(url: URL, sse: String?, authorizer: (any MCPAuthorizer)?, id: String) async throws -> MCPClient {
        do {
            return try await start(StreamableHTTPTransport(url: url, authorizer: authorizer, session: session), id: id)
        } catch MCPError.http(let code, let body) where [400, 404, 405].contains(code) {
            let sseURL = sse.flatMap(URL.init(string:)) ?? url
            do {
                return try await start(LegacySSETransport(url: sseURL, authorizer: authorizer, session: session), id: id)
            } catch MCPError.http {
                throw MCPError.http(code, body)
            }
        }
    }

    private func start(_ transport: any MCPTransport, id: String) async throws -> MCPClient {
        let client = MCPClient(transport: transport, requestTimeout: requestTimeout)
        await client.setNotificationHandler { [weak self] method, _ in
            guard method == "notifications/tools/list_changed" else { return }
            Task { await self?.connect(id, interactive: false) }
        }
        await client.setCloseHandler { [weak self] error in
            Task { await self?.closed(id, error) }
        }
        do {
            try await client.start()
        } catch {
            await client.close()
            throw error
        }
        return client
    }

    private func closed(_ id: String, _ error: MCPError?) async {
        guard let c = clients[id], await !c.isAlive else { return }
        clients[id] = nil
        setState(id, .idle)
    }

    /// Restarts the idle timer for a connection.
    private func touch(_ id: String) {
        idleTimers[id]?.cancel()
        let timeout = idleTimeout
        idleTimers[id] = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.closeIdle(id)
        }
    }

    private func closeIdle(_ id: String) async {
        idleTimers[id] = nil
        guard clients[id] != nil else { return }
        await drop(id)
        if states[id] == .connected { setState(id, .idle) }
    }

    private func drop(_ id: String) async {
        idleTimers.removeValue(forKey: id)?.cancel()
        if let c = clients.removeValue(forKey: id) { await c.close() }
    }

    // MARK: Auth

    private func authorizer(_ config: MCPServerConfig, url: URL, interactive: Bool) async throws -> (any MCPAuthorizer)? {
        switch config.auth {
        case .none: return nil
        case .bearer:
            guard let token = try? secrets.get(ConnectorSecretKey.bearer(config.id)), !token.isEmpty else { throw MCPError.needsSignIn }
            return StaticAuthorizer(bearer: token)
        case .oauth:
            if let saved = loadSession(config.id) { return tokenProvider(config.id, saved) }
            guard interactive else { throw MCPError.needsSignIn }
            // Probe without a token: the 401 challenge names the resource metadata and scope.
            do {
                let probe = try await start(StreamableHTTPTransport(url: url, session: session), id: config.id)
                await probe.close()
                return nil   // no auth needed after all
            } catch MCPError.unauthorized(let meta, let scope) {
                return try await signIn(config, url: url, resourceMetadata: meta, scope: scope)
            } catch {
                return try await signIn(config, url: url, resourceMetadata: nil, scope: nil)
            }
        }
    }

    private func signIn(_ config: MCPServerConfig, url: URL, resourceMetadata: String?, scope: String?) async throws -> any MCPAuthorizer {
        guard case .oauth(let clientID, let port, let fixedScope) = config.auth else { throw MCPError.needsSignIn }
        let info = try await oauth.discover(serverURL: url, resourceMetadata: resourceMetadata, challengeScope: scope)
        let options = OAuthOptions(clientID: clientID, clientSecret: try? secrets.get(ConnectorSecretKey.clientSecret(config.id)),
                                   port: port, scope: fixedScope)
        let session = try await oauth.signIn(info, options: options, previous: loadSession(config.id)?.client)
        storeSession(config.id, session)
        return tokenProvider(config.id, session)
    }

    private func refreshToken(_ id: String) async -> Bool {
        guard let saved = loadSession(id) else { return false }
        do {
            let fresh = try await oauth.refresh(saved)
            storeSession(id, fresh)
            return true
        } catch {
            return false
        }
    }

    private func tokenProvider(_ id: String, _ session: OAuthSession) -> OAuthTokenProvider {
        let secrets = self.secrets
        return OAuthTokenProvider(session: session, oauth: oauth) { fresh in
            if let data = try? JSONEncoder().encode(fresh) {
                try? secrets.set(ConnectorSecretKey.oauth(id), String(decoding: data, as: UTF8.self))
            }
        }
    }

    private func loadSession(_ id: String) -> OAuthSession? {
        guard let json = try? secrets.get(ConnectorSecretKey.oauth(id)), let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(OAuthSession.self, from: data)
    }

    private func storeSession(_ id: String, _ session: OAuthSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        try? secrets.set(ConnectorSecretKey.oauth(id), String(decoding: data, as: UTF8.self))
    }

    // MARK: State

    private func update(_ id: String, _ change: (inout MCPServerConfig) -> Void) {
        guard let i = configs.firstIndex(where: { $0.id == id }) else { return }
        change(&configs[i])
        save()
    }

    private func setState(_ id: String, _ state: ConnectorStatus.State) {
        guard states[id] != state else { return }
        states[id] = state
        if state == .connected { update(id) { $0.lastError = nil } }
        changed()
    }

    private func fail(_ id: String, _ error: any Error) {
        let e = (error as? MCPError) ?? HTTPBits.wrap(error)
        switch e {
        case .needsSignIn, .unauthorized: setState(id, .needsSignIn)
        case .cancelled: setState(id, .idle)
        default:
            let message = Self.short(e)
            update(id) { $0.lastError = message }
            setState(id, .error(message))
        }
    }

    private func changed() {
        for f in observers.values { f() }
    }

    private func save() {
        guard let storeURL else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(configs) else { return }
        try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: storeURL, options: [.atomic])
    }

    static func short(_ e: MCPError) -> String {
        let text = e.errorDescription ?? "Couldn't connect."
        return text.count > 140 ? String(text.prefix(137)) + "…" : text
    }

    /// "Google Drive" → "google_drive"; never empty, starts with a letter.
    public static func slug(_ name: String) -> String {
        var out = ""
        for ch in name.lowercased() {
            if ch.isASCII && (ch.isLetter || ch.isNumber) { out.append(ch) } else if !out.isEmpty, out.last != "_" { out.append("_") }
        }
        while out.hasSuffix("_") { out.removeLast() }
        if out.isEmpty || out.first?.isLetter == false { out = "mcp" + (out.isEmpty ? "" : "_" + out) }
        return String(out.prefix(24))
    }
}
