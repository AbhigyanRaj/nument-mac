import Foundation
import OmiFoundation
import Testing

@testable import OmiLLM

@Suite struct SSEParserTests {
    @Test func parsesEventsAcrossArbitraryChunkBoundaries() throws {
        let data = try Fixture.data("responses-text.sse")
        var reference = SSEParser()
        let expected = reference.feed(data) + reference.finish()
        #expect(expected.count == 7)
        for size in [1, 2, 3, 7, 64] {
            var parser = SSEParser()
            var events: [SSEEvent] = []
            for chunk in chunks(data, size: size) { events += parser.feed(chunk) }
            events += parser.finish()
            #expect(events == expected, "chunk size \(size)")
        }
    }

    @Test func handlesCRLFMultilineDataCommentsAndEventNames() {
        var parser = SSEParser()
        let text = ": hello\r\nevent: error\r\ndata: line1\r\ndata:line2\r\n\r\ndata: x\n\n\n"
        let events = parser.feed(Data(text.utf8)) + parser.finish()
        #expect(events == [SSEEvent(event: "error", data: "line1\nline2"), SSEEvent(data: "x")])
    }

    @Test func flushesFinalEventWithoutBlankLine() {
        var parser = SSEParser()
        #expect(parser.feed(Data("data: tail".utf8)).isEmpty)
        #expect(parser.finish() == [SSEEvent(data: "tail")])
    }

    @Test func crAndLfSplitAcrossChunks() {
        var parser = SSEParser()
        var events = parser.feed(Data("data: a\r".utf8))
        events += parser.feed(Data("\n\r".utf8))
        events += parser.feed(Data("\ndata: b\n\n".utf8))
        #expect(events.map(\.data) == ["a", "b"])
    }
}

/// Runs a fixture through a provider with a scripted transport, chunked at `size` bytes.
private func runOpenAI(_ fixture: String, size: Int = 13, tools: [ToolSpec] = []) async throws -> [LLMEvent] {
    let transport = FakeTransport([.init(status: 200, body: chunks(try Fixture.data(fixture), size: size))])
    let provider = OpenAIResponsesProvider(endpoint: openAIEndpoint(), transport: transport)
    return try await collect(provider.stream(LLMRequest(job: .agent, messages: [.user("hi")], tools: tools), model: "gpt-6-luna"))
}

private func runGemini(_ fixture: String, size: Int = 11) async throws -> [LLMEvent] {
    let transport = FakeTransport([.init(status: 200, body: chunks(try Fixture.data(fixture), size: size))])
    let provider = GeminiProvider(endpoint: geminiEndpoint(), transport: transport)
    return try await collect(provider.stream(LLMRequest(job: .agent, messages: [.user("hi")]), model: "gemini-3.8-flash"))
}

private func runChat(_ fixture: String, tools: [ToolSpec] = []) async throws -> [LLMEvent] {
    let transport = FakeTransport([.init(status: 200, body: chunks(try Fixture.data(fixture), size: 5))])
    let provider = OpenAICompatibleChatProvider(endpoint: openAIEndpoint(), transport: transport)
    return try await collect(provider.stream(LLMRequest(job: .agent, messages: [.user("hi")], tools: tools), model: "m"))
}

let moveTool = ToolSpec(
    name: "files.move", description: "Moves files.",
    schema: .object([.init("paths", .array(items: .string())), .init("to", .string())]), risk: .reversible)

