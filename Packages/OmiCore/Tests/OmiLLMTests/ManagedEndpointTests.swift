import Foundation
import OmiFoundation
import OmiSecrets
import Testing
@testable import OmiLLM

/// Managed AI: requests to the Nument proxy carry the device token and name their job.
@Suite struct ManagedEndpointTests {
    let keys = InMemorySecretStore(["provider.openai.apiKey": "device-token", "provider.gemini.apiKey": "device-token"])

    @Test func openAIRequestsCarryTokenAndJob() async throws {
        let transport = FakeTransport([.init(status: 500, body: [Data()])])
        let ep = ProviderEndpoint(baseURL: URL(string: "https://api.nument.in/v1/ai/openai")!, secrets: keys,
                                  secretKey: SecretKey.providerAPIKey("openai"), managed: true)
        let provider = OpenAIResponsesProvider(endpoint: ep, transport: transport)
        _ = try? await collect(provider.stream(LLMRequest(job: .chat, messages: [.user("hi")]), model: ModelID("m")))
        let req = try #require(transport.requests.withLock { $0.first })
        #expect(req.url?.absoluteString == "https://api.nument.in/v1/ai/openai/responses")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer device-token")
        #expect(req.value(forHTTPHeaderField: "x-nument-job") == "chat")
    }

    @Test func geminiRequestsCarryTokenAndJob() async throws {
        let transport = FakeTransport([.init(status: 500, body: [Data()])])
        let ep = ProviderEndpoint(baseURL: URL(string: "https://api.nument.in/v1/ai/gemini")!, secrets: keys,
                                  secretKey: SecretKey.providerAPIKey("gemini"), managed: true)
        let provider = GeminiProvider(endpoint: ep, transport: transport)
        _ = try? await collect(provider.stream(LLMRequest(job: .summarize, messages: [.user("hi")]), model: ModelID("g")))
        let req = try #require(transport.requests.withLock { $0.first })
        #expect(req.url?.path.hasPrefix("/v1/ai/gemini/v1beta/models/g:streamGenerateContent") == true)
        #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == "device-token")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer device-token")
        #expect(req.value(forHTTPHeaderField: "x-nument-job") == "summarize")
    }

    @Test func unmanagedEndpointsSendNoNumentHeaders() async throws {
        let transport = FakeTransport([.init(status: 500, body: [Data()])])
        let provider = GeminiProvider(endpoint: geminiEndpoint(), transport: transport)
        _ = try? await collect(provider.stream(LLMRequest(job: .chat, messages: [.user("hi")]), model: ModelID("g")))
        let req = try #require(transport.requests.withLock { $0.first })
        #expect(req.value(forHTTPHeaderField: "x-nument-job") == nil)
        #expect(req.value(forHTTPHeaderField: "Authorization") == nil)
    }
}
