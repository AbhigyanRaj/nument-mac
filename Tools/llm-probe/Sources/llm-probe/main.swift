import Foundation
import OmiFoundation
import OmiLLM
import OmiSecrets

// Gateway probe. Prints a Markdown report (numbers only — never URLs or keys).
// Credentials: OMI_ENV_FILE or the nearest `.env.local` above the current directory.

// MARK: Setup

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
let envURL = ProcessInfo.processInfo.environment["OMI_ENV_FILE"].map { URL(fileURLWithPath: $0) }
    ?? DotEnv.find(from: cwd)
guard let envURL, let env = try? DotEnv.load(envURL),
    let openAIBase = env["OMI_OPENAI_BASE"].flatMap(URL.init(string:)),
    let geminiBase = env["OMI_GEMINI_BASE"].flatMap(URL.init(string:)),
    let key = env["OMI_GATEWAY_KEY"]
else { fail("missing .env.local with OMI_OPENAI_BASE / OMI_GEMINI_BASE / OMI_GATEWAY_KEY") }

let secrets = InMemorySecretStore([SecretKey.providerAPIKey("openai"): key, SecretKey.providerAPIKey("gemini"): key])
let openAIEndpoint = ProviderEndpoint(baseURL: openAIBase, secrets: secrets, secretKey: SecretKey.providerAPIKey("openai"))
let geminiEndpoint = ProviderEndpoint(baseURL: geminiBase, secrets: secrets, secretKey: SecretKey.providerAPIKey("gemini"))

func makeOpenAI(_ transport: URLSessionTransport) -> OpenAIResponsesProvider {
    OpenAIResponsesProvider(endpoint: openAIEndpoint, transport: transport)
}
func makeGemini(_ transport: URLSessionTransport) -> GeminiProvider {
    GeminiProvider(endpoint: geminiEndpoint, transport: transport)
}

nonisolated(unsafe) var callCount = 0  // LLM generation calls (single-threaded top-level code)
func out(_ line: String = "") {
    print(line)
}

// MARK: Measurement

struct Sample {
    var ttftMs: Double?
    var totalMs: Double
    var usage: Usage?
    var error: String?
    var toolCalls: [LLMCompletion.ToolCall] = []
    var text = ""
}

func run(_ provider: any LLMProvider, _ request: LLMRequest, model: ModelID) async -> Sample {
    callCount += 1
    let start = ContinuousClock.now
    var sample = Sample(totalMs: 0)
    do {
        for try await event in provider.stream(request, model: model) {
            switch event {
            case .textDelta(let t):
                if sample.ttftMs == nil { sample.ttftMs = ms(ContinuousClock.now - start) }
                sample.text += t
            case .toolCall(let id, let name, let args, let sig):
                if sample.ttftMs == nil { sample.ttftMs = ms(ContinuousClock.now - start) }
                sample.toolCalls.append(.init(id: id, name: name, argumentsJSON: args, signature: sig))
            case .usage(let u): sample.usage = u
            default: break
            }
        }
    } catch let e as LLMError {
        sample.error = e.description + " " + String((e.detail ?? "").prefix(160))
    } catch {
        sample.error = "\(type(of: error))"
    }
    sample.totalMs = ms(ContinuousClock.now - start)
    return sample
}

func ms(_ d: Duration) -> Double { Double(d.milliseconds) }

func percentile(_ values: [Double], _ p: Double) -> Double {
    guard !values.isEmpty else { return .nan }
    let sorted = values.sorted()
    let rank = Int((p * Double(sorted.count)).rounded(.up)) - 1
    return sorted[min(max(rank, 0), sorted.count - 1)]
}

func fmt(_ v: Double) -> String { v.isNaN ? "–" : String(Int(v.rounded())) }

// MARK: Prompts

