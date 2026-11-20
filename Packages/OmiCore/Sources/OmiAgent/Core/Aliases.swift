import Foundation
import OmiBridge
import OmiLLM
import OmiPrivacy
import OmiTools

// Several modules OmiAgent imports define the same names (`JSONValue` in OmiLLM and OmiBridge, `RiskLevel` in OmiLLM
// and OmiTools, `UntrustedContent` in OmiLLM and OmiPrivacy). Inside OmiAgent the unqualified names mean the ones
// below; public API spells them out with the module name.

/// The agent's JSON type (tool arguments, request bodies).
typealias JSONValue = OmiLLM.JSONValue
/// The tools' JSON type (`ToolResult.data`, Chrome bridge).
typealias BridgeJSON = OmiBridge.JSONValue
/// Risk levels as the LLM layer and the agent use them (Step 13.6).
typealias RiskLevel = OmiLLM.RiskLevel
typealias UntrustedContent = OmiPrivacy.UntrustedContent

extension OmiLLM.RiskLevel {
    /// Maps OmiTools' risk enum (used by `CommandClass.risk`) to the agent's.
    init(_ tools: OmiTools.RiskLevel) {
        switch tools {
        case .safe: self = .safe
        case .reversible: self = .reversible
        case .risky: self = .risky
        case .critical: self = .critical
        }
    }
}

extension ToolResult {
    /// Full initializer (OmiTools keeps the memberwise one internal).
    static func result(
        ok: Bool, summary: String, data: BridgeJSON = .null, verification: Verification, undo: UndoRecipe? = nil
    ) -> ToolResult {
        var r: ToolResult = ok ? .ok(summary, data: data) : .fail(summary, data: data)
        r.verification = verification
        r.undo = undo
        return r
    }
}

enum JSONBridge {
    /// OmiBridge JSON → OmiLLM JSON (object keys sorted so output is byte-stable).
    static func toLLM(_ value: BridgeJSON) -> JSONValue {
        switch value {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .number(let n):
            if n.rounded() == n, abs(n) < 9e15 { return .int(Int(n)) }
            return .double(n)
        case .string(let s): return .string(s)
        case .array(let a): return .array(a.map(toLLM))
        case .object(let o):
            var out = JSONObject()
            for key in o.keys.sorted() { out[key] = o[key].map(toLLM) ?? .null }
            return .object(out)
        }
    }

    /// OmiLLM JSON → OmiBridge JSON.
    static func toBridge(_ value: JSONValue) -> BridgeJSON {
        switch value {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .int(let i): return .number(Double(i))
        case .double(let d): return .number(d)
        case .string(let s): return .string(s)
        case .array(let a): return .array(a.map(toBridge))
        case .object(let o):
            var out: [String: BridgeJSON] = [:]
            for (k, v) in o { out[k] = toBridge(v) }
            return .object(out)
        }
    }
}

extension JSONValue {
    /// Applies `transform` to every string (keys untouched).
    func mapStrings(_ transform: (String) -> String) -> JSONValue {
        switch self {
        case .string(let s): return .string(transform(s))
        case .array(let a): return .array(a.map { $0.mapStrings(transform) })
        case .object(let o):
            var out = JSONObject()
            for (k, v) in o { out[k] = v.mapStrings(transform) }
            return .object(out)
        default: return self
        }
    }

    /// Every string value, depth first.
    var allStrings: [String] {
        switch self {
        case .string(let s): return [s]
        case .array(let a): return a.flatMap(\.allStrings)
        case .object(let o): return o.flatMap { $0.value.allStrings }
        default: return []
        }
    }

    /// Canonical text (object keys sorted) for hashing and loop detection.
    var canonical: String {
        switch self {
        case .object(let o):
            var sorted = JSONObject()
            for key in o.keys.sorted() { sorted[key] = o[key]?.canonicalValue }
            return JSONValue.object(sorted).serialized()
        default: return canonicalValue.serialized()
        }
    }

    private var canonicalValue: JSONValue {
        switch self {
        case .array(let a): return .array(a.map(\.canonicalValue))
        case .object(let o):
            var sorted = JSONObject()
            for key in o.keys.sorted() { sorted[key] = o[key]?.canonicalValue }
            return .object(sorted)
        default: return self
        }
    }
}
