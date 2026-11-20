import Foundation
import OmiLLM
import Synchronization

/// Requests waiting for a reply. Lives outside the actor so transport threads can resolve them directly.
final class PendingRequests: Sendable {
    private struct Entry {
        let continuation: CheckedContinuation<JSONValue, any Error>
        let timer: Task<Void, Never>?
    }
    private let entries = Mutex<[String: Entry]>([:])
    private let closedError = Mutex<MCPError?>(nil)

    func add(_ id: String, _ c: CheckedContinuation<JSONValue, any Error>, timer: Task<Void, Never>?) {
        if let error = closedError.withLock({ $0 }) {
            timer?.cancel()
            c.resume(throwing: error)
            return
        }
        entries.withLock { $0[id] = Entry(continuation: c, timer: timer) }
    }

    @discardableResult
    func resolve(_ id: String, _ result: Result<JSONValue, MCPError>) -> Bool {
        guard let e = entries.withLock({ $0.removeValue(forKey: id) }) else { return false }
        e.timer?.cancel()
        switch result {
        case .success(let v): e.continuation.resume(returning: v)
        case .failure(let err): e.continuation.resume(throwing: err)
        }
        return true
    }

    func failAll(_ error: MCPError) {
        closedError.withLock { $0 = error }
        let all = entries.withLock { e -> [Entry] in
            let v = Array(e.values)
            e = [:]
            return v
        }
        for e in all {
            e.timer?.cancel()
            e.continuation.resume(throwing: error)
        }
    }

    var isClosed: Bool { closedError.withLock { $0 != nil } }
}

