import Foundation
import OmiLLM
import OmiMCP
import OmiPrivacy
import OmiTools

/// Connected MCP servers as agent tools: one pack per server, tools named `<server>.<tool>`.
public struct MCPConnectorTools: DynamicToolProvider {
    let manager: ConnectorManager

    public init(manager: ConnectorManager) { self.manager = manager }

    public func packs() async -> [DynamicPack] {
        await manager.servers().map { s in
            let count = s.tools.count
            let guide = count > 0 ? "\(s.id) (\(s.name), \(count) tools)" : "\(s.id) (\(s.name))"
            return DynamicPack(pack: ToolPack(rawValue: s.id), keywords: Array(Set(s.keywords + [s.id])), guide: guide)
        }
    }

    public func definitions(for pack: ToolPack) async -> [ToolDefinition] {
        guard let server = await manager.server(pack.rawValue) else { return [] }
        let tools = await manager.tools(server.id)
        return MCPToolBridge.definitions(server: server.id, serverName: server.name, tools: tools, manager: manager)
    }
}

/// Turns MCP tool descriptions into `ToolDefinition`s: names, compact descriptions, schemas, risk and the executor.
public enum MCPToolBridge {
    static let maxOutput = 8_000

    public static func definitions(server: String, serverName: String, tools: [MCPTool], manager: ConnectorManager)
        -> [ToolDefinition]
    {
        var used = Set<String>()
        return tools.map { tool in
            var name = toolName(server: server, tool: tool.name)
            var n = 2
            while used.contains(name) {
                name = String(toolName(server: server, tool: tool.name).prefix(58)) + "_\(n)"
                n += 1
            }
            used.insert(name)
            return definition(name: name, server: server, serverName: serverName, tool: tool, manager: manager)
        }
    }

    static func definition(name: String, server: String, serverName: String, tool: MCPTool, manager: ConnectorManager)
        -> ToolDefinition
    {
        let converted = schema(tool.inputSchema)
        let risk = classify(tool)
        let human = humanName(tool, server: server)
        let original = tool.name
        return ToolDefinition(
            name: name, description: compactDescription(tool, serverName: serverName), schema: converted.schema,
            risk: risk.level, timeout: .seconds(60), pack: ToolPack(rawValue: server), sideEffects: risk.level > .safe,
            sendsContent: risk.sendsContent, outputClass: .c2, untrustedOutput: true,
            preview: { _ in
                PreviewText(title: "\(serverName): \(human)", spoken: "\(human.prefix(1).uppercased() + human.dropFirst()) in \(serverName)?",
                            spokenHinglish: "\(serverName) में \(human) कर दूँ?")
            }
        ) { args, _ in
            let payload = arguments(args.values, schema: tool.inputSchema, jsonKeys: converted.jsonKeys)
            do {
                let result = try await manager.callTool(server: server, tool: original, arguments: payload, timeout: .seconds(55))
                return toolResult(result, serverName: serverName)
            } catch let e as MCPError {
                if e == .needsSignIn {
                    return .fail("\(serverName) needs you to sign in again in Settings, Connectors.")
                }
                return .fail("\(serverName): \(e.errorDescription ?? "the call failed.")")
            }
        }
    }

    static func toolResult(_ r: MCPToolResult, serverName: String) -> ToolResult {
        var text = r.text
        if text.count > maxOutput { text = String(text.prefix(maxOutput)) + "\n[truncated]" }
        var data: [String: BridgeJSON] = ["content": .string(text)]
        if let s = r.structured, s.serialized().count <= maxOutput { data["structured"] = JSONBridge.toBridge(s) }
        if r.isError {
            let first = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? "the call failed"
            return .fail("\(serverName): \(first.prefix(200))", data: .object(data))
        }
        return .ok("\(serverName) answered.", data: .object(data))
    }

    // MARK: Names and descriptions

