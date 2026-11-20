import Foundation
import OmiFoundation
import OmiSecrets
import Synchronization

@testable import OmiLLM

enum Fixture {
    static let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")

    static func data(_ name: String) throws -> Data {
        guard let text = SSEFixtures.all[name] else { throw CocoaError(.fileNoSuchFile) }
        return Data(text.utf8)
    }

    /// Repo root (…/Packages/OmiCore/Tests/OmiLLMTests → up 4).
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
}

/// Splits data into chunks of `size` bytes (to exercise arbitrary boundaries).
func chunks(_ data: Data, size: Int) -> [Data] {
    stride(from: 0, to: data.count, by: size).map { data.subdata(in: $0..<min($0 + size, data.count)) }
}

/// Scripted transport: each call pops the next response.
final class FakeTransport: HTTPTransport {
    struct Response: Sendable {
        var status: Int
        var headers: [String: String] = [:]
        var body: [Data]
    }

    private let queue: Mutex<[Response]>
    let requests = Mutex<[URLRequest]>([])

    init(_ responses: [Response]) {
        queue = Mutex(responses)
    }

    func stream(_ request: URLRequest) -> AsyncThrowingStream<HTTPStreamPart, any Error> {
        requests.withLock { $0.append(request) }
        let next = queue.withLock { q -> Response? in q.isEmpty ? nil : q.removeFirst() }
        return AsyncThrowingStream { continuation in
            guard let next else {
                continuation.finish(throwing: URLError(.cannotConnectToHost))
                return
            }
            continuation.yield(.head(HTTPResponseHead(status: next.status, headers: next.headers)))
            for chunk in next.body { continuation.yield(.body(chunk)) }
            continuation.finish()
        }
    }

    func data(_ request: URLRequest) async throws -> (HTTPResponseHead, Data) {
        requests.withLock { $0.append(request) }
        let next = queue.withLock { q -> Response? in q.isEmpty ? nil : q.removeFirst() }
        guard let next else { throw URLError(.cannotConnectToHost) }
        return (HTTPResponseHead(status: next.status, headers: next.headers), next.body.reduce(Data(), +))
    }
}

func collect(_ stream: AsyncThrowingStream<LLMEvent, any Error>) async throws -> [LLMEvent] {
    var out: [LLMEvent] = []
    for try await e in stream { out.append(e) }
    return out
}

let testSecrets = InMemorySecretStore(["provider.openai.apiKey": "sk-test", "provider.gemini.apiKey": "g-test"])

func openAIEndpoint() -> ProviderEndpoint {
    ProviderEndpoint(
        baseURL: URL(string: "https://gateway.invalid/v1/") ?? URL(fileURLWithPath: "/"), secrets: testSecrets,
        secretKey: SecretKey.providerAPIKey("openai"))
}

func geminiEndpoint() -> ProviderEndpoint {
    ProviderEndpoint(
        baseURL: URL(string: "https://gateway.invalid/gemini") ?? URL(fileURLWithPath: "/"), secrets: testSecrets,
        secretKey: SecretKey.providerAPIKey("gemini"))
}

/// A provider whose behaviour per call is scripted.
final class FakeProvider: LLMProvider {
    enum Step: Sendable {
        case events([LLMEvent])
        case fail(LLMError)
        /// Emits these events, then fails.
        case partial([LLMEvent], LLMError)
        /// Never produces anything (for timeouts).
        case hang
    }

    let id: ProviderID
    private let steps: Mutex<[Step]>
    let calls = Mutex<[(ModelID, LLMRequest)]>([])

    init(id: ProviderID, _ steps: [Step]) {
        self.id = id
        self.steps = Mutex(steps)
    }

    var callCount: Int { calls.withLock { $0.count } }

    func stream(_ request: LLMRequest, model: ModelID) -> AsyncThrowingStream<LLMEvent, any Error> {
        calls.withLock { $0.append((model, request)) }
        let step = steps.withLock { s -> Step in s.isEmpty ? .fail(.truncated) : s.removeFirst() }
        return AsyncThrowingStream { continuation in
            switch step {
            case .events(let events):
                for e in events { continuation.yield(e) }
                continuation.finish()
            case .fail(let error):
                continuation.finish(throwing: error)
            case .partial(let events, let error):
                for e in events { continuation.yield(e) }
                continuation.finish(throwing: error)
            case .hang:
                let task = Task {
                    while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                    continuation.finish(throwing: CancellationError())
                }
                continuation.onTermination = { _ in task.cancel() }
            }
        }
    }

    func listModels() async throws -> [ModelID] { [] }

    let prewarms = Mutex(0)
    func prewarm() async { prewarms.withLock { $0 += 1 } }
}

/// Completes short sleeps instantly (recording them and moving time forward); sleeps longer than `blockAbove`
/// (the client's timeout watchdog) wait until cancelled.
final class SkippingClock: OmiClock {
    private let state = Mutex<(now: Date, slept: [Duration])>((Date(timeIntervalSince1970: 1_800_000_000), []))
    let blockAbove: Duration

    init(blockAbove: Duration = .seconds(5)) {
        self.blockAbove = blockAbove
    }

    var now: Date { state.withLock { $0.now } }
    var slept: [Duration] { state.withLock { $0.slept } }

    func sleep(for duration: Duration) async throws {
        if duration > blockAbove {
            while true {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        state.withLock {
            $0.slept.append(duration)
            $0.now = $0.now.addingTimeInterval(duration.timeInterval)
        }
        await Task.yield()
    }
}

func routingTableFromRepo() throws -> RoutingTable {
    try RoutingTable.load(from: Fixture.repoRoot.appendingPathComponent("App/Resources/models-llm.json"))
}

func priceTableFromRepo() throws -> PriceTable {
    try PriceTable.load(from: Fixture.repoRoot.appendingPathComponent("App/Resources/prices.json"))
}

let okEvents: [LLMEvent] = [.textDelta("Hi"), .usage(Usage(inputTokens: 1000, cachedTokens: 0, outputTokens: 100)), .done(.stop)]

