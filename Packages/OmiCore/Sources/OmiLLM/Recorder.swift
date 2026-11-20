import Foundation
import OmiFoundation

/// One `llm_call` row (Step 11.8). Field-for-field with `OmiStore.LLMCallRecord`; the app's store-backed
/// recorder maps it 1:1 and inserts through `LLMCallRepository` (OmiLLM does not depend on OmiStore).
public struct LLMCallLog: Sendable, Equatable {
    public var id: String
    public var taskID: String?
    public var provider: String
    public var model: String
    public var job: String
    public var inputTokens: Int?
    public var cachedTokens: Int?
    public var outputTokens: Int?
    public var ttftMs: Int?
    public var totalMs: Int?
    public var costINR: Double?
    /// `ok`, `cancelled`, or an `LLMError.statusLabel` (`rate_limited`, `timeout_first_token`, `http_400`, …).
    public var status: String
    /// Masked request excerpt supplied by the caller, at most `maxExcerptChars`.
    public var maskedExcerpt: String?
    public var createdAt: Date

    public static let maxExcerptChars = 2_000

    public init(
        id: String, taskID: String?, provider: String, model: String, job: String, inputTokens: Int?,
        cachedTokens: Int?, outputTokens: Int?, ttftMs: Int?, totalMs: Int?, costINR: Double?, status: String,
        maskedExcerpt: String?, createdAt: Date
    ) {
        self.id = id
        self.taskID = taskID
        self.provider = provider
        self.model = model
        self.job = job
        self.inputTokens = inputTokens
        self.cachedTokens = cachedTokens
        self.outputTokens = outputTokens
        self.ttftMs = ttftMs
        self.totalMs = totalMs
        self.costINR = costINR
        self.status = status
        self.maskedExcerpt = maskedExcerpt.map { String($0.prefix(Self.maxExcerptChars)) }
        self.createdAt = createdAt
    }
}

/// Persists call records. App glue (which sees both modules):
/// ```swift
/// struct StoreLLMCallRecorder: LLMCallRecorder {
///     let repo: LLMCallRepository
///     func record(_ c: LLMCallLog) async {
///         try? await repo.insert(LLMCallRecord(id: c.id, taskID: c.taskID, provider: c.provider, model: c.model,
///             job: c.job, inputTokens: c.inputTokens, cachedTokens: c.cachedTokens, outputTokens: c.outputTokens,
///             ttftMs: c.ttftMs, totalMs: c.totalMs, costINR: c.costINR, status: c.status,
///             maskedExcerpt: c.maskedExcerpt, createdAt: c.createdAt))
///     }
/// }
/// ```
public protocol LLMCallRecorder: Sendable {
    func record(_ call: LLMCallLog) async
}

/// Keeps records in memory (tests, evals, the probe).
public actor InMemoryLLMCallRecorder: LLMCallRecorder {
    public private(set) var calls: [LLMCallLog] = []

    public init() {}

    public func record(_ call: LLMCallLog) async {
        calls.append(call)
    }
}
