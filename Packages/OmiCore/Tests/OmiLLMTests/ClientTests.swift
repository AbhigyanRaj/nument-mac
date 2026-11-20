import Foundation
import OmiFoundation
import Synchronization
import Testing

@testable import OmiLLM

private struct Harness {
    let openAI: FakeProvider
    let gemini: FakeProvider
    let client: LLMClient
    let recorder: InMemoryLLMCallRecorder
    let ledger: CostLedger
    let clock: SkippingClock

    init(
        openAI: [FakeProvider.Step], gemini: [FakeProvider.Step] = [], dailyCap: Double = 50, taskCap: Double = 5,
        config: LLMClient.Configuration = .init()
    ) throws {
        self.openAI = FakeProvider(id: .openAI, openAI)
        self.gemini = FakeProvider(id: .gemini, gemini)
        clock = SkippingClock()
        recorder = InMemoryLLMCallRecorder()
        ledger = CostLedger(prices: try priceTableFromRepo(), dailyCapINR: dailyCap, taskCapINR: taskCap, clock: clock)
        let router = Router(table: try routingTableFromRepo(), clock: clock)
        client = LLMClient(
            providers: [self.openAI, self.gemini], router: router, ledger: ledger, recorder: recorder, clock: clock,
            configuration: config, random: { 0.5 })
    }
}

private let request = LLMRequest(job: .agent, messages: [.user("hi")], taskID: "task-1", maskedExcerpt: "hi")
private let busy = LLMError.http(status: 503, message: "busy", retryAfter: nil)

@Suite struct LLMClientTests {
    @Test func successAnnouncesModelRecordsCallAndCost() async throws {
        let h = try Harness(openAI: [.events(okEvents)])
        let events = try await collect(h.client.stream(request))
        #expect(events.first == .model(provider: .openAI, model: "gpt-6-luna", fallback: false))
        #expect(Array(events.dropFirst()) == okEvents)
        let calls = await h.recorder.calls
        #expect(calls.count == 1)
        let call = try #require(calls.first)
        #expect(call.status == "ok" && call.model == "gpt-6-luna" && call.job == "agent" && call.taskID == "task-1")
        #expect(call.inputTokens == 1000 && call.outputTokens == 100 && call.maskedExcerpt == "hi")
        // 1000×0.10 + 100×0.50 = 150 µ$ × 88 = ₹0.0132
        #expect(abs((call.costINR ?? 0) - 0.0132) < 1e-9)
        #expect(abs(await h.ledger.spent(taskID: "task-1") - 0.0132) < 1e-9)
        // Route effort and cache key were applied.
        let sent = try #require(h.openAI.calls.withLock { $0.first })
        #expect(sent.1.reasoningEffort == ReasoningEffort.none)
        #expect(sent.1.promptCacheKey?.hasPrefix("omi-") == true)
        #expect(sent.1.maxOutputTokens == 1024)
    }

    @Test func retriesTransientErrorWithBackoffThenSucceeds() async throws {
        let h = try Harness(openAI: [.fail(busy), .events(okEvents)])
        let events = try await collect(h.client.stream(request))
        #expect(events.last == .done(.stop))
        #expect(h.openAI.callCount == 2)
        #expect(h.clock.slept == [.milliseconds(250)])
        #expect(await h.recorder.calls.map(\.status) == ["http_503", "ok"])
        #expect(await h.client.router.state(of: .openAI) == .closed)
    }