/// An MCP client session over any transport: initialize, tools, resources, notifications, timeouts, cancellation.
/// One client = one session; after the transport closes, make a new client (`MCPConnection` does).
public actor MCPClient {
    public typealias NotificationHandler = @Sendable (_ method: String, _ params: JSONValue) -> Void

    private let transport: any MCPTransport
    private let clientName: String
    private let clientVersion: String
    private let requestTimeout: Duration
    private let pending = PendingRequests()
    private var nextID = 1
    private var onNotification: NotificationHandler?
    private var onClose: (@Sendable (MCPError?) -> Void)?
    public private(set) var server: MCPServerInfo?

    public init(transport: any MCPTransport, clientName: String = "Omi", clientVersion: String = "1.0",
                requestTimeout: Duration = .seconds(30)) {
        self.transport = transport
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.requestTimeout = requestTimeout
    }

    public func setNotificationHandler(_ handler: NotificationHandler?) { onNotification = handler }
    public func setCloseHandler(_ handler: (@Sendable (MCPError?) -> Void)?) { onClose = handler }

    /// False once the transport closed or failed; the owner should reconnect.
    public var isAlive: Bool { !pending.isClosed }

    // MARK: Lifecycle

    /// Opens the transport and runs the `initialize` handshake.
    @discardableResult
    public func start() async throws -> MCPServerInfo {
        let pending = self.pending
        let inbound = MCPInbound(
            message: { [weak self] json in
                guard let message = RPCMessage(json) else { return }
                switch message {
                case .response(let id, let result):
                    pending.resolve(id, result)
                case .request(let id, let method, let params):
                    Task { await self?.answer(id: id, method: method, params: params) }
                case .notification(let method, let params):
                    Task { await self?.notify(method, params) }
                }
            },
            closed: { [weak self] error in
                pending.failAll(error ?? .transportClosed("closed"))
                Task { await self?.closed(error) }
            })
        do {
            try await transport.open(inbound)
        } catch {
            throw HTTPBits.wrap(error)
        }
        let result = try await request("initialize", [
            "protocolVersion": .string(MCPProtocol.latestVersion),
            "capabilities": .object([:]),
            "clientInfo": ["name": .string(clientName), "version": .string(clientVersion)],
        ])
        let version = result["protocolVersion"]?.stringValue ?? MCPProtocol.latestVersion
        guard MCPProtocol.supportedVersions.contains(version) else {
            await transport.close()
            throw MCPError.protocolError("unsupported protocol version \(version)")
        }
        let caps = result["capabilities"]
        let info = MCPServerInfo(
            name: result["serverInfo"]?["name"]?.stringValue ?? "server",
            version: result["serverInfo"]?["version"]?.stringValue ?? "",
            protocolVersion: version, instructions: result["instructions"]?.stringValue,
            hasTools: caps?["tools"] != nil, hasResources: caps?["resources"] != nil,
            toolsListChanged: caps?["tools"]?["listChanged"]?.boolValue ?? false)
        server = info
        await transport.didInitialize(protocolVersion: version)
        try await notification("notifications/initialized")
        return info
    }

    public func close() async {
        pending.failAll(.transportClosed("closed by Omi"))
        await transport.close()
    }

    // MARK: Features

    public func ping() async throws {
        _ = try await request("ping", nil, timeout: .seconds(10))
    }

    /// All tools, following `nextCursor` (at most 50 pages).
    public func listTools() async throws -> [MCPTool] {
        var tools: [MCPTool] = []
        var cursor: String?
        for _ in 0..<50 {
            let result = try await request("tools/list", cursor.map { ["cursor": .string($0)] })
            tools += (result["tools"]?.arrayValue ?? []).compactMap(MCPTool.init)
            cursor = result["nextCursor"]?.stringValue
            if cursor == nil || cursor?.isEmpty == true { break }
        }
        return tools
    }

    public func callTool(_ name: String, arguments: JSONValue, timeout: Duration? = nil) async throws -> MCPToolResult {
        let args: JSONValue = arguments == .null ? .object([:]) : arguments
        let result = try await request("tools/call", ["name": .string(name), "arguments": args], timeout: timeout)
        return MCPToolResult(result)
    }

    public func listResources() async throws -> [MCPResource] {
        var out: [MCPResource] = []
        var cursor: String?
        for _ in 0..<50 {
            let result = try await request("resources/list", cursor.map { ["cursor": .string($0)] })
            for r in result["resources"]?.arrayValue ?? [] {
                guard let uri = r["uri"]?.stringValue else { continue }
                out.append(MCPResource(uri: uri, name: r["name"]?.stringValue ?? uri, description: r["description"]?.stringValue,
                                       mimeType: r["mimeType"]?.stringValue))
            }
            cursor = result["nextCursor"]?.stringValue
            if cursor == nil || cursor?.isEmpty == true { break }
        }
        return out
    }

    /// Text of a resource (binary parts become placeholders).
    public func readResource(_ uri: String) async throws -> String {
        let result = try await request("resources/read", ["uri": .string(uri)])
        return (result["contents"]?.arrayValue ?? []).map { c in
            c["text"]?.stringValue ?? "[\(c["mimeType"]?.stringValue ?? "binary") \(c["uri"]?.stringValue ?? "")]"
        }.joined(separator: "\n")
    }

    // MARK: JSON-RPC

    /// Sends a request and waits for its reply. On timeout or task cancellation the server gets `notifications/cancelled`.
    public func request(_ method: String, _ params: JSONValue?, timeout: Duration? = nil) async throws -> JSONValue {
        let id = nextID
        nextID += 1
        let key = "\(id)"
        let limit = timeout ?? requestTimeout
        let pending = self.pending
        let transport = self.transport
        let message = RPCMessage.request(id: id, method: method, params: params)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSONValue, any Error>) in
                let timer = Task {
                    do { try await Task.sleep(for: limit) } catch { return }
                    if pending.resolve(key, .failure(.timeout(method))) {
                        try? await transport.send(RPCMessage.notification(
                            method: "notifications/cancelled", params: ["requestId": .int(id), "reason": "timeout"]))
                    }
                }
                pending.add(key, c, timer: timer)
                Task {
                    do { try await transport.send(message) } catch { pending.resolve(key, .failure(HTTPBits.wrap(error))) }
                }
            }
        } onCancel: {
            if pending.resolve(key, .failure(.cancelled)) {
                Task {
                    try? await transport.send(RPCMessage.notification(
                        method: "notifications/cancelled", params: ["requestId": .int(id), "reason": "cancelled"]))
                }
            }
        }
    }

    public func notification(_ method: String, _ params: JSONValue? = nil) async throws {
        do { try await transport.send(RPCMessage.notification(method: method, params: params)) } catch { throw HTTPBits.wrap(error) }
    }

    // MARK: Inbound

    /// Server-to-client requests. Omi declares no client capabilities, so only `ping` (and an empty `roots/list`) answer.
    private func answer(id: JSONValue, method: String, params: JSONValue) async {
        let reply: JSONValue
        switch method {
        case "ping": reply = RPCMessage.result(id: id, .object([:]))
        case "roots/list": reply = RPCMessage.result(id: id, ["roots": []])
        default: reply = RPCMessage.error(id: id, code: -32601, message: "Method not found")
        }
        try? await transport.send(reply)
    }

    private func notify(_ method: String, _ params: JSONValue) {
        onNotification?(method, params)
    }

    private func closed(_ error: MCPError?) {
        onClose?(error)
    }
}
