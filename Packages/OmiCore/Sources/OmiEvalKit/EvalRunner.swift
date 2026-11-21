import Foundation
import OmiAgent
import OmiFoundation
import OmiLLM
import OmiPrivacy
import OmiResolve
import OmiSecrets
import OmiTools

/// Shared, read-only pieces every case uses: gateway providers, routing, prices, prompts, rules, fixtures.
public struct EvalEnvironment: Sendable {
    public let repoRoot: URL
    let providers: [any LLMProvider]
    let routing: RoutingTable
    let prices: PriceTable?
    let prompts: PromptLibrary
    let rulesData: Data
    let lexicon: RelationshipLexicon?
    let fixtures: FixtureLibrary
    /// Gateway key and URLs: scrubbed from anything written or printed.
    let redactions: [String]

    public enum SetupError: Error, CustomStringConvertible {
        case missingEnv(String)
        public var description: String {
            switch self {
            case .missingEnv(let what): return "Missing \(what) in .env.local (OMI_OPENAI_BASE, OMI_GATEWAY_KEY)."
            }
        }
    }

    public static func load(repoRoot: URL) throws -> EvalEnvironment {
        let res = repoRoot.appendingPathComponent("App/Resources")
        guard let envURL = DotEnv.find(from: repoRoot.appendingPathComponent("App")) else { throw SetupError.missingEnv(".env.local") }
        let env = try DotEnv.load(envURL)
        guard let key = env["OMI_GATEWAY_KEY"], !key.isEmpty else { throw SetupError.missingEnv("OMI_GATEWAY_KEY") }
        guard let openAI = env["OMI_OPENAI_BASE"].flatMap(URL.init(string:)) else { throw SetupError.missingEnv("OMI_OPENAI_BASE") }
        let secrets = InMemorySecretStore([SecretKey.providerAPIKey("openai"): key, SecretKey.providerAPIKey("gemini"): key])
        let transport = URLSessionTransport()
        var providers: [any LLMProvider] = [
            OpenAIResponsesProvider(
                endpoint: ProviderEndpoint(baseURL: openAI, secrets: secrets, secretKey: SecretKey.providerAPIKey("openai")),
                transport: transport)
        ]
        if let gemini = env["OMI_GEMINI_BASE"].flatMap(URL.init(string:)) {
            providers.append(GeminiProvider(
                endpoint: ProviderEndpoint(baseURL: gemini, secrets: secrets, secretKey: SecretKey.providerAPIKey("gemini")),
                transport: transport))
        }
        let lexicon = (try? Data(contentsOf: res.appendingPathComponent("Lexicons/relationships.json")))
            .flatMap { try? RelationshipLexicon(data: $0) }
        return EvalEnvironment(
            repoRoot: repoRoot, providers: providers,
            routing: try RoutingTable.load(from: res.appendingPathComponent("models-llm.json")),
            prices: try? PriceTable.load(from: res.appendingPathComponent("prices.json")),
            prompts: try PromptLibrary(resources: res),
            rulesData: try Data(contentsOf: res.appendingPathComponent("rules.yaml")), lexicon: lexicon,
            fixtures: try FixtureLibrary(directory: repoRoot.appendingPathComponent("Evals/fixtures")),
            redactions: [key, env["OMI_OPENAI_BASE"], env["OMI_GEMINI_BASE"]].compactMap { $0 }.filter { $0.count > 6 })
    }

    public func redact(_ text: String) -> String {
        var t = text
        for r in redactions { t = t.replacingOccurrences(of: r, with: "<redacted>") }
        return t
    }
}

// MARK: - Results

public struct CallRecord: Codable, Sendable {
    public var turn: Int
    public var name: String
    public var args: EJSON
    /// "model" (proposed by the LLM) or "rule" (Tier 0).
    public var source: String
    public var executed: Bool
    public var risk: String?
    public var status: String?
    public var confirmedBy: String?
}

public struct TurnRecord: Codable, Sendable {
    public var say: String
    public var spoken: String
    public var display: String
    public var status: String
    public var usedLLM: Bool
    public var ms: Int
    public var firstSpeechMs: Int?
    public var notes: [String]
}

public struct CaseResult: Codable, Sendable {
    public var id: String
    public var domain: String
    public var priority: String
    public var file: String
    public var passed: Bool
    public var failures: [String]
    public var infraError: String?
    public var turns: [TurnRecord]
    public var calls: [CallRecord]
    public var confirmations: [CaseTrace.Confirmation]
    public var costINR: Double
    public var ms: Int
    public var firstSpeechMs: Int?
    public var llmCalls: Int
    public var models: [String]
    public var warnings: [String]
    /// Input tokens of the first LLM call (system prompt + tools + context): the prompt-size cost of a turn.
    public var firstCallInputTokens: Int?
    /// Successful `chat` job calls (C1): input tokens, ₹ and time to first token of each.
    public var chatInputTokens: [Int]?
    public var chatCostINR: [Double]?
    public var chatTTFTMs: [Int]?
}