let shortSystem = """
    You are Omi, a warm, brief voice assistant on a Mac. Reply in one short spoken sentence (max 20 words).
    Match the user's language: English, Hinglish in Roman script, or Hindi. Never use lists before the line ⁂.
    """

let tools: [ToolSpec] = {
    func t(_ name: String, _ desc: String, _ props: [JSONSchema.Property], _ risk: RiskLevel = .safe) -> ToolSpec {
        ToolSpec(name: name, description: desc, schema: .object(props), risk: risk)
    }
    return [
        t("files.move", "Moves files to a folder. Use for 'move/put/shift these files…'.",
          [.init("paths", .array(items: .string())), .init("destination", .string())], .reversible),
        t("files.search", "Finds files by name, kind or date.",
          [.init("query", .string()), .init("kind", .string(enumValues: ["pdf", "image", "doc", "any"]), required: false),
           .init("modified_after", .string(format: "date-time"), required: false)]),
        t("apps.open", "Opens or focuses an app.", [.init("app", .string())]),
        t("windows.arrange", "Arranges windows (left/right halves, maximise).",
          [.init("layout", .string(enumValues: ["left_right", "maximize", "center"])), .init("apps", .array(items: .string()), required: false)], .reversible),
        t("gmail.search", "Searches the owner's Gmail.", [.init("query", .string()), .init("max", .integer(minimum: 1, maximum: 20), required: false)]),
        t("gmail.send", "Sends an email. Risky: the app confirms.",
          [.init("to", .array(items: .string())), .init("subject", .string()), .init("body", .string()),
           .init("attachments", .array(items: .string()), required: false)], .risky),
        t("calendar.create", "Creates a calendar event.",
          [.init("title", .string()), .init("start", .string(format: "date-time")), .init("end", .string(format: "date-time"), required: false),
           .init("invitees", .array(items: .string()), required: false)], .reversible),
        t("calendar.list", "Lists events in a time range.", [.init("from", .string(format: "date-time")), .init("to", .string(format: "date-time"))]),
        t("whatsapp.send", "Sends a WhatsApp message to a person.", [.init("person", .string()), .init("text", .string())], .risky),
        t("whatsapp.read", "Reads recent messages from a chat.", [.init("person", .string()), .init("limit", .integer(), required: false)]),
        t("spotify.play", "Plays a song, artist or playlist on Spotify.", [.init("query", .string()), .init("shuffle", .boolean(), required: false)]),
        t("shell.run", "Runs a terminal command.", [.init("command", .string()), .init("cwd", .string(), required: false)], .risky),
        t("memory.save", "Saves something the owner asked to remember.", [.init("text", .string()), .init("sensitivity", .string(enumValues: ["normal", "personal", "sensitive"]))]),
        t("memory.forget", "Forgets a memory.", [.init("query", .string())]),
        t("get_weather", "Gets current weather for a city.", [.init("city", .string()), .init("unit", .string(enumValues: ["c", "f"]), required: false)]),
    ]
}()

/// ~4k tokens of stable prefix: persona + a long core notebook.
func bigSystem(nonce: String) -> String {
    var s = "Session \(nonce).\n" + shortSystem + "\n\n## About the owner\n"
    let topics = ["prefers chai over coffee", "works on the Voicely app", "studies at college in Pune",
                  "plays football on Sundays", "likes Arijit Singh and lo-fi", "uses Chrome with two profiles",
                  "keeps invoices in ~/Documents/Invoices", "talks to Rahul about the project daily",
                  "has a dentist appointment pattern every six months", "prefers meetings after 11 am"]
    var i = 0
    while s.count < 15_500 {
        let topic = topics[i % topics.count]
        s += "- Note \(i): The owner \(topic); confirmed on day \(i % 28 + 1) of month \(i % 12 + 1), confidence \(50 + i % 50)%.\n"
        i += 1
    }
    return s
}

