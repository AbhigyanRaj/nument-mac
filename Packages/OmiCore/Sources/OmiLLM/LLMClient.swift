import CryptoKit
import Foundation
import OmiFoundation
import Synchronization

/// The LLM entry point: routes a request by job, streams it with first-token/idle timeouts, retries with
/// jittered backoff, falls back to the second provider, enforces cost caps, and records every attempt.
public final class LLMClient: Sendable {
    public struct Configuration: Sendable {
        public var interactiveRetry: RetryPolicy
        public var backgroundRetry: RetryPolicy
        /// No stream event for this long after the first token → timeout.
        public var idleTimeout: Duration
        /// Skip a pre-warm if the provider was warmed this recently.
        public var prewarmInterval: Duration

        public init(
            interactiveRetry: RetryPolicy = .interactive, backgroundRetry: RetryPolicy = .background,
            idleTimeout: Duration = .seconds(20), prewarmInterval: Duration = .seconds(20)
        ) {
            self.interactiveRetry = interactiveRetry
            self.backgroundRetry = backgroundRetry
            self.idleTimeout = idleTimeout
            self.prewarmInterval = prewarmInterval
        }
    }

    public let router: Router
    public let ledger: CostLedger?
    private let providers: [ProviderID: any LLMProvider]
    private let recorder: (any LLMCallRecorder)?
    private let clock: any OmiClock
    private let config: Configuration
    private let random: @Sendable () -> Double
    private let ids: IDGenerator
    private let lastPrewarm = Mutex<[ProviderID: Date]>([:])