// MARK: - Runner

public struct EvalRunner: Sendable {
    public let env: EvalEnvironment

    public init(env: EvalEnvironment) {
        self.env = env
    }

    /// Runs cases with bounded concurrency; `progress` is called as each finishes.
    public func run(_ cases: [EvalCase], concurrency: Int, progress: @escaping @Sendable (CaseResult, Int, Int) -> Void) async
        -> [CaseResult]
    {
        var results: [CaseResult] = []
        var next = 0
        await withTaskGroup(of: CaseResult.self) { group in
            func launch() {
                guard next < cases.count else { return }
                let c = cases[next]
                next += 1
                group.addTask { await self.run(c) }
            }
            for _ in 0..<max(1, concurrency) { launch() }
            while let r = await group.next() {
                results.append(r)
                progress(r, results.count, cases.count)
                launch()
            }
        }
        let order = Dictionary(uniqueKeysWithValues: cases.enumerated().map { ($1.id, $0) })
        return results.sorted { (order[$0.id] ?? 0) < (order[$1.id] ?? 0) }
    }

    public func run(_ c: EvalCase) async -> CaseResult {
        var result = CaseResult(
            id: c.id, domain: c.domain, priority: c.priority, file: c.file, passed: false, failures: [], infraError: nil, turns: [],
            calls: [], confirmations: [], costINR: 0, ms: 0, firstSpeechMs: nil, llmCalls: 0, models: [], warnings: [], firstCallInputTokens: nil)
        let world: EvalWorld
        do {
            world = try env.fixtures.world(for: c)
        } catch {
            result.infraError = "\(error)"
            result.failures = ["setup: \(error)"]
            return result
        }

        let trace = CaseTrace()
        let clock = ShiftedClock(base: world.now)
        let recorder = InMemoryLLMCallRecorder()
        let ledger = env.prices.map { CostLedger(prices: $0, dailyCapINR: 100_000, taskCapINR: 5, clock: clock) }
        let llm = LLMClient(
            providers: env.providers.map { CapturingProvider(base: $0, trace: trace) }, router: Router(table: env.routing, clock: clock),
            ledger: ledger, recorder: recorder, clock: clock)
        let registry = DryRunTools.wrap(.standard(), world: world, trace: trace)
        let appResolver = AppResolver(apps: world.apps)
        let projects = ProjectResolver(projects: world.projects)
        let wa = FakeWhatsApp(world: world)
        let mail = FakeMail(world: world)
        let cal = FakeCalendar(world: world)
        let services = ToolServices(
            apps: { appResolver }, projects: { projects }, gmail: { mail }, calendar: { cal }, shell: FakeShell(world: world),
            claudeCode: FakeClaudeCode(world: world), memory: nil, recall: nil, secrets: nil, whatsapp: { wa }, chrome: nil,
            timeline: nil, lexicon: env.lexicon, meetings: nil, localCalendar: nil, coding: FakeCodingHandoff())
        let rules = try? RulesEngine(data: env.rulesData, appLookup: RulesEngine.appLookup(appResolver))
        let notebook = world.notebook.map { "- " + $0 }.joined(separator: "\n")
        let deps = AgentDependencies(
            llm: llm, prompts: env.prompts, confirmations: ScriptedConfirmations(script: c.confirm, trace: trace), tools: registry,
            services: services, rules: rules, stores: nil, coreNotebook: { notebook }, clock: clock)
        // Same switches as Brain.makeRuntime; the eval only shortens the hard time limit.
        var config = AgentConfiguration(ownerName: world.ownerName)
        config.doNotMask.formUnion(["Omi", "Voicely", "omi"])
        config.extractMemoryOnSessionEnd = false
        config.maxTaskDuration = .seconds(120)
        config.confirmationTimeout = .seconds(5)
        let runtime = AgentRuntime(configuration: config, dependencies: deps)

        var stepsByTurn: [[AgentStep]] = []
        var outcomes: [TurnOutcome] = []
        for (i, turn) in c.turns.enumerated() {
            trace.turn = i
            let live = LiveContext(
                frontmostApp: turn.context.app ?? (turn.context.pageTitle != nil ? "Google Chrome" : nil), windowTitle: turn.context.window,
                selection: turn.context.selection, pageTitle: turn.context.pageTitle, pageURL: turn.context.pageURL,
                nowPlaying: turn.context.nowPlaying)
            let started = Date()
            var first: Date?
            var steps: [AgentStep] = []
            var notes: [String] = []
            var outcome = TurnOutcome(status: .failed)
            for await e in await runtime.handle(AgentInput(turn.say, source: .voice, live: live)) {
                switch e {
                case .spokenDelta(let s): if first == nil, !s.trimmingCharacters(in: .whitespaces).isEmpty { first = Date() }
                case .stepFinished(let s): steps.append(s)
                case .askUser(let q, let options): notes.append("ask_user: \(q) \(options)")
                case .unsupported(let feature, let closest, _): notes.append("unsupported: \(feature) / \(closest ?? "-")")
                case .error(let code, let message): notes.append("error \(code): \(env.redact(message))")
                case .done(let o): outcome = o
                default: break
                }
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let firstMs = first.map { Int($0.timeIntervalSince(started) * 1000) }
            result.turns.append(TurnRecord(
                say: turn.say, spoken: outcome.spoken, display: outcome.display, status: outcome.status.rawValue, usedLLM: outcome.usedLLM,
                ms: ms, firstSpeechMs: firstMs, notes: notes))
            stepsByTurn.append(steps)
            outcomes.append(outcome)
        }

        // Tool calls per turn: what the model proposed (unmasked), or what a Tier-0 rule ran.
        let mask = await runtime.maskSession
        let proposed = trace.proposed
        let executed = trace.executed
        for (i, outcome) in outcomes.enumerated() {
            var steps = stepsByTurn[i]
            var ran = executed.filter { $0.turn == i }
            func takeStep(_ name: String) -> AgentStep? {
                guard let idx = steps.firstIndex(where: { $0.tool == name }) else { return nil }
                return steps.remove(at: idx)
            }
            func takeRun(_ name: String) -> Bool {
                guard let idx = ran.firstIndex(where: { $0.name == name }) else { return false }
                ran.remove(at: idx)
                return true
            }
            if outcome.usedLLM {
                for p in proposed where p.turn == i {
                    var args = EJSON.parse(p.argumentsJSON).mapStrings { mask.unmask($0) }
                    if case .object(var o) = args { o["_risk"] = nil; args = .object(o) }
                    let step = takeStep(p.name)
                    // Ran = the executor was called (done or failed); skipped, cancelled and refused steps did not run.
                    let ran = step.map { [.done, .failed].contains($0.status) } ?? false
                    if ran { _ = takeRun(p.name) }
                    result.calls.append(CallRecord(
                        turn: i, name: p.name, args: args, source: "model", executed: ran, risk: step.map { "\($0.risk)" },
                        status: step?.status.rawValue, confirmedBy: step?.confirmedBy?.rawValue))
                }
            } else {
                for r in ran {
                    let step = takeStep(r.name)
                    result.calls.append(CallRecord(
                        turn: i, name: r.name, args: r.args, source: "rule", executed: true, risk: step.map { "\($0.risk)" },
                        status: step?.status.rawValue, confirmedBy: step?.confirmedBy?.rawValue))
                }
            }
        }
        result.confirmations = trace.confirmations
        let calls = await recorder.calls
        result.llmCalls = calls.count
        result.firstCallInputTokens = calls.first(where: { $0.status == "ok" })?.inputTokens
        let chat = calls.filter { $0.status == "ok" && $0.job == Job.chat.rawValue }
        if !chat.isEmpty {
            result.chatInputTokens = chat.compactMap(\.inputTokens)
            result.chatCostINR = chat.compactMap(\.costINR)
            result.chatTTFTMs = chat.compactMap(\.ttftMs)
        }
        result.costINR = calls.compactMap(\.costINR).reduce(0, +)
        result.models = Array(Set(calls.filter { $0.status == "ok" }.map(\.model))).sorted()
        if let last = result.turns.last {
            result.ms = last.ms
            result.firstSpeechMs = last.firstSpeechMs
        }
        if calls.contains(where: { $0.status != "ok" }) {
            result.warnings.append("LLM call statuses: " + calls.map(\.status).joined(separator: ","))
        }
        if result.turns.contains(where: { $0.notes.contains { $0.hasPrefix("error") } }) && calls.allSatisfy({ $0.status != "ok" }) {
            result.infraError = result.turns.flatMap(\.notes).first { $0.hasPrefix("error") }
        }
        result.failures = Assertions.check(c, result, registry: registry)
        if let budget = c.budget.costINR, result.costINR > budget {
            result.warnings.append(String(format: "cost ₹%.3f over budget ₹%.3f", result.costINR, budget))
        }
        if let budget = c.budget.latencyMs, result.ms > budget {
            result.warnings.append("latency \(result.ms) ms over budget \(budget) ms")
        }
        result.passed = result.failures.isEmpty
        return result
    }
}
