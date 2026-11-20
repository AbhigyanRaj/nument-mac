import Foundation
import OmiLLM

// Model Context Protocol (MCP) client: JSON-RPC 2.0 framing, shared types and errors.
// Spec: https://modelcontextprotocol.io/specification (2025-06-18; 2025-03-26 and 2024-11-05 servers also work).

public enum MCPProtocol {
    /// The version Omi asks for; the server may answer with an older one it supports.
    public static let latestVersion = "2025-06-18"
    public static let supportedVersions: Set<String> = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
}

public enum MCPError: Error, Equatable, Sendable, LocalizedError {
    /// HTTP 401. `resourceMetadata` and `scope` come from the `WWW-Authenticate` challenge.
    case unauthorized(resourceMetadata: String?, scope: String?)
    /// HTTP 404 for a request carrying `Mcp-Session-Id`: start a new session.
    case sessionExpired
    /// The message never reached the server (connection refused, process gone).
    case sendFailed(String)
    /// The connection dropped while waiting.
    case transportClosed(String)
    case http(Int, String)
    case timeout(String)
    case rpc(code: Int, message: String)
    case protocolError(String)
    case needsSignIn
    case oauth(String)
    case cancelled
    case notFound(String)
    case invalidConfig(String)

    public var errorDescription: String? {
        switch self {
        case .unauthorized: "The server needs you to sign in."
        case .sessionExpired: "The server ended the session."
        case .sendFailed(let s): "Couldn't reach the server: \(s)"
        case .transportClosed(let s): "The connection closed: \(s)"
        case .http(let code, let s): s.isEmpty ? "The server answered with HTTP \(code)." : "HTTP \(code): \(s)"
        case .timeout(let what): "\(what) timed out."
        case .rpc(_, let message): message
        case .protocolError(let s): "Unexpected reply from the server: \(s)"
        case .needsSignIn: "Sign in again in Settings, Connectors."
        case .oauth(let s): "Sign-in failed: \(s)"
        case .cancelled: "Cancelled."
        case .notFound(let s): "Not found: \(s)"
        case .invalidConfig(let s): s
        }
    }

    /// Worth one reconnect + retry (the request was not processed).
    var isRetryable: Bool {
        switch self {
        case .sessionExpired, .sendFailed: true
        default: false
        }
    }
}

/// One incoming JSON-RPC message.
enum RPCMessage: Sendable {
    case response(id: String, result: Result<JSONValue, MCPError>)
    case request(id: JSONValue, method: String, params: JSONValue)
    case notification(method: String, params: JSONValue)

    init?(_ json: JSONValue) {
        guard case .object(let o) = json else { return nil }
        let method = o["method"]?.stringValue
        if let method {
            if let id = o["id"], id != .null {
                self = .request(id: id, method: method, params: o["params"] ?? .null)
            } else {
                self = .notification(method: method, params: o["params"] ?? .null)
            }
            return
        }
        guard let id = o["id"].map(RPCMessage.key) else { return nil }
        if let error = o["error"] {
            let code = error["code"]?.intValue ?? -32603
            let message = error["message"]?.stringValue ?? "error \(code)"
            self = .response(id: id, result: .failure(.rpc(code: code, message: message)))
        } else {
            self = .response(id: id, result: .success(o["result"] ?? .null))
        }
    }

    /// Ids may be numbers or strings; both map to one string key.
    static func key(_ id: JSONValue) -> String {
        switch id {
        case .int(let i): "\(i)"
        case .double(let d): d.rounded() == d ? "\(Int(d))" : "\(d)"
        case .string(let s): s
        default: id.serialized()
        }
    }

    static func request(id: Int, method: String, params: JSONValue?) -> JSONValue {
        var o: JSONObject = ["jsonrpc": "2.0", "id": .int(id), "method": .string(method)]
        if let params { o["params"] = params }
        return .object(o)
    }

    static func notification(method: String, params: JSONValue?) -> JSONValue {
        var o: JSONObject = ["jsonrpc": "2.0", "method": .string(method)]
        if let params { o["params"] = params }
        return .object(o)
    }

