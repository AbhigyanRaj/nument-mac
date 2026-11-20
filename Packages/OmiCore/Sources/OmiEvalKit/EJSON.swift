import Foundation
import OmiLLM

/// Plain JSON for traces and matching (sorted keys when encoded).
public indirect enum EJSON: Sendable, Equatable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([EJSON])
    case object([String: EJSON])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let n = try? c.decode(Double.self) { self = .number(n) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([EJSON].self) { self = .array(a) }
        else { self = .object(try c.decode([String: EJSON].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .number(let n): if n.rounded() == n, abs(n) < 9e15 { try c.encode(Int(n)) } else { try c.encode(n) }
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public init(_ v: OmiLLM.JSONValue) {
        switch v {
        case .null: self = .null
        case .bool(let b): self = .bool(b)
        case .int(let i): self = .number(Double(i))
        case .double(let d): self = .number(d)
        case .string(let s): self = .string(s)
        case .array(let a): self = .array(a.map(EJSON.init))
        case .object(let o):
            var out: [String: EJSON] = [:]
            for (k, v) in o { out[k] = EJSON(v) }
            self = .object(out)
        }
    }

    /// Parses a JSON text (tool-call arguments); invalid text becomes a string.
    public static func parse(_ text: String) -> EJSON {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return .object([:]) }
        if let v = try? JSONDecoder().decode(EJSON.self, from: Data(t.utf8)) { return v }
        return .string(text)
    }

    public subscript(key: String) -> EJSON? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    public var stringValue: String? {
        switch self {
        case .string(let s): return s
        case .number(let n): return n.clean
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }

    public var numberValue: Double? {
        switch self {
        case .number(let n): return n
        case .string(let s): return Double(s.trimmingCharacters(in: .whitespaces))
        default: return nil
        }
    }

    /// Every string (and number/bool as text) inside.
    public var allStrings: [String] {
        switch self {
        case .null: return []
        case .bool, .number, .string: return stringValue.map { [$0] } ?? []
        case .array(let a): return a.flatMap(\.allStrings)
        case .object(let o): return o.keys.sorted().flatMap { o[$0]?.allStrings ?? [] }
        }
    }

    public func mapStrings(_ f: (String) -> String) -> EJSON {
        switch self {
        case .string(let s): return .string(f(s))
        case .array(let a): return .array(a.map { $0.mapStrings(f) })
        case .object(let o): return .object(o.mapValues { $0.mapStrings(f) })
        default: return self
        }
    }

    public var compact: String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: enc.encode(self), as: UTF8.self)) ?? ""
    }
}
