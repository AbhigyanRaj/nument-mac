import Foundation
import Synchronization

/// A JSON scalar for analytics properties.
public enum TelemetryValue: Sendable, Equatable, Codable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let i = try? c.decode(Int.self) { self = .int(i); return }
        if let d = try? c.decode(Double.self) { self = .double(d); return }
        self = .string(try c.decode(String.self))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        }
    }

    init(_ log: LogValue) {
        switch log {
        case .int(let v): self = .int(Int(v))
        case .double(let v): self = .double(v)
        case .bool(let v): self = .bool(v)
        case .token, .identifier: self = .string(log.description)
        }
    }
}

extension TelemetryValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

/// One analytics event (tester builds). `id` is a client UUID so the server can drop duplicates on retry.
public struct TelemetryEvent: Sendable, Equatable, Codable, Identifiable {
    public var id: String
    public var name: String
    /// Milliseconds since 1970.
    public var ts: Int64
    public var props: [String: TelemetryValue]

    public init(id: String = UUID().uuidString.lowercased(), name: String, at date: Date = Date(), props: [String: TelemetryValue] = [:]) {
        self.id = id
        self.name = name
        self.ts = Int64((date.timeIntervalSince1970 * 1000).rounded())
        self.props = props
    }

    public var date: Date { Date(timeIntervalSince1970: Double(ts) / 1000) }
}

/// Analytics hook. Nothing is recorded until the app installs a sink (signed in and the tester agreed in setup).
/// Callers never pass dictated text or audio; request and reply text arrive here already masked.
public enum Telemetry {
    public typealias Sink = @Sendable (TelemetryEvent) -> Void
    private static let sink = Mutex<Sink?>(nil)

    public static func install(_ newSink: Sink?) { sink.withLock { $0 = newSink } }
    public static var isInstalled: Bool { sink.withLock { $0 != nil } }

    public static func record(_ name: String, _ props: [String: TelemetryValue] = [:]) {
        guard let s = sink.withLock({ $0 }) else { return }
        s(TelemetryEvent(name: name, props: props))
    }

    /// `Log.event` names that are also analytics events: (event name, fixed properties). The log line's metadata
    /// (counts, codes, durations; never content, by `LogValue`'s design) is copied as properties.
    static let fromLog: [String: (String, [String: TelemetryValue])] = [
        "app_quitting": ("app_quit", [:]),
        "meeting_notes_started": ("feature_used", ["feature": "meeting_notes"]),
        "voiceid_enrolled": ("feature_used", ["feature": "voice_id"]),
        "proactive_shown": ("feature_used", ["feature": "proactive"]),
        "barge_in_voice": ("feature_used", ["feature": "barge_in"]),
        "voice_pack_installed": ("feature_used", ["feature": "voice_pack"]),
    ]

    static func forwardLogEvent(_ name: String, _ metadata: [(key: String, value: LogValue)]) {
        guard let (event, fixed) = fromLog[name], isInstalled else { return }
        var props = fixed
        for (k, v) in metadata where props[k] == nil { props[k] = TelemetryValue(v) }
        record(event, props)
    }
}
