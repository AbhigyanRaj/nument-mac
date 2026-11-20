import Foundation
import OmiLLM
import OmiSecrets
import Testing

@testable import OmiAgent

/// Live smoke test through the gateway with the full tool catalog (checks the real wire format of every tool
/// schema). Skipped unless `OMI_LIVE=1`; credentials come from the nearest `.env.local` and are never printed.
private let isLive = ProcessInfo.processInfo.environment["OMI_LIVE"] == "1"

@Suite(.enabled(if: isLive, "set OMI_LIVE=1 to call the gateway"), .serialized)
struct AgentLiveTests {
    func liveRuntime() throws -> AgentRuntime {
        let envURL = try #require(DotEnv.find(from: URL(fileURLWithPath: #filePath)))
        let env = try DotEnv.load(envURL)
        let base = try #require(env["OMI_OPENAI_BASE"].flatMap(URL.init(string:)))
        let key = try #require(env["OMI_GATEWAY_KEY"])
        let secrets = InMemorySecretStore([SecretKey.providerAPIKey("openai"): key])
        let provider = OpenAIResponsesProvider(
            endpoint: ProviderEndpoint(baseURL: base, secrets: secrets, secretKey: SecretKey.providerAPIKey("openai")),
            transport: URLSessionTransport())
        let client = LLMClient(providers: [provider], router: Router(table: testRoutingTable()))
        var config = AgentConfiguration(ownerName: "Abhigyan")
        config.dryRun = true
        let deps = AgentDependencies(
            llm: client, prompts: try AgentFixtures.prompts(), confirmations: RejectingConfirmationHandler(),
            services: ToolServices(claudeCode: nil))
        return AgentRuntime(configuration: config, dependencies: deps)
    }

    @Test func everyToolSchemaIsAccepted() async throws {
        let envURL = try #require(DotEnv.find(from: URL(fileURLWithPath: #filePath)))
        let env = try DotEnv.load(envURL)
        let base = try #require(env["OMI_OPENAI_BASE"].flatMap(URL.init(string:)))
        let secrets = InMemorySecretStore([SecretKey.providerAPIKey("openai"): try #require(env["OMI_GATEWAY_KEY"])])
        let client = LLMClient(
            providers: [
                OpenAIResponsesProvider(
                    endpoint: ProviderEndpoint(baseURL: base, secrets: secrets, secretKey: SecretKey.providerAPIKey("openai")),
                    transport: URLSessionTransport())
            ], router: Router(table: testRoutingTable()))
        let registry = ToolRegistry.standard()
        let specs = registry.specs(for: Set(registry.packs))
        let completion = try await client.complete(
            LLMRequest(job: .agent, messages: [.system("Reply with the word ok."), .user("ok?")], tools: specs, maxOutputTokens: 50))
        #expect(!completion.text.isEmpty || !completion.toolCalls.isEmpty)
    }

    @Test func answersAndUsesATool() async throws {
        let runtime = try liveRuntime()
        var events: [AgentEvent] = []
        for await e in await runtime.handle(AgentInput("What's my battery level? Also, what's 18% of 4500?")) {
            events.append(e)
        }
        let outcome = try #require(events.outcome)
        #expect(outcome.status == .answered, "status \(outcome.status)")
        #expect(!events.contains { if case .error = $0 { return true } else { return false } })
        #expect(outcome.steps.contains { $0.tool == "system.battery" })
        #expect(outcome.spoken.contains("810"))
    }
}
