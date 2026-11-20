import CryptoKit
import Foundation
import Network
import OmiLLM
import Synchronization

/// A minimal HTTP/1.1 server on 127.0.0.1 for MCP transport and OAuth tests.
final class FakeHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        var method: String
        var path: String
        var query: [String: String]
        var headers: [String: String]
        var body: Data
        var json: JSONValue? { try? JSONValue.parse(body) }
        var form: [String: String] {
            var out: [String: String] = [:]
            for pair in String(decoding: body, as: UTF8.self).split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? String($0) }
                if kv.count == 2 { out[kv[0]] = kv[1] }
            }
            return out
        }
    }

    final class Responder: @unchecked Sendable {
        let connection: NWConnection
        init(_ c: NWConnection) { connection = c }

        func send(_ status: Int, headers: [String: String] = [:], body: Data = Data()) {
            var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
            for (k, v) in headers { head += "\(k): \(v)\r\n" }
            head += "\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { [connection] _ in connection.cancel() })
        }

        func json(_ value: JSONValue, status: Int = 200, headers: [String: String] = [:]) {
            var h = headers
            h["Content-Type"] = "application/json"
            send(status, headers: h, body: value.serializedData())
        }

        /// Starts an open-ended event stream (no Content-Length); padding defeats URLSession's 512-byte sniffing buffer.
        func startStream(headers: [String: String] = [:]) {
            var head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n"
            for (k, v) in headers { head += "\(k): \(v)\r\n" }
            head += "\r\n: " + String(repeating: " ", count: 1024) + "\n\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        }

        func event(_ data: String, name: String? = nil) {
            var s = ""
            if let name { s += "event: \(name)\n" }
            s += "data: \(data)\n\n"
            connection.send(content: Data(s.utf8), completion: .contentProcessed { _ in })
        }

        func end() {
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { [connection] _ in connection.cancel() })
        }

        static func reason(_ s: Int) -> String {
            switch s {
            case 200: "OK"
            case 202: "Accepted"
            case 302: "Found"
            case 400: "Bad Request"
            case 401: "Unauthorized"
            case 404: "Not Found"
            case 405: "Method Not Allowed"
            default: "Status"
            }
        }
    }

    private let listener: NWListener
    let port: UInt16
    let handler: @Sendable (Request, Responder) -> Void

    init(handler: @escaping @Sendable (Request, Responder) -> Void) async throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        self.listener = listener
        self.handler = handler
        let (ready, sink) = AsyncStream.makeStream(of: UInt16.self)
        listener.stateUpdateHandler = { st in
            if case .ready = st, let p = listener.port?.rawValue {
                sink.yield(p)
                sink.finish()
            }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: .global())
            FakeHTTPServer.read(conn, buffer: Data(), handler: handler)
        }
        listener.start(queue: .global())
        var port: UInt16 = 0
        for await p in ready { port = p }
        self.port = port
    }

    var base: String { "http://127.0.0.1:\(port)" }

    func stop() { listener.cancel() }

    private static func read(_ conn: NWConnection, buffer: Data, handler: @escaping @Sendable (Request, Responder) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, complete, error in
            var buf = buffer
            if let data { buf.append(data) }
            if let request = parse(buf) {
                handler(request, Responder(conn))
                return
            }
            if complete || error != nil { conn.cancel(); return }
            read(conn, buffer: buf, handler: handler)
        }
    }

    private static func parse(_ data: Data) -> Request? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[data.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines {
            guard let c = l.firstIndex(of: ":") else { continue }
            headers[l[..<c].lowercased()] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = data[headerEnd.upperBound...]
        guard body.count >= length else { return nil }
        let target = String(first[1])
        let comps = URLComponents(string: "http://x" + target)
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return Request(method: String(first[0]), path: comps?.path ?? target, query: query, headers: headers,
                       body: Data(body.prefix(length)))
    }
}

