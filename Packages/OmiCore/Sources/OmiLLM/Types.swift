import Foundation
import OmiFoundation

/// Identifies a configured provider (`openai`, `gemini`, or a BYOK preset).
public struct ProviderID: RawRepresentable, Hashable, Sendable, Codable, ExpressibleByStringLiteral,
    CustomStringConvertible
{
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }

    /// OpenAI Responses API (the gateway's OpenAI-style endpoint).
    public static let openAI: ProviderID = "openai"
    /// Gemini `generateContent` API.
    public static let gemini: ProviderID = "gemini"
    /// Any Chat Completions server (OpenRouter, Groq, Ollama, custom).
    public static let openAICompatible: ProviderID = "openai-compatible"
}

public enum Role: String, Sendable, Codable {
    case system, user, assistant, tool
}

public enum ImageDetail: String, Sendable, Codable {
    case low, high, auto
}

/// MIME type of image bytes in a `.image` part (the label says png, but JPEG keeps screenshots small).
public enum ImageMime {
    public static func sniff(_ data: Data) -> String {
        let head = [UInt8](data.prefix(4))
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if head.starts(with: [0x52, 0x49, 0x46, 0x46]) { return "image/webp" }
        return "image/png"
    }
}

public enum Part: Sendable, Equatable {
    case text(String)
    /// Vision steps only. PNG or JPEG bytes (the MIME type is sniffed).
    case image(png: Data, detail: ImageDetail)
    /// A tool call made by the model. `signature` is provider state that must be echoed back
    /// (Gemini 3 `thoughtSignature`); nil for OpenAI.
    case toolCall(id: String, name: String, argumentsJSON: String, signature: String? = nil)
    /// A tool result. `untrusted` results are wrapped in `<untrusted>` before sending (Step 12.7).
    case toolResult(id: String, name: String, json: String, untrusted: Bool)
}

public struct Message: Sendable, Equatable {
    public var role: Role
    public var parts: [Part]

    public init(role: Role, parts: [Part]) {
        self.role = role
        self.parts = parts
    }

    public static func system(_ text: String) -> Message { Message(role: .system, parts: [.text(text)]) }
    public static func user(_ text: String) -> Message { Message(role: .user, parts: [.text(text)]) }
    public static func assistant(_ text: String) -> Message { Message(role: .assistant, parts: [.text(text)]) }

    /// All text parts joined.
    public var text: String {
        parts.compactMap { if case .text(let t) = $0 { return t } else { return nil } }.joined()
    }
}

/// Risk levels (Step 13.6). The model can raise a level, never lower it.
public enum RiskLevel: String, Sendable, Codable, CaseIterable, Comparable {
    case safe, reversible, risky, critical

    private var rank: Int {
        switch self {
        case .safe: return 0
        case .reversible: return 1
        case .risky: return 2
        case .critical: return 3
        }
    }

    public static func < (lhs: RiskLevel, rhs: RiskLevel) -> Bool { lhs.rank < rhs.rank }
}

public struct ToolSpec: Sendable, Equatable {
    public let name: String
    public let description: String
    public let schema: JSONSchema
    public let risk: RiskLevel

    public init(name: String, description: String, schema: JSONSchema, risk: RiskLevel = .safe) {
        self.name = name
        self.description = description
        self.schema = schema
        self.risk = risk
    }
}

/// What a call is for; the router maps each job to a model (Step 11.4).
public enum Job: String, Sendable, Codable, CaseIterable {
    case agent, chat, vision, hard, polish, summarize, extractMemory, classify
    /// Computer-use planner on a text perception (DOM / AX) and on a marked screenshot.
    case computer, computerVision

    /// Interactive jobs get fewer retries and short Retry-After tolerance.
    public var isInteractive: Bool {
        switch self {
        case .agent, .chat, .vision, .hard, .polish, .classify, .computer, .computerVision: return true
        case .summarize, .extractMemory: return false
        }
    }
}

public enum ReasoningEffort: String, Sendable, Codable, CaseIterable, Comparable {
    case none, minimal, low, medium, high

    var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    public static func < (lhs: ReasoningEffort, rhs: ReasoningEffort) -> Bool { lhs.rank < rhs.rank }