@Suite struct OpenAIResponsesStreamTests {
    @Test func textOnly() async throws {
        let events = try await runOpenAI("responses-text.sse")
        #expect(
            events == [
                .textDelta("Done — sent"), .textDelta(" to ⟨PERSON_1⟩.\n⁂\n- invoice.pdf"),
                .usage(Usage(inputTokens: 1200, cachedTokens: 1024, outputTokens: 14)), .done(.stop),
            ])
    }

    @Test func singleToolCallParsedOnlyWhenCompleteAndNameDecoded() async throws {
        let events = try await runOpenAI("responses-tool.sse", size: 1, tools: [moveTool])
        #expect(
            events == [
                .toolCall(id: "call_A", name: "files.move", argumentsJSON: #"{"paths":["a.pdf"],"to":"~/Docs"}"#),
                .usage(Usage(inputTokens: 300, cachedTokens: 0, outputTokens: 25)), .done(.toolCalls),
            ])
    }

    @Test func parallelToolCallsInterleaved() async throws {
        let events = try await runOpenAI("responses-parallel.sse")
        #expect(
            events.prefix(2) == [
                .toolCall(id: "call_1", name: "get_weather", argumentsJSON: #"{"city":"Pune"}"#),
                .toolCall(id: "call_2", name: "get_weather", argumentsJSON: #"{"city":"Delhi"}"#),
            ])
        #expect(events.last == .done(.toolCalls))
        #expect(events.count == 4)
    }

    @Test func midStreamErrorEventThrowsAfterPartialText() async throws {
        let transport = FakeTransport([.init(status: 200, body: [try Fixture.data("responses-error.sse")])])
        let provider = OpenAIResponsesProvider(endpoint: openAIEndpoint(), transport: transport)
        var received: [LLMEvent] = []
        do {
            for try await e in provider.stream(LLMRequest(job: .agent, messages: [.user("x")]), model: "gpt-6-luna") {
                received.append(e)
            }
            Issue.record("expected error")
        } catch let error as LLMError {
            #expect(error == .streamError(code: "server_error", message: "The server had an error while processing your request."))
            #expect(error.isRetryable)
        }
        #expect(received == [.textDelta("Let me")])
    }

    @Test func responseFailedRateLimit() async throws {
        await #expect(throws: LLMError.self) { _ = try await runOpenAI("responses-failed.sse") }
        do { _ = try await runOpenAI("responses-failed.sse") } catch let e as LLMError {
            #expect(e.isRateLimit)
            #expect(e.omiError.code == .llmRateLimited)
        }
    }

    @Test func incompleteMeansLength() async throws {
        let events = try await runOpenAI("responses-incomplete.sse")
        #expect(events.last == .done(.length))
        #expect(events.contains(.usage(Usage(inputTokens: 10, cachedTokens: 0, outputTokens: 16))))
    }

    @Test func truncatedStreamThrows() async throws {
        let body = Data("data: {\"type\":\"response.output_text.delta\",\"delta\":\"x\"}\n\n".utf8)
        let transport = FakeTransport([.init(status: 200, body: [body])])
        let provider = OpenAIResponsesProvider(endpoint: openAIEndpoint(), transport: transport)
        await #expect(throws: LLMError.truncated) {
            _ = try await collect(provider.stream(LLMRequest(job: .agent, messages: []), model: "m"))
        }
    }

    @Test func httpErrorCarriesStatusMessageAndRetryAfter() async throws {
        let body = Data(#"{"error":{"message":"slow down","type":"rate_limit"}}"#.utf8)
        let transport = FakeTransport([.init(status: 429, headers: ["Retry-After": "2"], body: [body])])
        let provider = OpenAIResponsesProvider(endpoint: openAIEndpoint(), transport: transport)
        do {
            _ = try await collect(provider.stream(LLMRequest(job: .agent, messages: []), model: "m"))
            Issue.record("expected error")
        } catch let e as LLMError {
            #expect(e == .http(status: 429, message: "slow down", retryAfter: .seconds(2)))
        }
    }

    @Test func missingKeyFailsFast() async throws {
        let endpoint = ProviderEndpoint(
            baseURL: URL(fileURLWithPath: "/"), secrets: testSecrets, secretKey: "provider.none.apiKey")
        let provider = OpenAIResponsesProvider(endpoint: endpoint, transport: FakeTransport([]))
        await #expect(throws: LLMError.missingCredentials(.openAI)) {
            _ = try await collect(provider.stream(LLMRequest(job: .agent, messages: []), model: "m"))
        }
    }

    @Test func requestHeadersAndURL() async throws {
        let transport = FakeTransport([.init(status: 200, body: [try Fixture.data("responses-text.sse")])])
        let provider = OpenAIResponsesProvider(endpoint: openAIEndpoint(), transport: transport)
        _ = try await collect(provider.stream(LLMRequest(job: .agent, messages: [.user("x")]), model: "gpt-6-luna"))
        let request = try #require(transport.requests.withLock { $0.first })
        #expect(request.url?.absoluteString == "https://gateway.invalid/v1/responses")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        #expect(request.httpMethod == "POST")
    }
}

@Suite struct GeminiStreamTests {
    @Test func parallelToolCallsWithSignatureAndThoughtsSkipped() async throws {
        let events = try await runGemini("gemini-tool.sse")
        #expect(
            events == [
                .toolCall(id: "call_1", name: "get_weather", argumentsJSON: #"{"city":"Pune"}"#, signature: "SIG_A"),
                .toolCall(id: "call_2", name: "get_weather", argumentsJSON: #"{"city":"Delhi"}"#, signature: nil),
                .usage(Usage(inputTokens: 87, cachedTokens: 40, outputTokens: 37)), .done(.toolCalls),
            ])
    }

    @Test func textAndUsage() async throws {
        let events = try await runGemini("gemini-text.sse", size: 3)
        #expect(
            events == [
                .textDelta("Hello"), .textDelta(" to you!"), .usage(Usage(inputTokens: 8, cachedTokens: 0, outputTokens: 4)),
                .done(.stop),
            ])
    }

    @Test func inStreamErrorIsTransient() async throws {
        do {
            _ = try await runGemini("gemini-error.sse")
            Issue.record("expected error")
        } catch let e as LLMError {
            #expect(e == .streamError(code: "UNAVAILABLE", message: "The model is overloaded. Please try again later."))
            #expect(e.isRetryable)
            #expect(e.countsTowardCircuit)
        }
    }

    @Test func keyGoesInQueryAndHeaderButNotIntoErrors() async throws {
        let transport = FakeTransport([.init(status: 200, body: [try Fixture.data("gemini-text.sse")])])
        let provider = GeminiProvider(endpoint: geminiEndpoint(), transport: transport)
        _ = try await collect(provider.stream(LLMRequest(job: .agent, messages: [.user("x")]), model: "gemini-3.8-flash"))
        let request = try #require(transport.requests.withLock { $0.first })
        #expect(
            request.url?.absoluteString
                == "https://gateway.invalid/gemini/v1beta/models/gemini-3.8-flash:streamGenerateContent?alt=sse&key=g-test")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "g-test")
        #expect(LLMError.scrub("failed https://x/y?alt=sse&key=g-test now") == "failed https://x/y?alt=sse&key=<redacted> now")
    }
}

@Suite struct ChatCompletionsStreamTests {
    @Test func toolCallFragmentsAccumulateByIndex() async throws {
        let events = try await runChat("chat-tool.sse", tools: [moveTool])
        #expect(
            events == [
                .toolCall(id: "call_x", name: "files.move", argumentsJSON: #"{"to":"~/Docs"}"#),
                .toolCall(id: "call_y", name: "get_weather", argumentsJSON: "{}"),
                .usage(Usage(inputTokens: 50, cachedTokens: 32, outputTokens: 20)), .done(.toolCalls),
            ])
    }

    @Test func text() async throws {
        let events = try await runChat("chat-text.sse")
        #expect(events == [.textDelta("Hi"), .textDelta(" there"), .done(.stop)])
    }
}
