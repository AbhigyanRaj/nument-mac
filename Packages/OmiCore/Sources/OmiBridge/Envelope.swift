import Foundation

/// Bridge message envelope (implementation.md Appendix D). Kept flat for easy JSON on both sides.
public struct Envelope: Codable, Sendable, Equatable {
    public var v: Int = 1
    public var id: String
    public var type: Kind

    // hello
    public var ext: String?
    public var chrome: String?
    public var profile: Profile?
    // welcome
    public var session: String?
    public var features: [String]?
    // req
    public var cmd: String?
    public var args: JSONValue?
    public var timeoutMs: Int?
    // res
    public var ok: Bool?
    public var data: JSONValue?
    public var error: BridgeErrorPayload?
    // event
    public var kind: String?

    public enum Kind: String, Codable, Sendable { case hello, welcome, req, res, event, ping, pong }

    public struct Profile: Codable, Sendable, Equatable, Hashable {
        public var email: String
        public var id: String
        public init(email: String, id: String) { self.email = email; self.id = id }
    }

    public init(id: String, type: Kind) { self.id = id; self.type = type }

    public static func request(id: String, cmd: String, args: JSONValue, timeoutMs: Int) -> Envelope {
        var e = Envelope(id: id, type: .req)
        e.cmd = cmd; e.args = args; e.timeoutMs = timeoutMs
        return e
    }
    public static func welcome(id: String, session: String) -> Envelope {
        var e = Envelope(id: id, type: .welcome)
        e.session = session; e.features = ["v1"]
        return e
    }
}

public struct BridgeErrorPayload: Codable, Sendable, Equatable, Error {
    public var code: String
    public var message: String
    public init(code: String, message: String) { self.code = code; self.message = message }
}

public enum BridgeError: Error, Equatable, Sendable {
    case notConnected(profile: String?)
    case timeout
    case remote(BridgeErrorPayload)
    case tooLarge
    case closed
}