    /// `notion` + `notion-search` → `notion.search`. Wire-safe (`[A-Za-z0-9_-]`, no `__`), at most 64 characters on the wire.
    public static func toolName(server: String, tool: String) -> String {
        var t = tool
        for sep in ["-", "_", "."] where t.lowercased().hasPrefix(server.lowercased() + sep) && t.count > server.count + 1 {
            t = String(t.dropFirst(server.count + 1))
        }
        var out = ""
        for ch in t {
            let ok = ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")
            let c: Character = ok ? ch : "_"
            if c == "_", out.last == "_" { continue }
            out.append(c)
        }
        out = out.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        if out.isEmpty { out = "tool" }
        let room = max(8, 62 - server.count)   // wire name = server + "__" + tool ≤ 64
        return server + "." + String(out.prefix(room))
    }

    /// "create_page" → "create page"; "notion-create-page" in the notion pack → "create page".
    static func humanName(_ tool: MCPTool, server: String? = nil) -> String {
        if let title = tool.title, !title.isEmpty { return title.lowercased() }
        var w = words(tool.name)
        if let server, w.count > 1, w.first == server.lowercased() { w.removeFirst() }
        return w.joined(separator: " ")
    }

    /// First sentence, one line, ≤ 160 characters (MCP descriptions are often whole manuals).
    public static func compactDescription(_ tool: MCPTool, serverName: String) -> String {
        var d = tool.description.replacingOccurrences(of: "\r", with: " ")
        d = d.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("```") }.joined(separator: " ")
        d = d.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
        while d.contains("  ") { d = d.replacingOccurrences(of: "  ", with: " ") }
        if let end = d.range(of: #"[.!?](\s|$)"#, options: .regularExpression), d.distance(from: d.startIndex, to: end.lowerBound) >= 20 {
            d = String(d[..<end.upperBound]).trimmingCharacters(in: .whitespaces)
        }
        if d.count > 160 { d = String(d.prefix(157)).trimmingCharacters(in: .whitespaces) + "…" }
        if d.isEmpty { d = humanName(tool).prefix(1).uppercased() + humanName(tool).dropFirst() + "." }
        return "\(serverName): \(d)"
    }

    // MARK: Risk

    static let readVerbs: Set<String> = [
        "get", "list", "search", "find", "fetch", "read", "query", "view", "describe", "retrieve", "lookup", "show", "count",
        "whoami", "check", "load", "browse", "explore", "inspect", "preview", "summarize", "status", "me", "info", "download",
        "lookup", "resolve_id", "suggest", "validate", "diff", "compare",
    ]
    static let writeVerbs: Set<String> = [
        "create", "update", "delete", "remove", "send", "post", "add", "edit", "move", "archive", "assign", "unassign", "comment",
        "close", "merge", "publish", "upload", "set", "write", "invite", "share", "transition", "reply", "react", "insert",
        "patch", "put", "modify", "rename", "duplicate", "copy", "schedule", "cancel", "approve", "reject", "submit", "fork",
        "push", "star", "unstar", "mark", "reopen", "lock", "unlock", "pin", "unpin", "trash", "restore", "run", "execute",
        "trigger", "deploy", "pay", "transfer", "purchase", "order", "book", "kick", "ban", "join", "leave", "change", "save",
        "append", "toggle", "enable", "disable", "start", "stop", "sync", "import", "revoke", "grant", "dismiss", "label",
        "unlabel", "link", "unlink", "attach", "detach", "convert", "rerun", "retry", "complete", "resolve", "subscribe",
        "unsubscribe", "follow", "unfollow", "mute", "unmute", "request", "release", "tag", "commit", "rollback", "revert",
        "drop", "clear", "reset", "replace", "upsert", "apply", "invoke", "notify", "message", "email", "chat", "draft",
    ]
    static let sendVerbs: Set<String> = ["send", "post", "comment", "reply", "message", "chat", "email", "share", "invite",
                                         "publish", "react", "notify"]
    static let criticalVerbs: Set<String> = ["pay", "transfer", "purchase", "order"]

    /// Read-only tools run freely; anything that creates, changes, deletes or sends asks first. Server annotations are
    /// hints from a third party, so `readOnlyHint` only counts when the name agrees.
    public static func classify(_ tool: MCPTool) -> (level: OmiLLM.RiskLevel, sendsContent: Bool) {
        let tokens = words(tool.name) + words(tool.title ?? "")
        let set = Set(tokens)
        let writes = !set.isDisjoint(with: writeVerbs)
        let sends = !set.isDisjoint(with: sendVerbs)
        if !set.isDisjoint(with: criticalVerbs) { return (.critical, sends) }
        if tool.destructiveHint == true || writes { return (.risky, sends) }
        if tool.readOnlyHint == true { return (.safe, false) }
        if let first = tokens.first, readVerbs.contains(first) { return (.safe, false) }
        if tokens.contains(where: { readVerbs.contains($0) }) { return (.safe, false) }
        return (.risky, false)   // unknown verb: ask
    }

    /// "createPage" / "create-page" / "jira_create_issue" → ["create", "page"], ["jira", "create", "issue"].
    static func words(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var prevLower = false
        for ch in s {
            if ch.isLetter || ch.isNumber {
                if ch.isUppercase, prevLower, !cur.isEmpty {
                    out.append(cur)
                    cur = ""
                }
                cur.append(Character(ch.lowercased()))
                prevLower = ch.isLowercase || ch.isNumber
            } else {
                if !cur.isEmpty { out.append(cur) }
                cur = ""
                prevLower = false
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    // MARK: Schemas

    /// JSON Schema → the agent's schema subset. Properties the subset can't express (free-form objects, unions,
    /// deep nesting) become strings the model fills with JSON; `jsonKeys` lists them so the call decodes them again.
    public static func schema(_ json: OmiLLM.JSONValue) -> (schema: JSONSchema, jsonKeys: Set<String>) {
        guard json["properties"]?.objectValue != nil || json["type"]?.stringValue == "object" else {
            return (.object([.init("arguments", .string(description: "All arguments as a JSON object"), required: false)]), ["*"])
        }
        let required = Set((json["required"]?.arrayValue ?? []).compactMap(\.stringValue))
        var props: [JSONSchema.Property] = []
        var jsonKeys = Set<String>()
        for (key, value) in json["properties"]?.objectValue ?? JSONObject() {
            if let s = convert(value, depth: 1) {
                props.append(.init(key, s, required: required.contains(key)))
            } else {
                jsonKeys.insert(key)
                let d = short(value["description"]?.stringValue)
                props.append(.init(key, .string(description: [d, "JSON value"].compactMap { $0 }.joined(separator: ". ")),
                                   required: required.contains(key)))
            }
        }
        return (.object(props), jsonKeys)
    }

    static func convert(_ s: JSONValue, depth: Int) -> JSONSchema? {
        guard depth <= 4 else { return nil }
        let description = short(s["description"]?.stringValue)
        var type = s["type"]?.stringValue
        var nullable = false
        if let types = s["type"]?.arrayValue?.compactMap(\.stringValue) {
            let real = types.filter { $0 != "null" }
            guard real.count == 1 else { return nil }
            type = real[0]
            nullable = types.contains("null")
        }
        if type == nil, let options = (s["anyOf"] ?? s["oneOf"])?.arrayValue {
            let real = options.filter { $0["type"]?.stringValue != "null" }
            guard real.count == 1 else { return nil }
            var merged = real[0]
            if case .object(var o) = merged, o["description"] == nil, let description { o["description"] = .string(description); merged = .object(o) }
            guard let inner = convert(merged, depth: depth) else { return nil }
            return options.count > real.count ? .nullable(inner) : inner
        }
        if type == nil, let values = s["enum"]?.arrayValue { type = values.allSatisfy { $0.stringValue != nil } ? "string" : nil }
        if type == nil, s["properties"] != nil { type = "object" }
        let result: JSONSchema?
        switch type {
        case "string":
            var values = s["enum"]?.arrayValue?.compactMap(\.stringValue)
            if values == nil, let c = s["const"]?.stringValue { values = [c] }
            let format = s["format"]?.stringValue.flatMap { ["date-time", "date", "email", "uri"].contains($0) ? $0 : nil }
            result = .string(description: description, enumValues: values?.isEmpty == false ? values : nil, format: format)
        case "integer":
            result = .integer(description: description, minimum: s["minimum"]?.intValue, maximum: s["maximum"]?.intValue)
        case "number":
            result = .number(description: description, minimum: s["minimum"]?.doubleValue, maximum: s["maximum"]?.doubleValue)
        case "boolean":
            result = .boolean(description: description)
        case "array":
            guard let items = s["items"], let inner = convert(items, depth: depth + 1) else { return nil }
            result = .array(items: inner, description: description, minItems: s["minItems"]?.intValue, maxItems: s["maxItems"]?.intValue)
        case "object":
            guard let properties = s["properties"]?.objectValue, !properties.isEmpty else { return nil }
            let required = Set((s["required"]?.arrayValue ?? []).compactMap(\.stringValue))
            var props: [JSONSchema.Property] = []
            for (k, v) in properties {
                guard let c = convert(v, depth: depth + 1) else { return nil }
                props.append(.init(k, c, required: required.contains(k)))
            }
            result = .object(props, description: description)
        default:
            result = nil
        }
        guard let result else { return nil }
        return nullable ? .nullable(result) : result
    }

    static func short(_ d: String?) -> String? {
        guard var d = d?.split(whereSeparator: \.isNewline).first.map(String.init)?.trimmingCharacters(in: .whitespaces),
              !d.isEmpty else { return nil }
        if d.count > 200 { d = String(d.prefix(197)) + "…" }
        return d
    }

    // MARK: Arguments

    /// The model's arguments → what the server expects: JSON-string properties decoded, "5" → 5 where the schema says
    /// number, nulls for optional properties dropped.
    public static func arguments(_ values: OmiLLM.JSONValue, schema: OmiLLM.JSONValue, jsonKeys: Set<String>) -> OmiLLM.JSONValue {
        guard case .object(let o) = values else { return .object([:]) }
        if jsonKeys == ["*"] {
            if let s = o["arguments"]?.stringValue, let parsed = try? JSONValue.parse(s), parsed.objectValue != nil { return parsed }
            return o["arguments"]?.objectValue.map(JSONValue.object) ?? .object([:])
        }
        var out = JSONObject()
        for (k, v) in o where v != .null {
            if jsonKeys.contains(k), let s = v.stringValue {
                out[k] = (try? JSONValue.parse(s)).flatMap { p -> JSONValue? in
                    switch p {
                    case .object, .array, .int, .double, .bool: return p
                    default: return nil
                    }
                } ?? v
            } else {
                out[k] = coerce(v, schema["properties"]?[k])
            }
        }
        return .object(out)
    }

    static func coerce(_ v: JSONValue, _ schema: JSONValue?) -> JSONValue {
        guard let schema else { return v }
        let type = schema["type"]?.stringValue
            ?? schema["type"]?.arrayValue?.compactMap(\.stringValue).first { $0 != "null" }
        switch (type, v) {
        case ("integer", .string(let s)): return Int(s.trimmingCharacters(in: .whitespaces)).map(JSONValue.int) ?? v
        case ("integer", .double(let d)) where d.rounded() == d: return .int(Int(d))
        case ("number", .string(let s)): return Double(s.trimmingCharacters(in: .whitespaces)).map(JSONValue.double) ?? v
        case ("boolean", .string(let s)):
            switch s.lowercased() {
            case "true": return true
            case "false": return false
            default: return v
            }
        case ("array", .array(let items)): return .array(items.map { coerce($0, schema["items"]) })
        case ("object", .object(let o)):
            var out = JSONObject()
            for (k, x) in o where x != .null { out[k] = coerce(x, schema["properties"]?[k]) }
            return .object(out)
        default: return v
        }
    }
}