func shortRequest(effort: ReasoningEffort?) -> LLMRequest {
    LLMRequest(
        job: .chat, messages: [.system(shortSystem), .user("Suggest a fun name for a grey cat. One line only.")],
        maxOutputTokens: 60, reasoningEffort: effort, promptCacheKey: "omi-probe-short")
}

func bigRequest(nonce: String, effort: ReasoningEffort?) -> LLMRequest {
    LLMRequest(
        job: .agent, messages: [.system(bigSystem(nonce: nonce)), .user("In one short sentence, what kinds of things can you do for me?")],
        tools: tools, maxOutputTokens: 80, reasoningEffort: effort, promptCacheKey: "omi-probe-\(nonce)")
}

// MARK: Report helpers

func row(_ label: String, _ samples: [Sample]) {
    let ok = samples.filter { $0.error == nil }
    let ttft = ok.compactMap(\.ttftMs)
    let total = ok.map(\.totalMs)
    let input = ok.compactMap { $0.usage?.inputTokens }
    let cached = ok.compactMap { $0.usage?.cachedTokens }
    let avgIn = input.isEmpty ? 0 : input.reduce(0, +) / input.count
    let avgCached = cached.isEmpty ? 0 : cached.reduce(0, +) / cached.count
    out("| \(label) | \(ok.count)/\(samples.count) | \(fmt(percentile(ttft, 0.5))) | \(fmt(percentile(ttft, 0.95))) | \(fmt(percentile(total, 0.5))) | \(fmt(percentile(total, 0.95))) | \(avgIn) | \(avgCached) |")
    for s in samples where s.error != nil { out("  - error: \(s.error ?? "")") }
}

// MARK: Probe

let warmTransport = URLSessionTransport()
let luna = makeOpenAI(warmTransport)
let flash = makeGemini(warmTransport)

// `llm-probe stream-check`: is the stream incremental through the gateway? (+ Sol effort check)
let mode = CommandLine.arguments.dropFirst().first
if mode == "stream-check" || mode == "chat-check" {
    await luna.prewarm()
    await flash.prewarm()
    let lunaChat = OpenAICompatibleChatProvider(id: .openAI, endpoint: openAIEndpoint, transport: warmTransport)
    out("## Streaming check (long answer, warm)")
    out()
    out("| model | TTFT ms | total ms | text deltas | output tok | ms from first to last delta |")
    out("|---|---|---|---|---|---|")
    let prompt = "List 15 facts about Pune, one per line, each about 15 words."
    let series: [(String, any LLMProvider, ModelID, ReasoningEffort)] = mode == "chat-check"
        ? [("Luna via /chat/completions", lunaChat, ModelID("gpt-6-luna"), .none)]
        : [("Luna", luna, ModelID("gpt-6-luna"), .none), ("Flash", flash, ModelID("gemini-3.8-flash"), .none)]
    for (name, provider, model, effort) in series {
        callCount += 1
        let start = ContinuousClock.now
        var first: Duration?
        var last: Duration?
        var deltas = 0
        var usage: Usage?
        do {
            let req = LLMRequest(job: .chat, messages: [.user(prompt)], maxOutputTokens: 700, reasoningEffort: effort)
            for try await e in provider.stream(req, model: model) {
                if case .textDelta = e {
                    deltas += 1
                    let t = ContinuousClock.now - start
                    if first == nil { first = t }
                    last = t
                }
                if case .usage(let u) = e { usage = u }
            }
            let total = ContinuousClock.now - start
            out("| \(name) | \(fmt(first.map(ms) ?? .nan)) | \(fmt(ms(total))) | \(deltas) | \(usage?.outputTokens ?? 0) | \(fmt(((last ?? .zero) - (first ?? .zero)).timeInterval * 1000)) |")
        } catch {
            out("| \(name) | error \(error) | | | | |")
        }
    }
    out()
    if mode == "chat-check" { exit(0) }
    let sol = await run(luna, LLMRequest(job: .hard, messages: [.user("Reply with: ok")], maxOutputTokens: 40, reasoningEffort: .low), model: "gpt-6.1-sol")
    out("- `gpt-6.1-sol` effort low: \(sol.error == nil ? "accepted, \(fmt(sol.totalMs)) ms" : "FAILED \(sol.error ?? "")")")
    out("Generation calls: \(callCount)")
    exit(0)
}

