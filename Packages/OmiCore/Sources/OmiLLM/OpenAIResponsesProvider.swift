import Foundation
import OmiFoundation

/// Primary provider: OpenAI Responses API (`POST {base}/responses`, SSE). Step 11.2.
public struct OpenAIResponsesProvider: LLMProvider {
    public let id: ProviderID
    private let endpoint: ProviderEndpoint
    private let transport: any HTTPTransport

    public init(id: ProviderID = .openAI, endpoint: ProviderEndpoint, transport: any HTTPTransport) {
        self.id = id
        self.endpoint = endpoint
        self.transport = transport
    }

    public func stream(_ request: LLMRequest, model: ModelID) -> AsyncThrowingStream<LLMEvent, any Error> {
        let endpoint = endpoint
        let id = id
        let decoder = OpenAIResponsesDecoder(toolNames: ToolNameCodec.table(for: request.tools))
        return ProviderStreaming.run(transport: transport, decoder: decoder) {
            let body = Self.makeBody(request, model: model)
            let key = try endpoint.apiKey(for: id)
            return ProviderStreaming.jsonRequest(
                url: try endpoint.url("/responses"), body: body,
                headers: endpoint.extraHeaders(job: request.job, key: key).merging(["Authorization": "Bearer \(key)"]) { _, b in b })
        }
    }