/// An MCP server over Streamable HTTP (+ a legacy HTTP+SSE endpoint) with an OAuth 2.1 authorization server.
final class FakeMCPHTTP: Sendable {
    struct State {
        var sessions: Set<String> = []
        var requireAuth = false
        var validTokens: Set<String> = []
        var issued = 0
        var registeredClients: [String: String] = [:]   // client_id → redirect_uri
        var codes: [String: (challenge: String, redirect: String, resource: String?)] = [:]
        var refreshTokens: Set<String> = []
        var log: [String] = []
        var protocolHeaders: [String] = []
        var legacy: [String: FakeHTTPServer.Responder] = [:]
        var tokenResources: [String] = []
    }
    let state = Mutex(State())
    private(set) nonisolated(unsafe) var server: FakeHTTPServer!

    static func start(requireAuth: Bool = false) async throws -> FakeMCPHTTP {
        let fake = FakeMCPHTTP()
        fake.state.withLock { $0.requireAuth = requireAuth }
        fake.server = try await FakeHTTPServer { [weak fake] req, res in fake?.handle(req, res) }
        return fake
    }

    var url: String { server.base + "/mcp" }
    var log: [String] { state.withLock { $0.log } }

    func expireSessions() { state.withLock { $0.sessions = [] } }
    func revokeTokens() { state.withLock { $0.validTokens = [] } }

    static let tools: JSONValue = [
        ["name": "list_issues", "description": "List issues.", "inputSchema": ["type": "object", "properties": ["state": ["type": "string"]]]],
        ["name": "create_issue", "description": "Create an issue.", "inputSchema": ["type": "object", "properties": ["title": ["type": "string"]], "required": ["title"]]],
    ]

    private func handle(_ req: FakeHTTPServer.Request, _ res: FakeHTTPServer.Responder) {
        state.withLock { $0.log.append("\(req.method) \(req.path)") }
        let base = server.base
        switch (req.method, req.path) {
        case ("GET", "/.well-known/oauth-protected-resource/mcp"):
            res.json(["resource": .string(base + "/mcp"), "authorization_servers": .array([.string(base + "/auth")]),
                      "scopes_supported": ["read", "write"]])
        case ("GET", "/.well-known/oauth-authorization-server/auth"):
            res.json(["issuer": .string(base + "/auth"), "authorization_endpoint": .string(base + "/auth/authorize"),
                      "token_endpoint": .string(base + "/auth/token"), "registration_endpoint": .string(base + "/auth/register"),
                      "code_challenge_methods_supported": ["S256"], "token_endpoint_auth_methods_supported": ["none"]])
        case ("POST", "/auth/register"):
            let body = req.json
            let redirect = body?["redirect_uris"]?[0]?.stringValue ?? ""
            let id = "client-\(UUID().uuidString.prefix(8))"
            state.withLock { $0.registeredClients[id] = redirect }
            res.json(["client_id": .string(id), "redirect_uris": [.string(redirect)]], status: 201)
        case ("GET", "/auth/authorize"):
            let q = req.query
            let ok = state.withLock { $0.registeredClients[q["client_id"] ?? ""] == q["redirect_uri"] }
            guard ok, q["code_challenge_method"] == "S256", let redirect = q["redirect_uri"], let state = q["state"] else {
                res.send(400)
                return
            }
            let code = "code-\(UUID().uuidString.prefix(6))"
            self.state.withLock { $0.codes[code] = (q["code_challenge"] ?? "", redirect, q["resource"]) }
            res.send(302, headers: ["Location": "\(redirect)?code=\(code)&state=\(state)"])
        case ("POST", "/auth/token"):
            let f = req.form
            if f["grant_type"] == "authorization_code" {
                let entry = state.withLock { $0.codes.removeValue(forKey: f["code"] ?? "") }
                let verifier = f["code_verifier"] ?? ""
                let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
                guard let entry, entry.challenge == challenge, entry.redirect == f["redirect_uri"] else {
                    res.json(["error": "invalid_grant"], status: 400)
                    return
                }
                res.json(issue(resource: f["resource"]))
            } else if f["grant_type"] == "refresh_token", state.withLock({ $0.refreshTokens.contains(f["refresh_token"] ?? "") }) {
                res.json(issue(resource: f["resource"]))
            } else {
                res.json(["error": "invalid_grant"], status: 400)
            }
        case ("POST", "/mcp"):
            handleMCP(req, res)
        case ("GET", "/mcp"):
            res.send(405)
        case ("POST", "/legacy"):
            res.send(405)   // not a Streamable HTTP endpoint → client falls back to SSE
        case ("GET", "/legacy"):
            let sid = UUID().uuidString
            state.withLock { $0.legacy[sid] = res }
            res.startStream()
            res.event("/legacy/messages?sid=\(sid)", name: "endpoint")
        case ("POST", "/legacy/messages"):
            guard let stream = state.withLock({ $0.legacy[req.query["sid"] ?? ""] }), let msg = req.json else { res.send(404); return }
            res.send(202)
            if let reply = reply(msg) { stream.event(reply.serialized(), name: "message") }
        default:
            res.send(404)
        }
    }