    @Test func fallsBackAfterRetriesAndOpensCircuit() async throws {
        let h = try Harness(openAI: [.fail(busy), .fail(busy), .fail(busy)], gemini: [.events(okEvents), .events(okEvents)])
        let events = try await collect(h.client.stream(request))
        #expect(events.first == .model(provider: .gemini, model: "gemini-3.8-flash", fallback: true))
        #expect(h.openAI.callCount == 3)
        #expect(h.gemini.callCount == 1)
        #expect(h.clock.slept == [.milliseconds(250), .seconds(1)])
        let geminiRequest = try #require(h.gemini.calls.withLock { $0.first })
        #expect(geminiRequest.1.reasoningEffort == ReasoningEffort.none, "fallback uses its own route effort")
        if case .open = await h.client.router.state(of: .openAI) {} else { Issue.record("circuit should be open") }
        // Next request skips OpenAI entirely.
        let h2Events = try await collect(h.client.stream(request))
        #expect(h2Events.isEmpty == false)
        #expect(h.openAI.callCount == 3)
        #expect(h.gemini.callCount == 2)
    }

    @Test func noRetryOrFallbackAfterTextReachedCaller() async throws {
        let h = try Harness(openAI: [.partial([.textDelta("Sure, ")], busy)], gemini: [.events(okEvents)])
        var received: [LLMEvent] = []
        do {
            for try await e in h.client.stream(request) { received.append(e) }
            Issue.record("expected failure")
        } catch let e as OmiError {
            #expect(e.code == .llmRateLimited)
        }
        #expect(received == [.model(provider: .openAI, model: "gpt-6-luna", fallback: false), .textDelta("Sure, ")])
        #expect(h.openAI.callCount == 1)
        #expect(h.gemini.callCount == 0)
    }

    @Test func badRequestGoesStraightToFallbackWithoutTrippingCircuit() async throws {
        let h = try Harness(
            openAI: [.fail(.http(status: 400, message: "bad param", retryAfter: nil))], gemini: [.events(okEvents)])
        _ = try await collect(h.client.stream(request))
        #expect(h.openAI.callCount == 1)
        #expect(h.clock.slept.isEmpty)
        #expect(await h.client.router.state(of: .openAI) == .closed)
    }

    @Test func longRetryAfterSkipsToFallback() async throws {
        let h = try Harness(
            openAI: [.fail(.http(status: 429, message: nil, retryAfter: .seconds(30)))], gemini: [.events(okEvents)])
        let events = try await collect(h.client.stream(request))
        #expect(events.first == .model(provider: .gemini, model: "gemini-3.8-flash", fallback: true))
        #expect(h.clock.slept.isEmpty)
    }