    public func listModels() async throws -> [ModelID] {
        let json = try await ProviderStreaming.getJSON(transport: transport, request: try modelsRequest())
        return (json["data"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }.map { ModelID($0) }
    }

    public func prewarm() async {
        guard let request = try? modelsRequest() else { return }
        _ = try? await transport.data(request)
    }

    private func modelsRequest() throws -> URLRequest {
        var request = URLRequest(url: try endpoint.url("/models"))
        request.setValue("Bearer \(try endpoint.apiKey(for: id))", forHTTPHeaderField: "Authorization")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    // MARK: Body

    /// The request body (pure; snapshot-tested).
    public static func makeBody(_ request: LLMRequest, model: ModelID) -> JSONValue {
        var body = JSONObject()
        body["model"] = .string(model.rawValue)
        body["input"] = .array(inputItems(request.messages))
        // Sorted by name: a stable prefix for the cache, and the order the evals are tuned on (core tools first
        // made the model skip chrome.read_page for "summarize this page", Dec 2026).
        let tools = request.tools.sorted { $0.name < $1.name }
        if !tools.isEmpty {
            body["tools"] = .array(
                tools.map { tool in
                    [
                        "type": "function", "name": .string(ToolNameCodec.wire(tool.name)),
                        "description": .string(tool.description),
                        "parameters": tool.schema.rendered(for: .openAIStrict), "strict": true,
                    ]
                })
            body["tool_choice"] = "auto"
            body["parallel_tool_calls"] = true
        }
        body["stream"] = true
        body["store"] = false
        body["max_output_tokens"] = .int(request.maxOutputTokens)
        if let effort = request.reasoningEffort {
            body["reasoning"] = ["effort": .string(effort.rawValue)]
        }
        if let key = request.promptCacheKey {
            body["prompt_cache_key"] = .string(key)
            // Keep the cached prefix for a day, not ~10 minutes: most Omi turns come after a pause (gateway accepts it
            // for Luna and Sol, Dec 2026).
            body["prompt_cache_retention"] = "24h"
        }
        if let format = request.responseFormat {
            body["text"] = [
                "format": [
                    "type": "json_schema", "name": .string(format.name),
                    "schema": format.schema.rendered(for: .openAIStrict), "strict": true,
                ]
            ]
        }
        return .object(body)
    }

    static func inputItems(_ messages: [Message]) -> [JSONValue] {
        var items: [JSONValue] = []
        for message in messages {
            var content: [JSONValue] = []
            var hasImage = false
            var text = ""
            var trailing: [JSONValue] = []
            for part in message.parts {
                switch part {
                case .text(let t):
                    text += t
                    content.append(["type": message.role == .assistant ? "output_text" : "input_text", "text": .string(t)])
                case .image(let png, let detail):
                    hasImage = true
                    content.append([
                        "type": "input_image", "image_url": .string("data:\(ImageMime.sniff(png));base64," + png.base64EncodedString()),
                        "detail": .string(detail.rawValue),
                    ])
                case .toolCall(let id, let name, let args, _):
                    trailing.append([
                        "type": "function_call", "call_id": .string(id), "name": .string(ToolNameCodec.wire(name)),
                        "arguments": .string(args),
                    ])
                case .toolResult(let id, let name, let json, let untrusted):
                    trailing.append([
                        "type": "function_call_output", "call_id": .string(id),
                        "output": .string(UntrustedContent.toolOutput(name: name, json: json, untrusted: untrusted)),
                    ])
                }
            }
            if !content.isEmpty {
                let role: String
                switch message.role {
                case .system: role = "system"
                case .assistant: role = "assistant"
                case .user, .tool: role = "user"
                }
                if hasImage {
                    items.append(["role": .string(role), "content": .array(content)])
                } else {
                    items.append(["role": .string(role), "content": .string(text)])
                }
            }
            items.append(contentsOf: trailing)
        }
        return items
    }
}

/// Turns Responses API SSE events into `LLMEvent`s. Tool arguments are only parsed when complete.
struct OpenAIResponsesDecoder: StreamDecoder {
    private struct PendingCall: Sendable {
        var callID: String
        var name: String
        var arguments: String
        var emitted: Bool
    }

    private let toolNames: [String: String]
    private var calls: [String: PendingCall] = [:]  // keyed by output item id
    private var order: [String] = []
    private var sawToolCall = false
    private var finished = false

    init(toolNames: [String: String]) {
        self.toolNames = toolNames
    }

    mutating func consume(_ event: SSEEvent) throws -> [LLMEvent] {
        let data = event.data.trimmingCharacters(in: .whitespaces)
        if data == "[DONE]" || data.isEmpty { return [] }
        guard let json = try? JSONValue.parse(data) else { throw LLMError.decoding("unparseable responses event") }
        let type = json["type"]?.stringValue ?? event.event ?? ""
        switch type {
        case "response.output_text.delta":
            if let delta = json["delta"]?.stringValue, !delta.isEmpty { return [.textDelta(delta)] }
            return []
        case "response.output_item.added":
            if let item = json["item"], item["type"]?.stringValue == "function_call",
                let itemID = item["id"]?.stringValue ?? item["call_id"]?.stringValue
            {
                if calls[itemID] == nil { order.append(itemID) }
                calls[itemID] = PendingCall(
                    callID: item["call_id"]?.stringValue ?? itemID, name: item["name"]?.stringValue ?? "",
                    arguments: item["arguments"]?.stringValue ?? "", emitted: false)
            }
            return []
        case "response.function_call_arguments.delta":
            if let itemID = json["item_id"]?.stringValue, let delta = json["delta"]?.stringValue {
                calls[itemID]?.arguments += delta
            }
            return []
        case "response.function_call_arguments.done":
            guard let itemID = json["item_id"]?.stringValue, var call = calls[itemID] else { return [] }
            if let args = json["arguments"]?.stringValue { call.arguments = args }
            if let name = json["name"]?.stringValue { call.name = name }
            calls[itemID] = call
            return emit(itemID)
        case "response.output_item.done":
            guard let item = json["item"], item["type"]?.stringValue == "function_call" else { return [] }
            let itemID = item["id"]?.stringValue ?? item["call_id"]?.stringValue ?? UUID().uuidString
            if calls[itemID] == nil { order.append(itemID) }
            var call = calls[itemID]
                ?? PendingCall(callID: item["call_id"]?.stringValue ?? itemID, name: "", arguments: "", emitted: false)
            if let args = item["arguments"]?.stringValue { call.arguments = args }
            if let name = item["name"]?.stringValue { call.name = name }
            if let callID = item["call_id"]?.stringValue { call.callID = callID }
            calls[itemID] = call
            return emit(itemID)
        case "response.completed", "response.incomplete":
            finished = true
            let response = json["response"]
            var out: [LLMEvent] = []
            // Emit any calls whose done events never arrived.
            for itemID in order where calls[itemID]?.emitted == false && calls[itemID]?.name.isEmpty == false {
                out += emit(itemID)
            }
            if let usage = response?["usage"] { out.append(.usage(Self.usage(usage))) }
            let reason: FinishReason
            if type == "response.incomplete" {
                let why = response?["incomplete_details"]?["reason"]?.stringValue ?? "incomplete"
                reason = why == "max_output_tokens" ? .length : (why == "content_filter" ? .contentFilter : .other(why))
            } else {
                reason = sawToolCall ? .toolCalls : .stop
            }
            out.append(.done(reason))
            return out
        case "response.failed":
            let error = json["response"]?["error"]
            throw LLMError.streamError(code: error?["code"]?.stringValue, message: error?["message"]?.stringValue)
        case "error":
            let error = json["error"] ?? json
            throw LLMError.streamError(
                code: error["code"]?.stringValue ?? error["type"]?.stringValue, message: error["message"]?.stringValue)
        default:
            return []
        }
    }

    private mutating func emit(_ itemID: String) -> [LLMEvent] {
        guard var call = calls[itemID], !call.emitted else { return [] }
        call.emitted = true
        calls[itemID] = call
        sawToolCall = true
        let args = call.arguments.isEmpty ? "{}" : call.arguments
        return [
            .toolCall(id: call.callID, name: ToolNameCodec.decode(call.name, table: toolNames), argumentsJSON: args)
        ]
    }

    mutating func finish() throws -> [LLMEvent] {
        guard finished else { throw LLMError.truncated }
        return []
    }

    static func usage(_ u: JSONValue) -> Usage {
        Usage(
            inputTokens: u["input_tokens"]?.intValue ?? u["prompt_tokens"]?.intValue ?? 0,
            cachedTokens: u["input_tokens_details"]?["cached_tokens"]?.intValue
                ?? u["prompt_tokens_details"]?["cached_tokens"]?.intValue ?? 0,
            outputTokens: u["output_tokens"]?.intValue ?? u["completion_tokens"]?.intValue ?? 0)
    }
}
