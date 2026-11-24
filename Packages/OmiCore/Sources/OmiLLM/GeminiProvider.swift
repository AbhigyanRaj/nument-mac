import Foundation
import OmiFoundation

/// Fallback provider: Gemini `streamGenerateContent?alt=sse` with `x-goog-api-key`. Step 11.2.
public struct GeminiProvider: LLMProvider {
    public let id: ProviderID
    private let endpoint: ProviderEndpoint
    private let transport: any HTTPTransport
    /// `generationConfig.temperature`; nil leaves the model default (Gemini 3 recommends its default).
    private let temperature: Double?

    /// Gemini 3 rejects a function-call turn without the `thoughtSignature` it issued. History that came from
    /// another provider has none, so this documented placeholder is sent instead.
    public static let placeholderSignature = "skip_thought_signature_validator"

    public init(
        id: ProviderID = .gemini, endpoint: ProviderEndpoint, transport: any HTTPTransport, temperature: Double? = nil
    ) {
        self.id = id
        self.endpoint = endpoint
        self.transport = transport
        self.temperature = temperature
    }

    public func stream(_ request: LLMRequest, model: ModelID) -> AsyncThrowingStream<LLMEvent, any Error> {
        let endpoint = endpoint
        let id = id
        let temperature = temperature
        let decoder = GeminiDecoder(toolNames: ToolNameCodec.table(for: request.tools))
        return ProviderStreaming.run(transport: transport, decoder: decoder) {
            let body = Self.makeBody(request, temperature: temperature)
            // The ET gateway 404s Gemini POSTs authenticated only by header, so the key also goes in `?key=`.
            // URLs are never logged or recorded; `LLMError` scrubs `key=` from any transport message.
            let key = try endpoint.apiKey(for: id)
            let path = "/v1beta/models/\(model.rawValue):streamGenerateContent?alt=sse&key=\(Self.queryEscape(key))"
            return ProviderStreaming.jsonRequest(url: try endpoint.url(path), body: body,
                                                 headers: endpoint.extraHeaders(job: request.job, key: key).merging(["x-goog-api-key": key]) { _, b in b })
        }
    }

    /// Non-streaming `generateContent` with a caller-built body, for tools the `LLMRequest` shape doesn't cover
    /// (the computer-use tool). Non-2xx → `LLMError.http` (message scrubbed of the key).
    public func generateContent(body: JSONValue, model: ModelID) async throws -> JSONValue {
        let key = try endpoint.apiKey(for: id)
        let path = "/v1beta/models/\(model.rawValue):generateContent?key=\(Self.queryEscape(key))"
        var request = ProviderStreaming.jsonRequest(url: try endpoint.url(path), body: body,
                                                    headers: endpoint.extraHeaders(job: .computerVision, key: key).merging(["x-goog-api-key": key]) { _, b in b })
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 60
        let (head, data): (HTTPResponseHead, Data)
        do {
            (head, data) = try await transport.data(request)
        } catch {
            throw LLMError.wrap(error)
        }
        guard head.isSuccess else { throw LLMError.fromHTTP(status: head.status, headers: head.headers, body: data, now: Date()) }
        do { return try JSONValue.parse(data) } catch { throw LLMError.decoding("generateContent reply is not JSON") }
    }

