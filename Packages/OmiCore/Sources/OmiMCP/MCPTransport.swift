import Foundation
import OmiLLM
import Synchronization

/// Where a transport delivers what the server sends.
public struct MCPInbound: Sendable {
    public let message: @Sendable (JSONValue) -> Void
    public let closed: @Sendable (MCPError?) -> Void
    public init(message: @escaping @Sendable (JSONValue) -> Void, closed: @escaping @Sendable (MCPError?) -> Void) {
        self.message = message
        self.closed = closed
    }
}

/// One MCP connection (Streamable HTTP, legacy HTTP+SSE or stdio).
public protocol MCPTransport: AnyObject, Sendable {
    func open(_ inbound: MCPInbound) async throws
    /// Delivers one JSON-RPC message. Throws `MCPError.unauthorized` on 401, `.sessionExpired`, `.sendFailed`.
    func send(_ message: JSONValue) async throws
    /// Called once `initialize` succeeded (HTTP sends `MCP-Protocol-Version` from then on).
    func didInitialize(protocolVersion: String) async
    func close() async
}

/// Supplies the `Authorization` header value ("Bearer …") for HTTP transports.
public protocol MCPAuthorizer: Sendable {
    func authorization() async throws -> String?
}

/// A fixed header (personal access tokens, API keys).
public struct StaticAuthorizer: MCPAuthorizer {
    let value: String
    public init(bearer token: String) { value = "Bearer \(token)" }
    public func authorization() async throws -> String? { value }
}

// MARK: - HTTP helpers

enum HTTPBits {
    /// `WWW-Authenticate: Bearer resource_metadata="…", scope="…"` → (resource_metadata, scope).
    static func challenge(_ header: String?) -> (resourceMetadata: String?, scope: String?) {
        guard let header else { return (nil, nil) }
        func param(_ name: String) -> String? {
            guard let r = header.range(of: name + "=") else { return nil }
            var rest = header[r.upperBound...]
            if rest.first == "\"" {
                rest = rest.dropFirst()
                return rest.firstIndex(of: "\"").map { String(rest[..<$0]) }
            }
            return String(rest.prefix { $0 != "," && $0 != " " })
        }
        return (param("resource_metadata"), param("scope"))
    }

    static func status(_ response: URLResponse) -> (Int, HTTPURLResponse?) {
        let http = response as? HTTPURLResponse
        return (http?.statusCode ?? 0, http)
    }

    /// Reads up to `limit` bytes of a body (error messages).
    static func prefix(_ bytes: URLSession.AsyncBytes, limit: Int = 2_000) async -> String {
        var data = Data()
        do {
            for try await b in bytes {
                data.append(b)
                if data.count >= limit { break }
            }
        } catch {}
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func readAll(_ bytes: URLSession.AsyncBytes, limit: Int = 32_000_000) async throws -> Data {
        var data = Data()
        for try await b in bytes {
            data.append(b)
            if data.count > limit { throw MCPError.protocolError("response too large") }
        }
        return data
    }

    /// Streams SSE events from a byte stream until it ends.
    static func events(_ bytes: URLSession.AsyncBytes, _ onEvent: (SSEEvent) -> Void) async throws {
        var parser = SSEParser()
        var chunk: [UInt8] = []
        chunk.reserveCapacity(4096)
        for try await b in bytes {
            chunk.append(b)
            if b == 0x0A || chunk.count >= 4096 {
                for e in parser.feed(chunk) { onEvent(e) }
                chunk.removeAll(keepingCapacity: true)
            }
        }
        for e in parser.feed(chunk) { onEvent(e) }
        for e in parser.finish() { onEvent(e) }
    }

    /// One session for all MCP traffic (sessions are expensive; transports come and go).
    static let shared = makeSession()

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 24 * 3600
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }

    static func wrap(_ error: any Error) -> MCPError {
        if let e = error as? MCPError { return e }
        if error is CancellationError { return .cancelled }
        if let u = error as? URLError, u.code == .cancelled { return .cancelled }
        return .sendFailed((error as NSError).localizedDescription)
    }
}

// MARK: - Streamable HTTP (2025-03-26+)

