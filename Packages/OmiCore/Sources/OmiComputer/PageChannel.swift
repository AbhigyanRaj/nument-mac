import CoreGraphics
import Foundation
import OmiBridge

/// Transport to the Omi content script in a browser tab. The app uses the extension bridge; the eval harness uses
/// the Chrome DevTools protocol against a throwaway Chrome profile. Arguments and results are JSON bytes.
public protocol PageChannel: Sendable {
    func call(_ cmd: String, args: Data, timeout: Duration) async throws -> Data
}

public enum PageChannelError: Error, Equatable, Sendable {
    case notConnected
    case remote(code: String, message: String)
    case badReply
}

/// `PageChannel` over the extension bridge, optionally pinned to one Chrome profile (by its signed-in email).
public struct BridgePageChannel: PageChannel {
    let bridge: BridgeServer
    let profileEmail: String?

    public init(bridge: BridgeServer, profileEmail: String? = nil) {
        self.bridge = bridge
        self.profileEmail = profileEmail
    }

    public var isConnected: Bool {
        guard let profileEmail else { return !bridge.sessions.isEmpty }
        return bridge.sessions.contains { $0.profile.email.caseInsensitiveCompare(profileEmail) == .orderedSame }
    }

    public func call(_ cmd: String, args: Data, timeout: Duration) async throws -> Data {
        let value = (try? JSONDecoder().decode(JSONValue.self, from: args)) ?? .object([:])
        do {
            let r = try await bridge.request(cmd, args: value, profile: profileEmail, timeout: timeout)
            return try JSONEncoder().encode(r)
        } catch let e as BridgeError {
            switch e {
            case .notConnected: throw PageChannelError.notConnected
            case .remote(let p): throw PageChannelError.remote(code: p.code, message: p.message)
            default: throw PageChannelError.remote(code: "BRIDGE", message: "\(e)")
            }
        }
    }
}

/// `BrowserLink` over the app's bridge: a channel for a connected profile (by email), or the most recent one.
public struct BridgeBrowserLink: BrowserLink {
    let bridge: BridgeServer
    public init(bridge: BridgeServer) { self.bridge = bridge }
    public func channel(profileEmail: String?) -> (any PageChannel)? {
        let ch = BridgePageChannel(bridge: bridge, profileEmail: profileEmail)
        return ch.isConnected ? ch : nil
    }
}

// MARK: - Wire types (content script agent mode)

struct DOMSnapshot: Decodable {
    struct Rect: Decodable { var x: Double; var y: Double; var w: Double; var h: Double }
    struct Element: Decodable {
        var ref: String
        var role: String
        var name: String
        var context: String?
        var value: String?
        var options: [String]?
        var states: [String]?
        var required: Bool?
        var secure: Bool?
        var risky: Bool?
        var inViewport: Bool
        var rect: Rect
        var docY: Double
    }
    struct Text: Decodable {
        var text: String
        var heading: Bool?
        var alert: Bool?
        var inViewport: Bool
        var docY: Double
    }
    struct Viewport: Decodable {
        var screenX: Double, screenY: Double, outerWidth: Double, outerHeight: Double, innerWidth: Double, innerHeight: Double
        var scrollY: Double, scrollHeight: Double
    }
    var title: String
    var url: String
    var viewport: Viewport
    var elements: [Element]
    var texts: [Text]
    var truncated: Bool?
}

struct DOMActResult: Decodable {
    struct Item: Decodable {
        var op: String
        var ok: Bool
        var code: String?
        var error: String?
        var value: String?
        var checked: Bool?
    }
    var results: [Item]
    var url: String?
    var title: String?
}

/// DOM perception: one `page.snapshot` (agent mode) → an `Observation` with screen frames.
public struct DOMPerceiver: Sendable {
    public let channel: any PageChannel
    public init(channel: any PageChannel) { self.channel = channel }

    public func perceive(app: String = "Google Chrome", maxElements: Int = 250) async throws -> Observation {
        let t0 = ContinuousClock.now
        let args = try JSONSerialization.data(withJSONObject: ["mode": "agent", "maxElements": maxElements])
        let data = try await channel.call("page.snapshot", args: args, timeout: .seconds(8))
        let snap = try JSONDecoder().decode(DOMSnapshot.self, from: data)
        var obs = Self.observation(snap, app: app)
        obs.perceiveMs = Int((ContinuousClock.now - t0).milliseconds)
        return obs
    }

    static func observation(_ snap: DOMSnapshot, app: String) -> Observation {
        let v = snap.viewport
        let vp = Geometry.Viewport(screenX: v.screenX, screenY: v.screenY, outerWidth: v.outerWidth, outerHeight: v.outerHeight,
                                   innerWidth: v.innerWidth, innerHeight: v.innerHeight)
        let elements = snap.elements.map { e in
            UIElement(
                id: e.ref, role: e.role, label: e.name, value: e.value, context: e.context, options: e.options, states: e.states ?? [],
                frame: Geometry.screenRect(client: CGRect(x: e.rect.x, y: e.rect.y, width: e.rect.w, height: e.rect.h), viewport: vp),
                inViewport: e.inViewport, secure: e.secure ?? false, risky: e.risky ?? false, required: e.required ?? false, order: e.docY)
        }
        let texts = snap.texts.map { ScreenText($0.text, heading: $0.heading ?? false, alert: $0.alert ?? false, inViewport: $0.inViewport, order: $0.docY) }
        var obs = Observation(layer: .dom, app: app, windowTitle: snap.title, url: snap.url,
                              windowFrame: CGRect(x: v.screenX, y: v.screenY, width: v.outerWidth, height: v.outerHeight),
                              elements: elements, texts: texts, truncated: snap.truncated ?? false)
        obs.scroll = (v.scrollY, v.scrollHeight, v.innerHeight)
        return obs
    }
}

extension Duration {
    var milliseconds: Int64 { components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000 }
}