    private func issue(resource: String?) -> JSONValue {
        state.withLock { s in
            s.issued += 1
            let at = "at-\(s.issued)", rt = "rt-\(s.issued)"
            s.validTokens.insert(at)
            s.refreshTokens.insert(rt)
            s.tokenResources.append(resource ?? "")
            return ["access_token": .string(at), "token_type": "Bearer", "expires_in": 3600, "refresh_token": .string(rt)]
        }
    }

    private func handleMCP(_ req: FakeHTTPServer.Request, _ res: FakeHTTPServer.Responder) {
        let base = server.base
        let authorized = state.withLock { s -> Bool in
            guard s.requireAuth else { return true }
            let token = req.headers["authorization"]?.replacingOccurrences(of: "Bearer ", with: "") ?? ""
            return s.validTokens.contains(token)
        }
        guard authorized else {
            res.send(401, headers: ["WWW-Authenticate": "Bearer resource_metadata=\"\(base)/.well-known/oauth-protected-resource/mcp\", scope=\"read write\""])
            return
        }
        guard let msg = req.json, let method = msg["method"]?.stringValue else { res.send(400); return }
        if method == "initialize" {
            let sid = UUID().uuidString
            state.withLock { $0.sessions.insert(sid) }
            res.json(reply(msg) ?? .null, headers: ["Mcp-Session-Id": sid])
            return
        }
        let (known, _) = state.withLock { s -> (Bool, Void) in
            s.protocolHeaders.append(req.headers["mcp-protocol-version"] ?? "")
            return (s.sessions.contains(req.headers["mcp-session-id"] ?? ""), ())
        }
        guard known else { res.send(404); return }
        guard msg["id"] != nil else { res.send(202); return }
        guard let r = reply(msg) else { res.send(202); return }
        if method == "tools/list" {
            // Reply over an SSE stream (with a progress notification first).
            res.startStream()
            res.event(JSONValue.object(["jsonrpc": "2.0", "method": "notifications/progress",
                                        "params": ["progressToken": 1, "progress": 1]]).serialized())
            res.event(r.serialized())
            res.end()
        } else {
            res.json(r)
        }
    }

    private func reply(_ msg: JSONValue) -> JSONValue? {
        guard let id = msg["id"], let method = msg["method"]?.stringValue else { return nil }
        let result: JSONValue
        switch method {
        case "initialize":
            result = ["protocolVersion": "2025-06-18", "capabilities": ["tools": [:]], "serverInfo": ["name": "fake-http", "version": "2"]]
        case "tools/list":
            result = ["tools": FakeMCPHTTP.tools]
        case "tools/call":
            let name = msg["params"]?["name"]?.stringValue ?? ""
            let args = msg["params"]?["arguments"] ?? .null
            result = ["content": [["type": "text", "text": .string("\(name) \(args.serialized())")]]]
        case "ping":
            result = [:]
        default:
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found"]]
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }
}
