import Foundation

/// The one internal schema type for tool parameters and structured output (Step 11.3).
/// Converted per provider by `rendered(for:)`.
public indirect enum JSONSchema: Sendable, Equatable {
    case string(description: String? = nil, enumValues: [String]? = nil, format: String? = nil)
    case integer(description: String? = nil, minimum: Int? = nil, maximum: Int? = nil)
    case number(description: String? = nil, minimum: Double? = nil, maximum: Double? = nil)
    case boolean(description: String? = nil)
    case array(items: JSONSchema, description: String? = nil, minItems: Int? = nil, maxItems: Int? = nil)
    case object(properties: [Property], description: String? = nil)
    /// The value may be `null` even when the property is required.
    case nullable(JSONSchema)

    public struct Property: Sendable, Equatable {
        public let name: String
        public let schema: JSONSchema
        public let required: Bool

        public init(_ name: String, _ schema: JSONSchema, required: Bool = true) {
            self.name = name
            self.schema = schema
            self.required = required
        }
    }

    /// Convenience for an object schema.
    public static func object(_ properties: [Property], description: String? = nil) -> JSONSchema {
        .object(properties: properties, description: description)
    }

    /// Wire dialects.
    public enum Dialect: Sendable {
        /// OpenAI `strict: true`: every object has `additionalProperties: false` and lists all properties in
        /// `required`; optional properties become `["type", "null"]` unions.
        case openAIStrict
        /// Gemini OpenAPI subset: upper-case types, `nullable: true`, no `additionalProperties`, string enums only,
        /// `propertyOrdering` to keep output order stable.
        case gemini
        /// Plain JSON Schema (non-strict OpenAI-compatible servers).
        case jsonSchema
    }

    public func rendered(for dialect: Dialect) -> JSONValue {
        render(dialect, nullable: false)
    }

    private var descriptionText: String? {
        switch self {
        case .string(let d, _, _), .integer(let d, _, _), .number(let d, _, _), .boolean(let d),
            .array(_, let d, _, _), .object(_, let d):
            return d
        case .nullable(let inner): return inner.descriptionText
        }
    }

    private func typeValue(_ base: String, _ dialect: Dialect, nullable: Bool) -> JSONValue {
        switch dialect {
        case .gemini: return .string(base.uppercased())
        case .openAIStrict, .jsonSchema:
            return nullable ? .array([.string(base), .string("null")]) : .string(base)
        }
    }

    private func render(_ dialect: Dialect, nullable: Bool) -> JSONValue {
        var o = JSONObject()
        switch self {
        case .nullable(let inner):
            return inner.render(dialect, nullable: true)
        case .string(let description, let enumValues, let format):
            o["type"] = typeValue("string", dialect, nullable: nullable)
            if let description { o["description"] = .string(description) }
            if let enumValues {
                var values = enumValues.map { JSONValue.string($0) }
                if nullable && dialect != .gemini { values.append(.null) }
                o["enum"] = .array(values)
            }
            if let format {
                // Gemini only understands date-time (and enum) formats.
                if dialect != .gemini || format == "date-time" { o["format"] = .string(format) }
            }
        case .integer(let description, let minimum, let maximum):
            o["type"] = typeValue("integer", dialect, nullable: nullable)
            if let description { o["description"] = .string(description) }
            if let minimum { o["minimum"] = .int(minimum) }
            if let maximum { o["maximum"] = .int(maximum) }
        case .number(let description, let minimum, let maximum):
            o["type"] = typeValue("number", dialect, nullable: nullable)
            if let description { o["description"] = .string(description) }
            if let minimum { o["minimum"] = .double(minimum) }
            if let maximum { o["maximum"] = .double(maximum) }
        case .boolean(let description):
            o["type"] = typeValue("boolean", dialect, nullable: nullable)
            if let description { o["description"] = .string(description) }
        case .array(let items, let description, let minItems, let maxItems):
            o["type"] = typeValue("array", dialect, nullable: nullable)
            if let description { o["description"] = .string(description) }
            o["items"] = items.render(dialect, nullable: false)
            if let minItems { o["minItems"] = .int(minItems) }
            if let maxItems { o["maxItems"] = .int(maxItems) }
        case .object(let properties, let description):
            o["type"] = typeValue("object", dialect, nullable: nullable)
            if let description { o["description"] = .string(description) }
            var props = JSONObject()
            for p in properties {
                switch dialect {
                case .openAIStrict:
                    props[p.name] = p.schema.render(dialect, nullable: !p.required)
                case .gemini:
                    props[p.name] = p.schema.render(dialect, nullable: !p.required)
                case .jsonSchema:
                    props[p.name] = p.schema.render(dialect, nullable: false)
                }
            }
            o["properties"] = .object(props)
            let required: [String]
            switch dialect {
            case .openAIStrict: required = properties.map(\.name)
            case .gemini, .jsonSchema: required = properties.filter(\.required).map(\.name)
            }
            if dialect == .openAIStrict || !required.isEmpty {
                o["required"] = .array(required.map { .string($0) })
            }
            switch dialect {
            case .openAIStrict: o["additionalProperties"] = false
            case .gemini:
                if !properties.isEmpty { o["propertyOrdering"] = .array(properties.map { .string($0.name) }) }
            case .jsonSchema: break
            }
        }
        if dialect == .gemini && nullable { o["nullable"] = true }
        return .object(o)
    }

    /// True for an object schema without properties (Gemini rejects empty `properties`, so tools omit `parameters`).
    var isEmptyObject: Bool {
        if case .object(let properties, _) = self { return properties.isEmpty }
        return false
    }
}