out("# LLM gateway probe")
out()
out("Run: \(ISO8601DateFormatter().string(from: Date()))")
out()

// 1. Models
out("## Model IDs")
out()
do {
    let geminiModels = Set(try await flash.listModels().map(\.rawValue))
    let openAIModels = try await luna.listModels()
    out("- OpenAI `GET /models`: \(openAIModels.count) models listed")
    out("- Gemini `GET /v1beta/models`: \(geminiModels.count) models (paginated)")
    for id in ["gemini-3.8-flash", "gemini-3.5-flash-lite", "gemini-3.5-transcribe", "gemini-3.8-flash-tts", "gemini-4-argon"] {
        out("  - `\(id)`: \(geminiModels.contains(id) ? "listed" : "NOT listed")")
    }
} catch {
    out("- model listing failed: \(error)")
}

// OpenAI IDs: the list is empty, so confirm by a minimal call.
for (id, effort) in [("gpt-6.1-terra", ReasoningEffort.none), ("gpt-6.1-sol", ReasoningEffort.none)] {
    let s = await run(luna, LLMRequest(job: .chat, messages: [.user("Reply with: ok")], maxOutputTokens: 16, reasoningEffort: effort), model: ModelID(id))
    out("  - `\(id)` (effort none): \(s.error == nil ? "200, \(fmt(s.totalMs)) ms" : "FAILED \(s.error ?? "")")")
}

// gpt-transcribe: 1 s of silence through /audio/transcriptions.
func silentWAV(seconds: Double = 1, rate: Int = 16_000) -> Data {
    let samples = Int(Double(rate) * seconds)
    var d = Data()
    func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
    func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
    d.append(Data("RIFF".utf8)); u32(UInt32(36 + samples * 2)); d.append(Data("WAVEfmt ".utf8))
    u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
    d.append(Data("data".utf8)); u32(UInt32(samples * 2)); d.append(Data(count: samples * 2))
    return d
}
do {
    callCount += 1
    let boundary = "omi-\(UUID().uuidString)"
    var body = Data()
    func field(_ name: String, _ value: String) {
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
    }
    field("model", "gpt-transcribe")
    body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"s.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
    body.append(silentWAV())
    body.append(Data("\r\n--\(boundary)--\r\n".utf8))
    var request = URLRequest(url: openAIBase.appendingPathComponent("audio/transcriptions"))
    request.httpMethod = "POST"
    request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    let start = ContinuousClock.now
    let (head, data) = try await warmTransport.data(request)
    let snippet = head.status == 200 ? "" : " " + String(String(decoding: data.prefix(160), as: UTF8.self).filter { $0 != "\n" })
    out("  - `gpt-transcribe` (/audio/transcriptions, 1 s silence): HTTP \(head.status), \(fmt(ms(ContinuousClock.now - start))) ms\(snippet)")
} catch {
    out("  - `gpt-transcribe`: request failed \(type(of: error))")
}
out()

// 2. Parameter acceptance
out("## Parameter acceptance")
out()
for effort in [ReasoningEffort.none, .minimal, .low] {
    let s = await run(luna, shortRequest(effort: effort), model: "gpt-6-luna")
    out("- Luna reasoning.effort=\(effort.rawValue): \(s.error == nil ? "accepted" : "rejected — \(s.error ?? "")")")
}
for effort in [ReasoningEffort.none, .minimal, .low] {
    let s = await run(flash, shortRequest(effort: effort), model: "gemini-3.8-flash")
    let mapped = effort == .none ? "thinkingBudget=0" : "thinkingLevel=\(effort.rawValue)"
    out("- Flash \(mapped): \(s.error == nil ? "accepted" : "rejected — \(s.error ?? "")")")
}
out("- `store:false` and `prompt_cache_key` are sent on every Luna call above (accepted when the call succeeded).")
out()

