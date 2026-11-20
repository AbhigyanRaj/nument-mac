import Foundation
import OmiFoundation

/// Chat Completions (`POST {base}/chat/completions`, SSE) for OpenRouter/Groq/Ollama presets and custom URLs.
public struct OpenAICompatibleChatProvider: LLMProvider {
    public let id: ProviderID
    private let endpoint: ProviderEndpoint
    private let transport: any HTTPTransport
    /// Send `strict: true` tool schemas (some servers reject strict mode).
    private let strictTools: Bool
    /// Send `reasoning_effort` (only for servers that accept it).
    private let sendsReasoningEffort: Bool

    public init(
        id: ProviderID = .openAICompatible, endpoint: ProviderEndpoint, transport: any HTTPTransport,
        strictTools: Bool = true, sendsReasoningEffort: Bool = true
    ) {
        self.id = id
        self.endpoint = endpoint
        self.transport = transport
        self.strictTools = strictTools
        self.sendsReasoningEffort = sendsReasoningEffort
    }

    public func stream(_ request: LLMRequest, model: ModelID) -> AsyncThrowingStream<LLMEvent, any Error> {
        let endpoint = endpoint
        let id = id
        let strict = strictTools
        let effort = sendsReasoningEffort
        let decoder = ChatCompletionsDecoder(toolNames: ToolNameCodec.table(for: request.tools))
        return ProviderStreaming.run(transport: transport, decoder: decoder) {
            let body = Self.makeBody(request, model: model, strictTools: strict, sendsReasoningEffort: effort)
            return ProviderStreaming.jsonRequest(
                url: try endpoint.url("/chat/completions"), body: body,
                headers: ["Authorization": "Bearer \(try endpoint.apiKey(for: id))"])
        }
    }

    public func listModels() async throws -> [ModelID] {
        var request = URLRequest(url: try endpoint.url("/models"))
        request.setValue("Bearer \(try endpoint.apiKey(for: id))", forHTTPHeaderField: "Authorization")
        let json = try await ProviderStreaming.getJSON(transport: transport, request: request)
        return (json["data"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }.map { ModelID($0) }
    }

    public static func makeBody(
        _ request: LLMRequest, model: ModelID, strictTools: Bool = true, sendsReasoningEffort: Bool = true
    ) -> JSONValue {
        var body = JSONObject()
        body["model"] = .string(model.rawValue)
        body["messages"] = .array(messages(request.messages))
        let tools = request.tools.sorted { $0.name < $1.name }
        if !tools.isEmpty {
            body["tools"] = .array(
                tools.map { tool in
                    var function: JSONObject = [
                        "name": .string(ToolNameCodec.wire(tool.name)), "description": .string(tool.description),
                        "parameters": tool.schema.rendered(for: strictTools ? .openAIStrict : .jsonSchema),
                    ]
                    if strictTools { function["strict"] = true }
                    return ["type": "function", "function": .object(function)]
                })
            body["tool_choice"] = "auto"
        }
        body["stream"] = true
        body["stream_options"] = ["include_usage": true]
        body["max_tokens"] = .int(request.maxOutputTokens)
        if sendsReasoningEffort, let effort = request.reasoningEffort {
            body["reasoning_effort"] = .string(effort.rawValue)
        }
        if let format = request.responseFormat {
            body["response_format"] = [
                "type": "json_schema",
                "json_schema": [
                    "name": .string(format.name), "schema": format.schema.rendered(for: .openAIStrict), "strict": true,
                ],
            ]
        }
        return .object(body)
    }

    static func messages(_ messages: [Message]) -> [JSONValue] {
        var out: [JSONValue] = []
        for message in messages {
            var text = ""
            var content: [JSONValue] = []
            var hasImage = false
            var toolCalls: [JSONValue] = []
            var toolResults: [JSONValue] = []
            for part in message.parts {
                switch part {
                case .text(let t):
                    text += t
                    content.append(["type": "text", "text": .string(t)])
                case .image(let png, let detail):
                    hasImage = true
                    content.append([
                        "type": "image_url",
                        "image_url": [
                            "url": .string("data:\(ImageMime.sniff(png));base64," + png.base64EncodedString()),
                            "detail": .string(detail.rawValue),
                        ],
                    ])
                case .toolCall(let id, let name, let args, _):
                    toolCalls.append([
                        "id": .string(id), "type": "function",
                        "function": ["name": .string(ToolNameCodec.wire(name)), "arguments": .string(args)],
                    ])
                case .toolResult(let id, let name, let json, let untrusted):
                    toolResults.append([
                        "role": "tool", "tool_call_id": .string(id),
                        "content": .string(UntrustedContent.toolOutput(name: name, json: json, untrusted: untrusted)),
                    ])
                }
            }
            switch message.role {
            case .system:
                out.append(["role": "system", "content": .string(text)])
            case .assistant:
                if !toolCalls.isEmpty || !text.isEmpty {
                    var m: JSONObject = ["role": "assistant", "content": text.isEmpty ? .null : .string(text)]
                    if !toolCalls.isEmpty { m["tool_calls"] = .array(toolCalls) }
                    out.append(.object(m))
                }
            case .user, .tool:
                if hasImage {
                    out.append(["role": "user", "content": .array(content)])
                } else if !text.isEmpty {
                    out.append(["role": "user", "content": .string(text)])
                }
            }
            out.append(contentsOf: toolResults)
        }
        return out
    }
}

/// Chat Completions stream decoder: tool call fragments are accumulated by `index` and emitted once the choice
/// finishes (or at `[DONE]`).
struct ChatCompletionsDecoder: StreamDecoder {
    private struct PendingCall: Sendable {
        var id: String
        var name: String
        var arguments: String
    }