/// POST each message; replies come back as JSON or an SSE stream. A GET stream carries server notifications.
public final class StreamableHTTPTransport: MCPTransport, @unchecked Sendable {
    public let url: URL
    private let session: URLSession
    private let authorizer: (any MCPAuthorizer)?
    private let headers: [String: String]
    private struct State {
        var sessionID: String?
        var protocolVersion: String?
        var inbound: MCPInbound?
        var readers: [UUID: Task<Void, Never>] = [:]
        var listener: Task<Void, Never>?
        var closed = false
    }
    private let state = Mutex(State())

    public init(url: URL, authorizer: (any MCPAuthorizer)? = nil, headers: [String: String] = [:], session: URLSession? = nil) {
        self.url = url
        self.authorizer = authorizer
        self.headers = headers
        self.session = session ?? HTTPBits.shared
    }

    public var sessionID: String? { state.withLock { $0.sessionID } }

    public func open(_ inbound: MCPInbound) async throws {
        state.withLock { $0.inbound = inbound }
    }

    private func request(method: String, accept: String) async throws -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(accept, forHTTPHeaderField: "Accept")
        let (sid, version) = state.withLock { ($0.sessionID, $0.protocolVersion) }
        if let sid { req.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id") }
        if let version { req.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let auth = try await authorizer?.authorization() { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        return req
    }

    public func send(_ message: JSONValue) async throws {
        var req = try await request(method: "POST", accept: "application/json, text/event-stream")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = message.serializedData()
        let bytes: URLSession.AsyncBytes, response: URLResponse
        do { (bytes, response) = try await session.bytes(for: req) } catch { throw HTTPBits.wrap(error) }
        let (code, http) = HTTPBits.status(response)
        if let sid = http?.value(forHTTPHeaderField: "Mcp-Session-Id"), !sid.isEmpty {
            state.withLock { $0.sessionID = sid }
        }
        switch code {
        case 200..<300: break
        case 401:
            let c = HTTPBits.challenge(http?.value(forHTTPHeaderField: "WWW-Authenticate"))
            throw MCPError.unauthorized(resourceMetadata: c.resourceMetadata, scope: c.scope)
        case 404 where state.withLock({ $0.sessionID }) != nil:
            state.withLock { $0.sessionID = nil }
            throw MCPError.sessionExpired
        default:
            throw MCPError.http(code, await HTTPBits.prefix(bytes))
        }
        if code == 202 || code == 204 { return }
        let type = http?.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let inbound = state.withLock { $0.inbound }
        if type.contains("text/event-stream") {
            // Read the stream in the background; the response arrives through `inbound`.
            let id = UUID()
            let task = Task { [weak self] in
                do {
                    try await HTTPBits.events(bytes) { e in
                        guard !e.data.isEmpty, let json = try? JSONValue.parse(e.data) else { return }
                        for m in RPCMessage.split(json) { inbound?.message(m) }
                    }
                } catch {}
                self?.state.withLock { _ = $0.readers.removeValue(forKey: id) }
            }
            state.withLock { $0.readers[id] = task }
        } else {
            let data = try await HTTPBits.readAll(bytes)
            guard !data.isEmpty else { return }
            guard let json = try? JSONValue.parse(data) else { throw MCPError.protocolError("body is not JSON") }
            for m in RPCMessage.split(json) { inbound?.message(m) }
        }
    }

    public func didInitialize(protocolVersion: String) async {
        let start = state.withLock { s -> Bool in
            s.protocolVersion = protocolVersion
            return s.listener == nil && !s.closed
        }
        guard start else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.listen()
        }
        state.withLock { $0.listener = task }
    }

    /// Optional server-to-client stream (notifications such as tools/list_changed). 405 means the server has none.
    private func listen() async {
        var failures = 0
        while !Task.isCancelled, failures < 5, !state.withLock({ $0.closed }) {
            do {
                var req = try await request(method: "GET", accept: "text/event-stream")
                req.timeoutInterval = 600
                let (bytes, response) = try await session.bytes(for: req)
                let (code, _) = HTTPBits.status(response)
                if code == 405 || code == 404 || code == 400 { return }
                guard (200..<300).contains(code) else { failures += 1; try await Task.sleep(for: .seconds(5)); continue }
                failures = 0
                let inbound = state.withLock { $0.inbound }
                try await HTTPBits.events(bytes) { e in
                    guard !e.data.isEmpty, let json = try? JSONValue.parse(e.data) else { return }
                    for m in RPCMessage.split(json) { inbound?.message(m) }
                }
            } catch {
                failures += 1
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    public func close() async {
        let (sid, tasks) = state.withLock { s -> (String?, [Task<Void, Never>]) in
            s.closed = true
            let t = Array(s.readers.values) + (s.listener.map { [$0] } ?? [])
            s.readers = [:]
            s.listener = nil
            return (s.sessionID, t)
        }
        tasks.forEach { $0.cancel() }
        guard sid != nil, var req = try? await request(method: "DELETE", accept: "application/json") else { return }
        req.timeoutInterval = 3
        _ = try? await session.data(for: req)
    }
}

// MARK: - Legacy HTTP+SSE (2024-11-05)

/// GET opens an event stream whose first `endpoint` event names the URL to POST messages to.
public final class LegacySSETransport: MCPTransport, @unchecked Sendable {
    public let url: URL
    private let session: URLSession
    private let authorizer: (any MCPAuthorizer)?
    private let headers: [String: String]
    private struct State {
        var endpoint: URL?
        var reader: Task<Void, Never>?
        var closed = false
    }
    private let state = Mutex(State())

    public init(url: URL, authorizer: (any MCPAuthorizer)? = nil, headers: [String: String] = [:], session: URLSession? = nil) {
        self.url = url
        self.authorizer = authorizer
        self.headers = headers
        self.session = session ?? HTTPBits.shared
    }

    public func open(_ inbound: MCPInbound) async throws {
        var req = URLRequest(url: url)
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.timeoutInterval = 600
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let auth = try await authorizer?.authorization() { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        let bytes: URLSession.AsyncBytes, response: URLResponse
        do { (bytes, response) = try await session.bytes(for: req) } catch { throw HTTPBits.wrap(error) }
        let (code, http) = HTTPBits.status(response)
        if code == 401 {
            let c = HTTPBits.challenge(http?.value(forHTTPHeaderField: "WWW-Authenticate"))
            throw MCPError.unauthorized(resourceMetadata: c.resourceMetadata, scope: c.scope)
        }
        guard (200..<300).contains(code) else { throw MCPError.http(code, await HTTPBits.prefix(bytes)) }
        let (endpointStream, endpointSink) = AsyncStream.makeStream(of: URL.self)
        let base = url
        let reader = Task { [weak self] in
            var failure: MCPError? = .transportClosed("the event stream ended")
            do {
                try await HTTPBits.events(bytes) { e in
                    if e.event == "endpoint" {
                        if let u = URL(string: e.data.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: base)?.absoluteURL {
                            endpointSink.yield(u)
                            endpointSink.finish()
                        }
                    } else if let json = try? JSONValue.parse(e.data) {
                        for m in RPCMessage.split(json) { inbound.message(m) }
                    }
                }
            } catch {
                failure = HTTPBits.wrap(error)
            }
            endpointSink.finish()
            if self?.state.withLock({ $0.closed }) == false { inbound.closed(failure == .cancelled ? nil : failure) }
        }
        state.withLock { $0.reader = reader }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(15))
            endpointSink.finish()
        }
        defer { timeout.cancel() }
        var endpoint: URL?
        for await u in endpointStream { endpoint = u; break }
        guard let endpoint else {
            reader.cancel()
            throw MCPError.protocolError("no endpoint event on the SSE stream")
        }
        // The POST endpoint must be on the same origin.
        guard endpoint.host == url.host, endpoint.scheme == url.scheme else {
            reader.cancel()
            throw MCPError.protocolError("endpoint on another origin")
        }
        state.withLock { $0.endpoint = endpoint }
    }

    public func send(_ message: JSONValue) async throws {
        guard let endpoint = state.withLock({ $0.endpoint }) else { throw MCPError.sendFailed("not connected") }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let auth = try await authorizer?.authorization() { req.setValue(auth, forHTTPHeaderField: "Authorization") }
        req.httpBody = message.serializedData()
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: req) } catch { throw HTTPBits.wrap(error) }
        let (code, http) = HTTPBits.status(response)
        if code == 401 {
            let c = HTTPBits.challenge(http?.value(forHTTPHeaderField: "WWW-Authenticate"))
            throw MCPError.unauthorized(resourceMetadata: c.resourceMetadata, scope: c.scope)
        }
        guard (200..<300).contains(code) else {
            throw MCPError.http(code, String(decoding: data.prefix(2_000), as: UTF8.self))
        }
    }

    public func didInitialize(protocolVersion: String) async {}

    public func close() async {
        let reader = state.withLock { s -> Task<Void, Never>? in
            s.closed = true
            return s.reader
        }
        reader?.cancel()
    }
}

// MARK: - stdio

/// Spawns a local server (`npx -y @scope/server`, `uvx …`) and speaks newline-delimited JSON over stdin/stdout.
public final class StdioTransport: MCPTransport, @unchecked Sendable {
    public let command: String
    private let environment: [String: String]
    private let directory: URL?
    private struct State {
        var process: Process?
        var stdin: FileHandle?
        var buffer = Data()
        var stderrTail = Data()
        var closing = false
    }
    private let state = Mutex(State())