    public init(
        providers: [any LLMProvider], router: Router, ledger: CostLedger? = nil,
        recorder: (any LLMCallRecorder)? = nil, clock: any OmiClock = SystemClock(),
        configuration: Configuration = Configuration(), random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }
    ) {
        var map: [ProviderID: any LLMProvider] = [:]
        for provider in providers { map[provider.id] = provider }
        self.providers = map
        self.router = router
        self.ledger = ledger
        self.recorder = recorder
        self.clock = clock
        self.config = configuration
        self.random = random
        self.ids = IDGenerator(clock: clock)
    }

    // MARK: Pre-warm

    /// Opens the TLS connection for the job's primary provider (call on tap/wake).
    public func prewarm(for job: Job = .agent) async {
        guard let target = try? await router.targets(for: job).first, let provider = providers[target.provider] else {
            return
        }
        let now = clock.now
        let due = lastPrewarm.withLock { map -> Bool in
            if let last = map[target.provider], now.timeIntervalSince(last) < config.prewarmInterval.timeInterval {
                return false
            }
            map[target.provider] = now
            return true
        }
        guard due else { return }
        await provider.prewarm()
    }

    // MARK: Streaming

    /// Streams events. Errors are `OmiError` (Appendix F), `LLMCostApprovalRequired`, or `CancellationError`.
    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.run(request, continuation)
                    continuation.finish()
                } catch let error as LLMError {
                    if error == .cancelled {
                        continuation.finish(throwing: CancellationError())
                    } else {
                        continuation.finish(throwing: error.omiError)
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Collects a whole response.
    public func complete(_ request: LLMRequest) async throws -> LLMCompletion {
        var completion = LLMCompletion()
        for try await event in stream(request) {
            switch event {
            case .model(let provider, let model, let fallback):
                completion.provider = provider
                completion.model = model
                completion.usedFallback = fallback
            case .textDelta(let t): completion.text += t
            case .toolCall(let id, let name, let args, let signature):
                completion.toolCalls.append(.init(id: id, name: name, argumentsJSON: args, signature: signature))
            case .usage(let u): completion.usage = u
            case .done(let reason): completion.finishReason = reason
            }
        }
        return completion
    }

    private enum AttemptOutcome {
        case success
        case failed(LLMError, emittedOutput: Bool)
    }

    private func run(_ request: LLMRequest, _ continuation: AsyncThrowingStream<LLMEvent, any Error>.Continuation)
        async throws
    {
        let targets = try await router.targets(for: request.job)
        if let ledger, let first = targets.first, let estimate = await ledger.estimate(model: first.model, request: request) {
            switch await ledger.check(estimateINR: estimate, taskID: request.taskID) {
            case .allow: break
            case .dailyCapReached: throw OmiError(.costCapReached)
            case .askApproval(let inr):
                if !request.costApproved { throw LLMCostApprovalRequired(estimateINR: inr) }
            }
        }
        let policy = request.job.isInteractive ? config.interactiveRetry : config.backgroundRetry
        var lastError: LLMError = .allProvidersUnavailable
        for target in targets {
            guard let provider = providers[target.provider] else {
                lastError = .noProvider(target.provider)
                continue
            }
            let prepared = prepare(request, for: target)
            var retry = 0
            while true {
                try Task.checkCancellation()
                guard await router.acquire(target.provider) else { break }
                let outcome = await attempt(provider: provider, target: target, request: prepared, continuation)
                switch outcome {
                case .success:
                    await router.reportSuccess(target.provider)
                    return
                case .failed(let error, let emitted):
                    if error.countsTowardCircuit {
                        await router.reportFailure(target.provider)
                    } else {
                        await router.release(target.provider)
                    }
                    if error == .cancelled { throw CancellationError() }
                    // Once text reached the caller a retry would duplicate it.
                    if emitted { throw error }
                    lastError = error
                    Log.error(.llm, error.omiError, context: "llm_attempt_failed")
                    if error.isRetryable, await router.isAvailable(target.provider),
                        let delay = policy.delay(forRetry: retry, retryAfter: error.retryAfter, random: random())
                    {
                        retry += 1
                        try await clock.sleep(for: delay)
                        continue
                    }
                }
                break
            }
        }
        throw lastError
    }

    /// Fills effort, cache key and output budget from the route.
    func prepare(_ request: LLMRequest, for target: RouteTarget) -> LLMRequest {
        var r = request
        if let effort = request.reasoningEffort ?? target.effort {
            r.reasoningEffort = target.supportedEfforts.isEmpty ? nil : effort.clamped(to: target.supportedEfforts)
        }
        if r.promptCacheKey == nil { r.promptCacheKey = PromptCacheKey.make(tools: request.tools) }
        if let cap = target.maxOutputTokens { r.maxOutputTokens = min(r.maxOutputTokens, cap) }
        return r
    }

    private final class AttemptBox: Sendable {
        let state: Mutex<AttemptState>
        init(_ initial: AttemptState) { state = Mutex(initial) }
    }

    private struct AttemptState: Sendable {
        var started: Date
        var firstContentAt: Date?
        var lastEventAt: Date
        var usage: Usage?
        var emittedOutput = false
        var finished = false
    }

    private func attempt(
        provider: any LLMProvider, target: RouteTarget, request: LLMRequest,
        _ continuation: AsyncThrowingStream<LLMEvent, any Error>.Continuation
    ) async -> AttemptOutcome {
        let started = clock.now
        let monotonicStart = ContinuousClock.now
        let box = AttemptBox(AttemptState(started: started, lastEventAt: started))
        let clock = clock
        let idle = config.idleTimeout
        var outcome: AttemptOutcome
        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    for try await event in provider.stream(request, model: target.model) {
                        let now = clock.now
                        let isContent: Bool
                        switch event {
                        case .textDelta, .toolCall: isContent = true
                        default: isContent = false
                        }
                        let announce = box.state.withLock { s -> Bool in
                            s.lastEventAt = now
                            if case .usage(let u) = event { s.usage = u }
                            if event.isDone { s.finished = true }
                            if isContent && s.firstContentAt == nil { s.firstContentAt = now }
                            guard isContent || event.isDone, !s.emittedOutput else { return false }
                            s.emittedOutput = true
                            return true
                        }
                        if announce {
                            continuation.yield(
                                .model(provider: target.provider, model: target.model, fallback: target.isFallback))
                        }
                        continuation.yield(event)
                    }
                    // A stream that ends because the caller cancelled (a speculative request replaced, a barge-in)
                    // is not a provider failure: never let it trip the circuit breaker.
                    if Task.isCancelled { throw CancellationError() }
                    if !box.state.withLock({ $0.finished }) { throw LLMError.truncated }
                }
                group.addTask {
                    try await Self.watchdog(
                        box: box, clock: clock, firstToken: target.firstTokenTimeout, idle: idle)
                }
                _ = try await group.next()
                group.cancelAll()
            }
            outcome = .success
        } catch {
            let wrapped = Task.isCancelled ? LLMError.cancelled : LLMError.wrap(error)
            outcome = .failed(wrapped, emittedOutput: box.state.withLock { $0.emittedOutput })
        }
        let elapsed = ContinuousClock.now - monotonicStart
        await finishAttempt(
            outcome: outcome, target: target, request: request, state: box.state.withLock { $0 }, elapsed: elapsed)
        return outcome
    }

    /// Throws `.timeout` when the first content event or any later event is overdue. Runs until cancelled.
    private static func watchdog(
        box: AttemptBox, clock: any OmiClock, firstToken: Duration, idle: Duration
    ) async throws {
        while true {
            let s = box.state.withLock { $0 }
            let now = clock.now
            let deadline: Date
            let kind: LLMError.TimeoutKind
            if s.firstContentAt == nil {
                deadline = s.started.addingTimeInterval(firstToken.timeInterval)
                kind = .firstToken
            } else {
                deadline = s.lastEventAt.addingTimeInterval(idle.timeInterval)
                kind = .idle
            }
            if now >= deadline { throw LLMError.timeout(kind) }
            try await clock.sleep(for: .milliseconds(Int64((deadline.timeIntervalSince(now) * 1000).rounded(.up))))
        }
    }

    private func finishAttempt(
        outcome: AttemptOutcome, target: RouteTarget, request: LLMRequest, state: AttemptState, elapsed: Duration
    ) async {
        let ttft = state.firstContentAt.map { Int(($0.timeIntervalSince(state.started) * 1000).rounded()) }
        var costINR: Double?
        if let usage = state.usage, let ledger {
            costINR = await ledger.cost(model: target.model, usage: usage)
            if let costINR { await ledger.add(costINR, taskID: request.taskID) }
        }
        let status: String
        switch outcome {
        case .success: status = "ok"
        case .failed(let error, _): status = error.statusLabel
        }
        if case .success = outcome, let ttft, request.job.isInteractive {
            Perf.record(.llmFirstToken, duration: .milliseconds(ttft))
        }
        Log.event(
            .llm, "llm_call",
            [
                "provider": .identifier(target.provider.rawValue), "model": .identifier(target.model.rawValue),
                "job": .identifier(request.job.rawValue), "status": .identifier(status),
                "ttft_ms": .count(ttft ?? -1), "total_ms": .ms(elapsed), "in": .count(state.usage?.inputTokens ?? 0),
                "cached": .count(state.usage?.cachedTokens ?? 0), "out": .count(state.usage?.outputTokens ?? 0),
                "fallback": .bool(target.isFallback),
            ])
        guard let recorder else { return }
        await recorder.record(
            LLMCallLog(
                id: ids.next(), taskID: request.taskID, provider: target.provider.rawValue, model: target.model.rawValue,
                job: request.job.rawValue, inputTokens: state.usage?.inputTokens, cachedTokens: state.usage?.cachedTokens,
                outputTokens: state.usage?.outputTokens, ttftMs: ttft, totalMs: Int(elapsed.milliseconds),
                costINR: costINR, status: status, maskedExcerpt: request.maskedExcerpt, createdAt: state.started))
    }
}

