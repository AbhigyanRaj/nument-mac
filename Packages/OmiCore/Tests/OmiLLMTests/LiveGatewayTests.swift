import Foundation
import OmiFoundation
import OmiSecrets
import Testing

@testable import OmiLLM

/// Live smoke test through the gateway. Skipped unless `OMI_LIVE=1`; credentials come from the nearest
/// `.env.local` (never printed). Each test makes exactly two generation calls.
private let isLive = ProcessInfo.processInfo.environment["OMI_LIVE"] == "1"

private func liveClient(job: Job, model: String) throws -> (LLMClient, InMemoryLLMCallRecorder) {
    let envURL = try #require(DotEnv.find(from: URL(fileURLWithPath: #filePath)))
    let env = try DotEnv.load(envURL)
    let openAIBase = try #require(env["OMI_OPENAI_BASE"].flatMap(URL.init(string:)))
    let geminiBase = try #require(env["OMI_GEMINI_BASE"].flatMap(URL.init(string:)))
    let key = try #require(env["OMI_GATEWAY_KEY"])
    let secrets = InMemorySecretStore([SecretKey.providerAPIKey("openai"): key, SecretKey.providerAPIKey("gemini"): key])
    let transport = URLSessionTransport()
    let table = try routingTableFromRepo()
    var single = table
    let effort: ReasoningEffort = model.hasPrefix("gemini") ? .low : .none
    single.jobs = [job.rawValue: .init(primary: .init(model: model, effort: effort), maxOutputTokens: 300)]
    let recorder = InMemoryLLMCallRecorder()
    let client = LLMClient(
        providers: [
            OpenAIResponsesProvider(
                endpoint: ProviderEndpoint(baseURL: openAIBase, secrets: secrets, secretKey: SecretKey.providerAPIKey("openai")),
                transport: transport),
            GeminiProvider(
                endpoint: ProviderEndpoint(baseURL: geminiBase, secrets: secrets, secretKey: SecretKey.providerAPIKey("gemini")),
                transport: transport),
        ],
        router: Router(table: single), ledger: CostLedger(prices: try priceTableFromRepo()), recorder: recorder)
    return (client, recorder)
}

private func toolRoundTrip(model: String) async throws {
    let (client, recorder) = try liveClient(job: .agent, model: model)
    let tool = ToolSpec(
        name: "weather.get", description: "Gets current weather for a city.",
        schema: .object([.init("city", .string()), .init("unit", .string(enumValues: ["c", "f"]), required: false)]))
    var messages: [Message] = [
        .system("You are Omi. Use tools for facts. Reply in one short sentence."), .user("What's the weather in Pune?"),
    ]
    let first = try await client.complete(LLMRequest(job: .agent, messages: messages, tools: [tool], maxOutputTokens: 200))
    let call = try #require(first.toolCalls.first)
    #expect(call.name == "weather.get", "dotted name survives the wire codec")
    #expect(try JSONValue.parse(call.argumentsJSON)["city"]?.stringValue?.lowercased().contains("pune") == true)
    messages.append(first.assistantMessage)
    messages.append(
        Message(role: .tool, parts: [.toolResult(id: call.id, name: call.name, json: #"{"temp_c":27,"sky":"clear"}"#, untrusted: false)]))
    let second = try await client.complete(LLMRequest(job: .agent, messages: messages, tools: [tool], maxOutputTokens: 200))
    #expect(second.text.contains("27"))
    #expect(second.model?.rawValue == model)
    let calls = await recorder.calls
    #expect(calls.count == 2 && calls.allSatisfy { $0.status == "ok" && ($0.costINR ?? 0) > 0 && $0.ttftMs != nil })
}

@Suite(.enabled(if: isLive, "set OMI_LIVE=1 to call the gateway"), .serialized)
struct LiveGatewayTests {
    @Test func lunaToolRoundTrip() async throws { try await toolRoundTrip(model: "gpt-6-luna") }
    @Test func flashToolRoundTrip() async throws { try await toolRoundTrip(model: "gemini-3.8-flash") }
}