    public func listModels() async throws -> [ModelID] {
        var models: [ModelID] = []
        var pageToken: String?
        repeat {
            var path = "/v1beta/models?pageSize=1000"
            if let pageToken { path += "&pageToken=\(pageToken)" }
            let json = try await ProviderStreaming.getJSON(transport: transport, request: try getRequest(path))
            for model in json["models"]?.arrayValue ?? [] {
                if let name = model["name"]?.stringValue {
                    models.append(ModelID(name.hasPrefix("models/") ? String(name.dropFirst(7)) : name))
                }
            }
            pageToken = json["nextPageToken"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
        } while pageToken != nil && models.count < 5_000
        return models
    }

    public func prewarm() async {
        guard let request = try? getRequest("/v1beta/models?pageSize=1") else { return }
        _ = try? await transport.data(request)
    }

    static func queryEscape(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func getRequest(_ path: String) throws -> URLRequest {
        var request = URLRequest(url: try endpoint.url(path))
        let key = try endpoint.apiKey(for: id)
        request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        for (k, v) in endpoint.extraHeaders(job: nil, key: key) { request.setValue(v, forHTTPHeaderField: k) }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    // MARK: Body

    public static func makeBody(_ request: LLMRequest, temperature: Double? = nil) -> JSONValue {
        var body = JSONObject()
        let systemText = request.messages.filter { $0.role == .system }.map(\.text).joined(separator: "\n\n")
        if !systemText.isEmpty {
            body["systemInstruction"] = ["parts": [["text": .string(systemText)]]]
        }
        body["contents"] = .array(contents(request.messages))
        let tools = request.tools.sorted { $0.name < $1.name }
        if !tools.isEmpty {
            let declarations: [JSONValue] = tools.map { tool in
                var d: JSONObject = ["name": .string(ToolNameCodec.wire(tool.name)), "description": .string(tool.description)]
                if !tool.schema.isEmptyObject { d["parameters"] = tool.schema.rendered(for: .gemini) }
                return .object(d)
            }
            body["tools"] = [["functionDeclarations": .array(declarations)]]
            body["toolConfig"] = ["functionCallingConfig": ["mode": "AUTO"]]
        }
        var generation = JSONObject()
        generation["maxOutputTokens"] = .int(request.maxOutputTokens)
        if let temperature { generation["temperature"] = .double(temperature) }
        if let effort = request.reasoningEffort {
            // Gemini 3: thinkingLevel low/medium/high (minimal is model-dependent); "none" = thinkingBudget 0.
            generation["thinkingConfig"] =
                effort == .none ? ["thinkingBudget": 0] : ["thinkingLevel": .string(effort.rawValue)]
        }
        if let format = request.responseFormat {
            generation["responseMimeType"] = "application/json"
            generation["responseSchema"] = format.schema.rendered(for: .gemini)
        }
        body["generationConfig"] = .object(generation)
        return .object(body)
    }

    static func contents(_ messages: [Message]) -> [JSONValue] {
        var contents: [(role: String, parts: [JSONValue])] = []
        func append(_ role: String, _ parts: [JSONValue]) {
            guard !parts.isEmpty else { return }
            if let last = contents.last, last.role == role {
                contents[contents.count - 1].parts += parts
            } else {
                contents.append((role, parts))
            }
        }
        for message in messages where message.role != .system {
            var modelParts: [JSONValue] = []
            var userParts: [JSONValue] = []
            let callsHaveSignature = message.parts.contains {
                if case .toolCall(_, _, _, let sig) = $0 { return sig != nil }
                return false
            }
            var placedPlaceholder = false
            for part in message.parts {
                switch part {
                case .text(let t):
                    if message.role == .assistant { modelParts.append(["text": .string(t)]) } else {
                        userParts.append(["text": .string(t)])
                    }
                case .image(let png, _):
                    userParts.append(["inlineData": ["mimeType": .string(ImageMime.sniff(png)), "data": .string(png.base64EncodedString())]])
                case .toolCall(let id, let name, let args, let signature):
                    let parsed = (try? JSONValue.parse(args)) ?? [:]
                    var p: JSONObject = [
                        "functionCall": ["name": .string(ToolNameCodec.wire(name)), "args": parsed, "id": .string(id)]
                    ]
                    if let signature {
                        p["thoughtSignature"] = .string(signature)
                    } else if !callsHaveSignature && !placedPlaceholder {
                        p["thoughtSignature"] = .string(placeholderSignature)
                        placedPlaceholder = true
                    }
                    modelParts.append(.object(p))
                case .toolResult(let id, let name, let json, let untrusted):
                    let response: JSONValue
                    if untrusted {
                        response = ["content": .string(UntrustedContent.toolOutput(name: name, json: json, untrusted: true))]
                    } else if let parsed = try? JSONValue.parse(json), parsed.objectValue != nil {
                        response = parsed
                    } else if let parsed = try? JSONValue.parse(json) {
                        response = ["result": parsed]
                    } else {
                        response = ["result": .string(json)]
                    }
                    userParts.append([
                        "functionResponse": ["name": .string(ToolNameCodec.wire(name)), "id": .string(id), "response": response]
                    ])
                }
            }
            append("model", modelParts)
            append("user", userParts)
        }
        return contents.map { ["role": .string($0.role), "parts": .array($0.parts)] }
    }
}

/// Turns Gemini SSE chunks into `LLMEvent`s. Each `functionCall` part is complete when it arrives.
struct GeminiDecoder: StreamDecoder {
    private let toolNames: [String: String]
    private var usage: Usage?
    private var finishReason: String?
    private var blocked = false
    private var callCount = 0

    init(toolNames: [String: String]) {
        self.toolNames = toolNames
    }

    mutating func consume(_ event: SSEEvent) throws -> [LLMEvent] {
        let data = event.data.trimmingCharacters(in: .whitespaces)
        if data.isEmpty || data == "[DONE]" { return [] }
        guard var json = try? JSONValue.parse(data) else { throw LLMError.decoding("unparseable gemini chunk") }
        if let first = json[0] { json = first }
        if let error = json["error"] {
            throw LLMError.streamError(
                code: error["status"]?.stringValue ?? error["code"]?.intValue.map(String.init),
                message: error["message"]?.stringValue)
        }
        var out: [LLMEvent] = []
        if let meta = json["usageMetadata"] {
            usage = Usage(
                inputTokens: meta["promptTokenCount"]?.intValue ?? 0,
                cachedTokens: meta["cachedContentTokenCount"]?.intValue ?? 0,
                outputTokens: (meta["candidatesTokenCount"]?.intValue ?? 0) + (meta["thoughtsTokenCount"]?.intValue ?? 0))
        }
        if json["promptFeedback"]?["blockReason"] != nil { blocked = true }
        if let candidate = json["candidates"]?[0] {
            for part in candidate["content"]?["parts"]?.arrayValue ?? [] {
                if part["thought"]?.boolValue == true { continue }
                if let text = part["text"]?.stringValue, !text.isEmpty {
                    out.append(.textDelta(text))
                }
                if let call = part["functionCall"] {
                    callCount += 1
                    let wire = call["name"]?.stringValue ?? ""
                    let id = call["id"]?.stringValue ?? "gemini-call-\(callCount)"
                    let args = call["args"] ?? [:]
                    out.append(
                        .toolCall(
                            id: id, name: ToolNameCodec.decode(wire, table: toolNames), argumentsJSON: args.serialized(),
                            signature: part["thoughtSignature"]?.stringValue))
                }
            }
            if let reason = candidate["finishReason"]?.stringValue { finishReason = reason }
        }
        return out
    }

    mutating func finish() throws -> [LLMEvent] {
        var out: [LLMEvent] = []
        if let usage { out.append(.usage(usage)) }
        if blocked {
            out.append(.done(.contentFilter))
            return out
        }
        guard let finishReason else { throw LLMError.truncated }
        let reason: FinishReason
        switch finishReason {
        case "STOP": reason = callCount > 0 ? .toolCalls : .stop
        case "MAX_TOKENS": reason = .length
        case "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "IMAGE_SAFETY": reason = .contentFilter
        default: reason = callCount > 0 ? .toolCalls : .other(finishReason)
        }
        out.append(.done(reason))
        return out
    }
}