    /// - Parameters:
    ///   - command: run with `/bin/zsh -c` (so `npx`, quoting and `&&` work).
    ///   - environment: the full environment (pass the login environment so Homebrew/nvm PATHs resolve).
    public init(command: String, environment: [String: String] = ProcessInfo.processInfo.environment, directory: URL? = nil) {
        self.command = command
        self.environment = environment
        self.directory = directory
        StdioTransport.ignoreSIGPIPE
    }

    /// Writing to a pipe whose reader died must fail with EPIPE, not kill Omi.
    private static let ignoreSIGPIPE: Void = { signal(SIGPIPE, SIG_IGN) }()

    public var processIdentifier: Int32? { state.withLock { $0.process?.processIdentifier } }

    public func open(_ inbound: MCPInbound) async throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-c", command]
        p.environment = environment
        if let directory { p.currentDirectoryURL = directory }
        let input = Pipe(), output = Pipe(), errors = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = errors
        output.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard let self, !data.isEmpty else { return }
            let lines: [Data] = self.state.withLock { s in
                s.buffer.append(data)
                var out: [Data] = []
                while let nl = s.buffer.firstIndex(of: 0x0A) {
                    out.append(s.buffer[s.buffer.startIndex..<nl])
                    s.buffer.removeSubrange(s.buffer.startIndex...nl)
                }
                return out
            }
            for line in lines {
                // Servers sometimes print logs to stdout; anything that isn't JSON is skipped.
                guard !line.isEmpty, let json = try? JSONValue.parse(line) else { continue }
                for m in RPCMessage.split(json) { inbound.message(m) }
            }
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            guard !data.isEmpty else { return }
            self?.state.withLock { s in
                s.stderrTail.append(data)
                if s.stderrTail.count > 4_096 { s.stderrTail = s.stderrTail.suffix(4_096) }
            }
        }
        let outHandle = output.fileHandleForReading, errHandle = errors.fileHandleForReading
        p.terminationHandler = { [weak self] proc in
            outHandle.readabilityHandler = nil
            errHandle.readabilityHandler = nil
            guard let self else { return }
            let (closing, tail) = self.state.withLock { ($0.closing, $0.stderrTail) }
            if closing { inbound.closed(nil); return }
            let last = String(decoding: tail, as: UTF8.self).split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            inbound.closed(.transportClosed("the server exited (code \(proc.terminationStatus))" + (last.isEmpty ? "" : ": \(last.prefix(200))")))
        }
        do { try p.run() } catch { throw MCPError.sendFailed("couldn't start \(command): \(error.localizedDescription)") }
        state.withLock {
            $0.process = p
            $0.stdin = input.fileHandleForWriting
        }
    }

    public func send(_ message: JSONValue) async throws {
        var data = message.serializedData()
        data.append(0x0A)
        try state.withLock { s in
            guard let stdin = s.stdin, s.process?.isRunning == true else { throw MCPError.sendFailed("the server isn't running") }
            do { try stdin.write(contentsOf: data) } catch { throw MCPError.sendFailed("the server stopped reading") }
        }
    }

    public func didInitialize(protocolVersion: String) async {}

    /// Spec shutdown: close stdin, then SIGTERM, then SIGKILL.
    public func close() async {
        let (p, stdin) = state.withLock { s -> (Process?, FileHandle?) in
            s.closing = true
            let r = (s.process, s.stdin)
            s.stdin = nil
            return r
        }
        try? stdin?.close()
        guard let p else { return }
        for _ in 0..<20 where p.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        if p.isRunning { p.terminate() }
        for _ in 0..<20 where p.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
    }
}
