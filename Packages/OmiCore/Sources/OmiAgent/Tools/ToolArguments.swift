import Foundation
import OmiLLM
import OmiPrivacy

/// Arguments of one tool call after validation and unmasking (Step 12.3): every string has its mask tokens
/// replaced by real values; arguments that were exactly one token are also kept as references to the entity that
/// produced them (no re-resolution).
public struct ToolArguments: Sendable, Equatable {
    /// Unmasked values, ready for execution and the confirmation card.
    public var values: OmiLLM.JSONValue
    /// Top-level arguments that were exactly one mask token (`"to": "⟨PERSON_1⟩"`) → the real entity.
    public var references: [String: ResolvedReference]

    public init(values: OmiLLM.JSONValue = .object(JSONObject()), references: [String: ResolvedReference] = [:]) {
        self.values = values
        self.references = references
    }

    /// Convenience for tests and the rules path: plain string arguments.
    public init(_ strings: [String: String]) {
        var o = JSONObject()
        for key in strings.keys.sorted() { o[key] = .string(strings[key] ?? "") }
        self.init(values: .object(o))
    }

    public subscript(key: String) -> OmiLLM.JSONValue? {
        guard let v = values[key], !v.isNull else { return nil }
        return v
    }

    public func string(_ key: String) -> String? {
        guard let v = self[key] else { return nil }
        switch v {
        case .string(let s):
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : t
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }

    public func int(_ key: String) -> Int? {
        guard let v = self[key] else { return nil }
        if let i = v.intValue { return i }
        if let d = v.doubleValue { return Int(d.rounded()) }
        if let s = v.stringValue { return Int(s.trimmingCharacters(in: .whitespaces)) ?? Double(s).map { Int($0.rounded()) } }
        return nil
    }

    public func double(_ key: String) -> Double? {
        if let i = int(key) { return Double(i) }
        return string(key).flatMap(Double.init)
    }

    public func bool(_ key: String) -> Bool? {
        guard let v = self[key] else { return nil }
        if let b = v.boolValue { return b }
        switch v.stringValue?.lowercased() {
        case "true", "yes", "on", "1": return true
        case "false", "no", "off", "0": return false
        default: return nil
        }
    }

    public func strings(_ key: String) -> [String] {
        guard let v = self[key] else { return [] }
        if let a = v.arrayValue { return a.compactMap(\.stringValue).filter { !$0.isEmpty } }
        if let s = v.stringValue, !s.isEmpty { return [s] }
        return []
    }

    /// Every string value (for taint checks and money words).
    public var allStrings: [String] { values.allStrings }

    /// Flat "key: value" pairs for the confirmation card, in key order.
    public var displayPairs: [(String, String)] {
        guard let o = values.objectValue else { return [] }
        return o.compactMap { key, value in
            switch value {
            case .null: return nil
            case .string(let s): return (key, s)
            case .array(let a): return (key, a.map { $0.stringValue ?? $0.serialized() }.joined(separator: ", "))
            default: return (key, value.serialized())
            }
        }
    }

    /// Returns a copy with `edits` applied (string values from an edited confirmation card).
    public func applying(_ edits: [String: String]) -> ToolArguments {
        guard !edits.isEmpty, var o = values.objectValue else { return self }
        var refs = references
        for (k, v) in edits {
            o[k] = .string(v)
            refs[k] = nil
        }
        return ToolArguments(values: .object(o), references: refs)
    }
}

/// Validates arguments against a tool's `JSONSchema` (Step 13.5 "validate"). Lenient on numbers given as strings,
/// strict on missing required properties, wrong types and enum values.
enum SchemaValidator {
    static func validate(_ value: JSONValue, against schema: JSONSchema, path: String = "") -> [String] {
        switch schema {
        case .nullable(let inner):
            return value.isNull ? [] : validate(value, against: inner, path: path)
        case .string(_, let enumValues, _):
            guard let s = value.stringValue else { return ["\(label(path)) must be a string"] }
            if let enumValues, !enumValues.contains(s) {
                return ["\(label(path)) must be one of \(enumValues.joined(separator: ", "))"]
            }
            return []
        case .integer(_, let minimum, let maximum):
            let n: Int? = value.intValue ?? value.stringValue.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard let n else { return ["\(label(path)) must be an integer"] }
            if let minimum, n < minimum { return ["\(label(path)) must be ≥ \(minimum)"] }
            if let maximum, n > maximum { return ["\(label(path)) must be ≤ \(maximum)"] }
            return []
        case .number(_, let minimum, let maximum):
            let n: Double? = value.doubleValue ?? value.stringValue.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            guard let n else { return ["\(label(path)) must be a number"] }
            if let minimum, n < minimum { return ["\(label(path)) must be ≥ \(minimum)"] }
            if let maximum, n > maximum { return ["\(label(path)) must be ≤ \(maximum)"] }
            return []
        case .boolean:
            if value.boolValue != nil { return [] }
            if let s = value.stringValue?.lowercased(), ["true", "false"].contains(s) { return [] }
            return ["\(label(path)) must be true or false"]
        case .array(let items, _, let minItems, let maxItems):
            guard let a = value.arrayValue else { return ["\(label(path)) must be a list"] }
            var errors: [String] = []
            if let minItems, a.count < minItems { errors.append("\(label(path)) needs at least \(minItems) items") }
            if let maxItems, a.count > maxItems { errors.append("\(label(path)) allows at most \(maxItems) items") }
            for (i, item) in a.enumerated() { errors += validate(item, against: items, path: "\(path)[\(i)]") }
            return errors
        case .object(let properties, _):
            guard let o = value.objectValue else { return ["\(label(path)) must be an object"] }
            var errors: [String] = []
            for p in properties {
                let child = path.isEmpty ? p.name : "\(path).\(p.name)"
                guard let v = o[p.name], !v.isNull else {
                    if p.required, !isNullable(p.schema) { errors.append("missing \(child)") }
                    continue
                }
                errors += validate(v, against: p.schema, path: child)
            }
            return errors
        }
    }

    private static func isNullable(_ schema: JSONSchema) -> Bool {
        if case .nullable = schema { return true }
        return false
    }

    private static func label(_ path: String) -> String { path.isEmpty ? "arguments" : path }
}