    /// The closest supported effort: the lowest supported one at or above `self`, else the highest below.
    public func clamped(to supported: [ReasoningEffort]) -> ReasoningEffort {
        guard !supported.isEmpty, !supported.contains(self) else { return self }
        let sorted = supported.sorted()
        return sorted.first { $0 > self } ?? sorted.last ?? self
    }
}

/// Structured output request (`text.format = json_schema` / Gemini `responseSchema`).
public struct ResponseFormat: Sendable, Equatable {
    public let name: String
    public let schema: JSONSchema

    public init(name: String, schema: JSONSchema) {
        self.name = name
        self.schema = schema
    }
}

public struct LLMRequest: Sendable {
    public var job: Job
    public var messages: [Message]
    public var tools: [ToolSpec]
    /// Index of the last message in the stable, cacheable prefix (system → tools → core notebook).
    public var cachePrefixEnd: Int
    public var maxOutputTokens: Int
    public var taskID: String?
    /// Overrides the route's effort; clamped to what the model accepts.
    public var reasoningEffort: ReasoningEffort?
    public var responseFormat: ResponseFormat?
    /// nil → `omi-<toolset hash>`.
    public var promptCacheKey: String?
    /// Masked, user-visible excerpt for History → "What was sent" (caller masks; truncated to 2,000 chars).
    public var maskedExcerpt: String?
    /// Set after the owner approved a call that would exceed a cost cap.
    public var costApproved: Bool

    public init(
        job: Job, messages: [Message], tools: [ToolSpec] = [], cachePrefixEnd: Int = 0, maxOutputTokens: Int = 1024,
        taskID: String? = nil, reasoningEffort: ReasoningEffort? = nil, responseFormat: ResponseFormat? = nil,
        promptCacheKey: String? = nil, maskedExcerpt: String? = nil, costApproved: Bool = false
    ) {
        self.job = job
        self.messages = messages
        self.tools = tools
        self.cachePrefixEnd = cachePrefixEnd
        self.maxOutputTokens = maxOutputTokens
        self.taskID = taskID
        self.reasoningEffort = reasoningEffort
        self.responseFormat = responseFormat
        self.promptCacheKey = promptCacheKey
        self.maskedExcerpt = maskedExcerpt
        self.costApproved = costApproved
    }
}

/// Token usage. `inputTokens` includes `cachedTokens`; `outputTokens` includes reasoning/thinking tokens.
public struct Usage: Sendable, Equatable, Codable {
    public var inputTokens: Int
    public var cachedTokens: Int
    public var outputTokens: Int

    public init(inputTokens: Int = 0, cachedTokens: Int = 0, outputTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.cachedTokens = cachedTokens
        self.outputTokens = outputTokens
    }

    /// Share of input tokens served from the prompt cache (0…1).
    public var cacheHitRatio: Double {
        inputTokens > 0 ? Double(cachedTokens) / Double(inputTokens) : 0
    }

    public static func + (lhs: Usage, rhs: Usage) -> Usage {
        Usage(
            inputTokens: lhs.inputTokens + rhs.inputTokens, cachedTokens: lhs.cachedTokens + rhs.cachedTokens,
            outputTokens: lhs.outputTokens + rhs.outputTokens)
    }
}

public enum FinishReason: Sendable, Equatable {
    case stop, toolCalls, length, contentFilter
    case other(String)
}

public enum LLMEvent: Sendable, Equatable {
    /// Emitted by `LLMClient` (not providers) just before the first content event: which model answers.
    case model(provider: ProviderID, model: ModelID, fallback: Bool)
    case textDelta(String)
    /// Emitted when the call is complete (arguments are whole JSON).
    case toolCall(id: String, name: String, argumentsJSON: String, signature: String? = nil)
    case usage(Usage)
    case done(FinishReason)
}

public protocol LLMProvider: Sendable {
    var id: ProviderID { get }
    func stream(_ request: LLMRequest, model: ModelID) -> AsyncThrowingStream<LLMEvent, any Error>
    func listModels() async throws -> [ModelID]
    /// Cheap authenticated request to open the TLS connection before the real call.
    func prewarm() async
}

extension LLMProvider {
    public func prewarm() async { _ = try? await listModels() }
}