    static func result(id: JSONValue, _ result: JSONValue) -> JSONValue {
        .object(["jsonrpc": "2.0", "id": id, "result": result])
    }

    static func error(id: JSONValue, code: Int, message: String) -> JSONValue {
        .object(["jsonrpc": "2.0", "id": id, "error": ["code": .int(code), "message": .string(message)]])
    }

    /// A body may hold one message or a JSON-RPC batch (2025-03-26).
    static func split(_ json: JSONValue) -> [JSONValue] {
        if case .array(let items) = json { return items }
        return [json]
    }
}

// MARK: - Public data

/// A tool as the server describes it (cached in the connector list so prompts can be built without a connection).
public struct MCPTool: Codable, Sendable, Equatable {
    public var name: String
    public var title: String?
    public var description: String
    /// The JSON Schema of the arguments, serialized.
    public var inputSchemaJSON: String
    public var readOnlyHint: Bool?
    public var destructiveHint: Bool?
    public var openWorldHint: Bool?

    public init(name: String, title: String? = nil, description: String = "", inputSchemaJSON: String = #"{"type":"object"}"#,
                readOnlyHint: Bool? = nil, destructiveHint: Bool? = nil, openWorldHint: Bool? = nil) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchemaJSON = inputSchemaJSON
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.openWorldHint = openWorldHint
    }

    init?(_ json: JSONValue) {
        guard let name = json["name"]?.stringValue else { return nil }
        let annotations = json["annotations"]
        self.init(
            name: name, title: json["title"]?.stringValue ?? annotations?["title"]?.stringValue,
            description: json["description"]?.stringValue ?? "",
            inputSchemaJSON: (json["inputSchema"] ?? ["type": "object"]).serialized(),
            readOnlyHint: annotations?["readOnlyHint"]?.boolValue, destructiveHint: annotations?["destructiveHint"]?.boolValue,
            openWorldHint: annotations?["openWorldHint"]?.boolValue)
    }

    public var inputSchema: JSONValue { (try? JSONValue.parse(inputSchemaJSON)) ?? ["type": "object"] }
}

/// The result of `tools/call`.
public struct MCPToolResult: Sendable, Equatable {
    public var isError: Bool
    /// Text content joined; images and binary resources become short placeholders.
    public var text: String
    public var structured: JSONValue?

    public init(isError: Bool, text: String, structured: JSONValue? = nil) {
        self.isError = isError
        self.text = text
        self.structured = structured
    }

    init(_ json: JSONValue) {
        var pieces: [String] = []
        for item in json["content"]?.arrayValue ?? [] {
            switch item["type"]?.stringValue {
            case "text": if let t = item["text"]?.stringValue { pieces.append(t) }
            case "image": pieces.append("[image \(item["mimeType"]?.stringValue ?? "")]")
            case "audio": pieces.append("[audio \(item["mimeType"]?.stringValue ?? "")]")
            case "resource":
                let r = item["resource"]
                if let t = r?["text"]?.stringValue { pieces.append(t) } else { pieces.append("[file \(r?["uri"]?.stringValue ?? "")]") }
            case "resource_link":
                let name = item["name"]?.stringValue ?? item["title"]?.stringValue ?? ""
                pieces.append("[link \(name) \(item["uri"]?.stringValue ?? "")]")
            default: break
            }
        }
        let structured = json["structuredContent"].flatMap { $0 == .null ? nil : $0 }
        if pieces.isEmpty, let structured { pieces.append(structured.serialized()) }
        self.init(isError: json["isError"]?.boolValue ?? false, text: pieces.joined(separator: "\n"), structured: structured)
    }
}

public struct MCPResource: Sendable, Equatable {
    public var uri: String
    public var name: String
    public var description: String?
    public var mimeType: String?
    public init(uri: String, name: String, description: String? = nil, mimeType: String? = nil) {
        self.uri = uri
        self.name = name
        self.description = description
        self.mimeType = mimeType
    }
}

public struct MCPServerInfo: Sendable, Equatable {
    public var name: String
    public var version: String
    public var protocolVersion: String
    public var instructions: String?
    public var hasTools: Bool
    public var hasResources: Bool
    public var toolsListChanged: Bool
}