    private let toolNames: [String: String]
    private var calls: [Int: PendingCall] = [:]
    private var emittedCalls = false
    private var usage: Usage?
    private var finishReason: String?
    private var done = false

    init(toolNames: [String: String]) {
        self.toolNames = toolNames
    }

    mutating func consume(_ event: SSEEvent) throws -> [LLMEvent] {
        let data = event.data.trimmingCharacters(in: .whitespaces)
        if data == "[DONE]" {
            done = true
            return []
        }
        if data.isEmpty { return [] }
        guard let json = try? JSONValue.parse(data) else { throw LLMError.decoding("unparseable chat chunk") }
        if let error = json["error"] {
            throw LLMError.streamError(
                code: error["code"]?.stringValue ?? error["type"]?.stringValue, message: error["message"]?.stringValue)
        }
        var out: [LLMEvent] = []
        if let u = json["usage"], u != .null {
            usage = OpenAIResponsesDecoder.usage(u)
        }
        if let choice = json["choices"]?[0] {
            let delta = choice["delta"]
            if let text = delta?["content"]?.stringValue, !text.isEmpty { out.append(.textDelta(text)) }
            for (position, fragment) in (delta?["tool_calls"]?.arrayValue ?? []).enumerated() {
                let index = fragment["index"]?.intValue ?? position
                var call = calls[index] ?? PendingCall(id: "", name: "", arguments: "")
                if let id = fragment["id"]?.stringValue, !id.isEmpty { call.id = id }
                if let name = fragment["function"]?["name"]?.stringValue, !name.isEmpty { call.name += name }
                if let args = fragment["function"]?["arguments"]?.stringValue { call.arguments += args }
                calls[index] = call
            }
            if let reason = choice["finish_reason"]?.stringValue {
                finishReason = reason
                out += emitCalls()
            }
        }
        return out
    }

    private mutating func emitCalls() -> [LLMEvent] {
        guard !emittedCalls, !calls.isEmpty else { return [] }
        emittedCalls = true
        return calls.keys.sorted().compactMap { index in
            guard let call = calls[index] else { return nil }
            return .toolCall(
                id: call.id.isEmpty ? "call-\(index)" : call.id, name: ToolNameCodec.decode(call.name, table: toolNames),
                argumentsJSON: call.arguments.isEmpty ? "{}" : call.arguments)
        }
    }

    mutating func finish() throws -> [LLMEvent] {
        guard done || finishReason != nil else { throw LLMError.truncated }
        var out = emitCalls()
        if let usage { out.append(.usage(usage)) }
        let reason: FinishReason
        switch finishReason {
        case "stop", nil: reason = calls.isEmpty ? .stop : .toolCalls
        case "tool_calls", "function_call": reason = .toolCalls
        case "length": reason = .length
        case "content_filter": reason = .contentFilter
        case .some(let other): reason = .other(other)
        }
        out.append(.done(reason))
        return out
    }
}