    @Test func everythingFailingSurfacesBusyError() async throws {
        let h = try Harness(openAI: [.fail(busy), .fail(busy), .fail(busy)], gemini: [.fail(busy), .fail(busy), .fail(busy)])
        await #expect(throws: OmiError(.llmRateLimited, underlying: "LLMError.http(503): busy")) {
            _ = try await collect(h.client.stream(request))
        }
        #expect(h.gemini.callCount == 3)
    }

    @Test func firstTokenTimeout() async throws {
        let clock = ManualClock()
        let provider = FakeProvider(id: .openAI, [.hang])
        let client = LLMClient(
            providers: [provider], router: Router(table: try routingTableFromRepo(), clock: clock), clock: clock,
            configuration: .init(interactiveRetry: .none))
        let task = Task { try await collect(client.stream(LLMRequest(job: .polish, messages: [.user("x")]))) }
        while clock.sleeperCount == 0 { await Task.yield() }
        clock.advance(by: .seconds(7))
        await Task.yield()
        clock.advance(by: .milliseconds(1_001))
        do {
            _ = try await task.value
            Issue.record("expected timeout")
        } catch let e as OmiError {
            #expect(e.code == .llmTimeout)
            #expect(e.underlying == "LLMError.timeout(firstToken)")
        }
    }

    @Test func idleTimeoutAfterFirstToken() async throws {
        let clock = ManualClock()
        let hanging = HangAfterFirstToken()
        let client = LLMClient(
            providers: [hanging], router: Router(table: try routingTableFromRepo(), clock: clock), clock: clock,
            configuration: .init(interactiveRetry: .none, idleTimeout: .seconds(20)))
        let task = Task { try await collect(client.stream(LLMRequest(job: .polish, messages: [.user("x")]))) }
        while clock.sleeperCount == 0 || !hanging.emitted.withLock({ $0 }) { await Task.yield() }
        // Let the watchdog observe the first token, then pass the idle window.
        for _ in 0..<50 { await Task.yield() }
        clock.advance(by: .seconds(9))
        for _ in 0..<50 { await Task.yield() }
        clock.advance(by: .seconds(21))
        do {
            _ = try await task.value
            Issue.record("expected timeout")
        } catch let e as OmiError {
            #expect(e.code == .llmTimeout)
            #expect(e.underlying == "LLMError.timeout(idle)")
        }
    }

    @Test func costCaps() async throws {
        // Per-task cap tiny → approval needed; approved request goes through.
        let h = try Harness(openAI: [.events(okEvents)], taskCap: 0.000_001)
        await #expect(throws: LLMCostApprovalRequired.self) { _ = try await collect(h.client.stream(request)) }
        #expect(h.openAI.callCount == 0)
        var approved = request
        approved.costApproved = true
        _ = try await collect(h.client.stream(approved))
        #expect(h.openAI.callCount == 1)
        // Daily cap already reached → LLM-005, even if approved.
        await h.ledger.seed(todaySpentINR: 50)
        await #expect(throws: OmiError(.costCapReached)) { _ = try await collect(h.client.stream(approved)) }
    }

    @Test func structuredOutput() async throws {
        struct Fact: Decodable, Sendable, Equatable { let text: String; let tentative: Bool }
        let json = "```json\n{\"text\":\"Likes chai\",\"tentative\":false}\n```"
        let h = try Harness(openAI: [.events([.textDelta(json), .done(.stop)])])
        let schema: JSONSchema = .object([.init("text", .string()), .init("tentative", .boolean())])
        let fact = try await h.client.generate(Fact.self, schema: schema, job: .extractMemory, messages: [.user("x")])
        #expect(fact == Fact(text: "Likes chai", tentative: false))
        let sent = try #require(h.openAI.calls.withLock { $0.first })
        #expect(sent.1.responseFormat?.name == "Fact")
        #expect(sent.1.responseFormat?.schema == schema)
        #expect(throws: OmiError.self) { _ = try LLMClient.decodeStructured(Fact.self, from: "no json here") }
    }

    @Test func completeCollectsToolCallsIntoAssistantMessage() async throws {
        let h = try Harness(openAI: [
            .events([.toolCall(id: "c1", name: "files.move", argumentsJSON: "{}"), .usage(Usage(inputTokens: 5)), .done(.toolCalls)])
        ])
        let completion = try await h.client.complete(request)
        #expect(completion.model == "gpt-6-luna")
        #expect(completion.finishReason == .toolCalls)
        #expect(completion.assistantMessage.parts == [.toolCall(id: "c1", name: "files.move", argumentsJSON: "{}")])
    }

    @Test func prewarmIsThrottled() async throws {
        let h = try Harness(openAI: [])
        await h.client.prewarm()
        await h.client.prewarm()
        #expect(h.openAI.prewarms.withLock { $0 } == 1)
        try await h.clock.sleep(for: .seconds(1))
        await h.client.prewarm(for: .vision)
        #expect(h.openAI.prewarms.withLock { $0 } == 1)
    }
}

/// Emits one token then goes silent until cancelled.
private final class HangAfterFirstToken: LLMProvider {
    let id: ProviderID = .openAI
    let emitted = Mutex(false)

    func stream(_ request: LLMRequest, model: ModelID) -> AsyncThrowingStream<LLMEvent, any Error> {
        AsyncThrowingStream { [self] continuation in
            continuation.yield(.textDelta("a"))
            emitted.withLock { $0 = true }
            let task = Task {
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                continuation.finish(throwing: CancellationError())
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func listModels() async throws -> [ModelID] { [] }
}