extension LLMEvent {
    var isDone: Bool {
        if case .done = self { return true }
        return false
    }
}

/// A collected response.
public struct LLMCompletion: Sendable, Equatable {
    public struct ToolCall: Sendable, Equatable {
        public let id: String
        public let name: String
        public let argumentsJSON: String
        public let signature: String?

        public init(id: String, name: String, argumentsJSON: String, signature: String? = nil) {
            self.id = id
            self.name = name
            self.argumentsJSON = argumentsJSON
            self.signature = signature
        }
    }

    public var provider: ProviderID?
    public var model: ModelID?
    public var usedFallback = false
    public var text = ""
    public var toolCalls: [ToolCall] = []
    public var usage: Usage?
    public var finishReason: FinishReason?

    public init() {}

    /// The assistant message to append to the conversation (keeps Gemini signatures).
    public var assistantMessage: Message {
        var parts: [Part] = []
        if !text.isEmpty { parts.append(.text(text)) }
        for call in toolCalls {
            parts.append(.toolCall(id: call.id, name: call.name, argumentsJSON: call.argumentsJSON, signature: call.signature))
        }
        return Message(role: .assistant, parts: parts)
    }
}

/// `prompt_cache_key` = `omi-<hash of the tool set>`: requests with the same tools share a cache shard (Step 11.6).
public enum PromptCacheKey {
    public static func make(tools: [ToolSpec]) -> String {
        var text = ""
        for tool in tools.sorted(by: { $0.name < $1.name }) {
            text += tool.name + "\u{1}" + tool.schema.rendered(for: .jsonSchema).serialized() + "\u{2}"
        }
        let digest = SHA256.hash(data: Data(text.utf8))
        return "omi-" + digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}