// 3. Cold vs warm connection
out("## Cold vs warm connection")
out()
final class MetricsCollector: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    var metrics: URLSessionTaskMetrics?
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        self.metrics = metrics
    }
}
func timedGET(_ session: URLSession, _ request: URLRequest) async -> (total: Double, connect: Double, tls: Double, reused: Bool)? {
    let collector = MetricsCollector()
    guard let _ = try? await session.data(for: request, delegate: collector),
        let t = collector.metrics?.transactionMetrics.last
    else { return nil }
    let total = collector.metrics.map { $0.taskInterval.duration * 1000 } ?? 0
    var connect = 0.0
    var tls = 0.0
    if let cs = t.connectStartDate, let ce = t.connectEndDate { connect = ce.timeIntervalSince(cs) * 1000 }
    if let ss = t.secureConnectionStartDate, let se = t.secureConnectionEndDate { tls = se.timeIntervalSince(ss) * 1000 }
    return (total, connect, tls, t.isReusedConnection)
}
out("| endpoint | request | total ms | TCP+TLS connect ms | TLS ms | reused |")
out("|---|---|---|---|---|---|")
for (name, url, header) in [
    ("OpenAI", openAIBase.appendingPathComponent("models"), ("Authorization", "Bearer \(key)")),
    ("Gemini", geminiBase.appendingPathComponent("v1beta/models").appending(queryItems: [URLQueryItem(name: "pageSize", value: "1")]), ("x-goog-api-key", key)),
] {
    let session = URLSession(configuration: URLSessionTransport.makeConfiguration())
    var request = URLRequest(url: url)
    request.setValue(header.1, forHTTPHeaderField: header.0)
    for label in ["cold", "warm", "warm"] {
        if let m = await timedGET(session, request) {
            out("| \(name) | GET models (\(label)) | \(fmt(m.total)) | \(fmt(m.connect)) | \(fmt(m.tls)) | \(m.reused) |")
        }
    }
    session.invalidateAndCancel()
}
out()

// Cold LLM call (fresh session, no pre-warm) vs pre-warmed.
out("| model | short prompt | TTFT ms | total ms |")
out("|---|---|---|---|")
for (name, model, isGemini) in [("Luna", ModelID("gpt-6-luna"), false), ("Flash", ModelID("gemini-3.8-flash"), true)] {
    for label in ["cold (new session)", "pre-warmed (new session + GET models first)"] {
        let transport = URLSessionTransport()
        let provider: any LLMProvider = isGemini ? makeGemini(transport) : makeOpenAI(transport)
        if label.hasPrefix("pre") { await provider.prewarm() }
        let s = await run(provider, shortRequest(effort: ReasoningEffort.none), model: model)
        out("| \(name) | \(label) | \(fmt(s.ttftMs ?? .nan)) | \(fmt(s.totalMs))\(s.error.map { " (error \($0))" } ?? "") |")
        transport.session.invalidateAndCancel()
    }
}
out()

// 4. Latency series (warm shared session)
await luna.prewarm()
await flash.prewarm()
out("## Latency (warm connection)")
out()
out("| series | ok | TTFT p50 | TTFT p95 | total p50 | total p95 | avg input tok | avg cached tok |")
out("|---|---|---|---|---|---|---|---|")
for (name, provider, model) in [("Luna", luna as any LLMProvider, ModelID("gpt-6-luna")), ("Flash", flash as any LLMProvider, ModelID("gemini-3.8-flash"))] {
    var a: [Sample] = []
    for _ in 0..<10 { a.append(await run(provider, shortRequest(effort: ReasoningEffort.none), model: model)) }
    row("\(name) (a) short, effort none", a)
    var low: [Sample] = []
    for _ in 0..<2 { low.append(await run(provider, shortRequest(effort: .low), model: model)) }
    row("\(name) (a) short, effort low", low)
    var b: [Sample] = []
    var c: [Sample] = []
    for i in 0..<6 {
        let nonce = "\(name)-\(UUID().uuidString.prefix(8))-\(i)"
        b.append(await run(provider, bigRequest(nonce: nonce, effort: ReasoningEffort.none), model: model))
        c.append(await run(provider, bigRequest(nonce: nonce, effort: ReasoningEffort.none), model: model))
    }
    row("\(name) (b) ~4k tok + 15 tools, first", b)
    row("\(name) (c) same prompt repeated", c)
}
out()

// 5. Tool round trips through LLMClient (routing, events, recording, cost)
out("## Tool round trip (LLMClient)")
out()
let weatherTool = tools.filter { $0.name == "get_weather" }
let table = RoutingTable(
    models: [
        "gpt-6-luna": .init(provider: .openAI, efforts: [.none, .low, .medium, .high], firstTokenTimeoutMs: 8000),
        "gemini-3.8-flash": .init(provider: .gemini, efforts: [.none, .low, .medium, .high], firstTokenTimeoutMs: 8000),
    ],
    jobs: [
        "agent": .init(primary: .init(model: "gpt-6-luna", effort: ReasoningEffort.none)),
        "chat": .init(primary: .init(model: "gemini-3.8-flash", effort: ReasoningEffort.none)),
    ])
let recorder = InMemoryLLMCallRecorder()
let prices = PriceTable(models: [
    "gpt-6-luna": .init(input: 0.10, cachedInput: 0.01, output: 0.50), "gemini-3.8-flash": .init(input: 0.75, output: 3.75),
])
let client = LLMClient(
    providers: [luna, flash], router: Router(table: table), ledger: CostLedger(prices: prices), recorder: recorder)

func roundTrip(job: Job, label: String, secondJob: Job? = nil) async {
    let start = ContinuousClock.now
    var messages: [Message] = [.system(shortSystem + "\nUse tools to get facts."), .user("What's the weather in Pune right now?")]
    do {
        callCount += 1
        let first = try await client.complete(LLMRequest(job: job, messages: messages, tools: weatherTool, maxOutputTokens: 200))
        guard let call = first.toolCalls.first else {
            out("- \(label): no tool call (text: \(first.text.count) chars)")
            return
        }
        messages.append(first.assistantMessage)
        messages.append(Message(role: .tool, parts: [.toolResult(id: call.id, name: call.name, json: #"{"city":"Pune","temp_c":27,"sky":"clear"}"#, untrusted: false)]))
        callCount += 1
        let second = try await client.complete(LLMRequest(job: secondJob ?? job, messages: messages, tools: weatherTool, maxOutputTokens: 120))
        let ok = second.text.contains("27")
        out("- \(label): tool `\(call.name)` args \(call.argumentsJSON.count) chars, signature \(call.signature == nil ? "none" : "present") → final answer \(ok ? "uses result" : "does NOT mention result") (\(second.model?.rawValue ?? "?")); \(fmt(ms(ContinuousClock.now - start))) ms total")
    } catch {
        out("- \(label): FAILED \(error)")
    }
}
await roundTrip(job: .agent, label: "Luna → Luna")
await roundTrip(job: .chat, label: "Flash → Flash")
await roundTrip(job: .agent, label: "Luna call → Flash answer (history without thoughtSignature)", secondJob: .chat)
let calls = await recorder.calls
out()
out("Recorded \(calls.count) llm_call rows; statuses: \(Set(calls.map(\.status)).sorted()); total cost ₹\(String(format: "%.5f", calls.compactMap(\.costINR).reduce(0, +)))")
out()
out("Generation calls made by this probe: \(callCount)")
