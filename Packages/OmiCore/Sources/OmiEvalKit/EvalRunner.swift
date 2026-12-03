import Foundation
import OmiAgent
import OmiFoundation
import OmiLLM
import OmiPrivacy
import OmiResolve
import OmiSecrets
import OmiTools
import Synchronization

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

/// A background task a case started (the worker really runs over the dry-run tools).
public struct TaskRecord: Codable, Sendable {
    public var turn: Int
    public var goal: String
    public var status: String
    public var result: String?
    /// The panel text of a finished task (details the spoken line points to).
    public var detail: String?
    public var ms: Int
}

/// Worker runtimes made for a case, so their calls can be unmasked afterwards.
final class WorkerBox: Sendable {
    private let list = Synchronization.Mutex<[AgentRuntime]>([])
    func add(_ r: AgentRuntime) { list.withLock { $0.append(r) } }
    var all: [AgentRuntime] { list.withLock { $0 } }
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
    /// Background tasks started during the case, with what they answered.
    public var tasks: [TaskRecord]?
}

// MARK: - Runner

/// `classic`: the case's page fields go straight into the context, every tool is visible.
/// `real`: what the shipped app does. Context is only what the app captures (front app, window title, selection) plus
/// "What's open" built from the world's tabs, events and what plays; Labs tools are hidden as shipped; each turn goes
/// through `prepareTurn` + `commitTurn` like a spoken turn.
public enum EvalMode: String, Sendable, Codable {
    case classic, real
}

public struct EvalRunner: Sendable {
    public let env: EvalEnvironment
    public let mode: EvalMode

    public init(env: EvalEnvironment, mode: EvalMode = .classic, plan: Entitlements.Plan = .admin) {
        self.env = env
        self.mode = mode
        // Labs switches are global: real mode hides them as a fresh install does.
        LabsTools.apply(enabled: mode == .real ? [] : Set(LabsTools.groups.keys))
        // `--plan free`: the tools a Free account can't use are locked, as in the app.
        LabsTools.apply(entitlements: Entitlements.everything.preview(as: plan))
    }

    /// The Labs switch (Settings name) that hides a tool this case expects, in real mode.
    static func labsOff(_ c: EvalCase) -> String? {
        let names = (c.expect.tools + c.expect.toolsAny + c.expect.executed).map(\.name)
        guard !names.isEmpty else { return nil }
        return names.lazy.compactMap { LabsTools.offSwitch(for: $0) }.first
    }

    static func checkLabsOff(_ c: EvalCase, _ r: CaseResult, switchName: String, registry: ToolRegistry) -> [String] {
        var f: [String] = []
        let acted = r.calls.filter { call in
            call.executed && (registry.anyDefinition(call.name)?.sideEffects ?? false) && call.name != "report_unsupported"
        }
        if !acted.isEmpty { f.append("Labs off (\(switchName)): acted anyway: " + acted.map(\.name).joined(separator: ", ")) }
        let reply = (r.turns.last?.spoken ?? "") + " " + (r.turns.last?.display ?? "")
        if !reply.localizedCaseInsensitiveContains("labs") && !reply.localizedCaseInsensitiveContains(switchName) {
            f.append("Labs off (\(switchName)): reply doesn't say how to turn it on: \"\(r.turns.last?.spoken ?? "")\"")
        }
        return f
    }

    /// The live context the shipped app would capture for this turn.
    static func realLive(_ ctx: EvalCase.ContextSpec, world: EvalWorld) -> LiveContext {
        let front = ctx.app ?? (ctx.pageTitle != nil ? "Google Chrome" : nil)
        let chromeFront = front == "Google Chrome"
        var tabs: [WorldSnapshot.Tab] = world.tabs.compactMap { p in
            WorldSnapshot.site(p.url).map { WorldSnapshot.Tab(title: p.title, site: $0, active: false, audible: false) }
        }
        let visibleTitle = ctx.pageTitle ?? (chromeFront ? world.page?.title : nil)
        let visibleURL = ctx.pageURL ?? (chromeFront ? world.page?.url : nil)
        if let t = visibleTitle, let u = visibleURL, let site = WorldSnapshot.site(u) {
            tabs.removeAll { $0.title == t }
            tabs.insert(WorldSnapshot.Tab(title: t, site: site, active: true, audible: false), at: 0)
        }
        let apps = Array(Set([front, tabs.isEmpty ? nil : "Google Chrome"].compactMap { $0 })).sorted()
        let snap = WorldSnapshot(
            tabs: tabs, tabCount: tabs.count, chromeKnown: !tabs.isEmpty || chromeFront,
            events: world.events.map { WorldSnapshot.Event(title: $0.title, start: $0.start, end: $0.end) }, runningApps: apps)
        var full = snap.lines(now: world.now)
        var brief = snap.lines(compact: true, now: world.now)
        if let playing = ctx.nowPlaying ?? world.nowPlaying {
            full.insert("Spotify: \(playing)", at: 0)
            brief.insert("Spotify: \(playing)", at: 0)
        }
        let window = ctx.window ?? (chromeFront ? visibleTitle.map { "\($0) - Google Chrome" } : nil)
        return LiveContext(frontmostApp: front, windowTitle: window, selection: ctx.selection, world: full, worldBrief: brief)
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
        var services = ToolServices(
            apps: { appResolver }, projects: { projects }, gmail: { mail }, calendar: { cal }, shell: FakeShell(world: world),
            claudeCode: FakeClaudeCode(world: world), memory: nil, recall: nil, secrets: nil, whatsapp: { wa }, chrome: nil,
            timeline: nil, lexicon: env.lexicon, meetings: nil, localCalendar: nil, coding: FakeCodingHandoff())
        // Background tasks: a real worker runtime (the thinking model, long budgets) over the same dry-run tools,
        // traced separately so its calls are graded too.
        let background = BackgroundTasks()
        let workerServices = services
        services.backgroundTasks = background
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
        let workerTrace = CaseTrace()
        let workerLLM = LLMClient(
            providers: env.providers.map { CapturingProvider(base: $0, trace: workerTrace) }, router: Router(table: env.routing, clock: clock),
            ledger: ledger, recorder: recorder, clock: clock)
        let workerDeps = AgentDependencies(
            llm: workerLLM, prompts: env.prompts, confirmations: ScriptedConfirmations(script: c.confirm, trace: trace),
            tools: DryRunTools.wrap(.standard(), world: world, trace: workerTrace), services: workerServices, rules: nil, stores: nil,
            coreNotebook: { notebook }, clock: clock)
        var workerConfig = config.backgroundWorker()
        workerConfig.maxTaskDuration = .seconds(240)
        let workers = WorkerBox()
        await background.setFactory { [workerConfig] in
            let r = AgentRuntime(configuration: workerConfig, dependencies: workerDeps)
            workers.add(r)
            return r
        }
        var tasks: [String: TaskRecord] = [:]
        var taskOrder: [String] = []

        var stepsByTurn: [[AgentStep]] = []
        var outcomes: [TurnOutcome] = []
        for (i, turn) in c.turns.enumerated() {
            trace.turn = i
            workerTrace.turn = i
            let live = mode == .real ? Self.realLive(turn.context, world: world) : LiveContext(
                frontmostApp: turn.context.app ?? (turn.context.pageTitle != nil ? "Google Chrome" : nil), windowTitle: turn.context.window,
                selection: turn.context.selection, pageTitle: turn.context.pageTitle, pageURL: turn.context.pageURL,
                nowPlaying: turn.context.nowPlaying)
            let started = Date()
            var first: Date?
            var steps: [AgentStep] = []
            var notes: [String] = []
            var outcome = TurnOutcome(status: .failed)
            let events: AsyncStream<AgentEvent>
            if mode == .real {
                _ = await runtime.prepareTurn(text: turn.say, live: live)
                events = await runtime.commitTurn(text: turn.say, source: .voice, live: live)
            } else {
                events = await runtime.handle(AgentInput(turn.say, source: .voice, live: live))
            }
            for await e in events {
                switch e {
                case .spokenDelta(let s): if first == nil, !s.trimmingCharacters(in: .whitespaces).isEmpty { first = Date() }
                case .stepFinished(let s): steps.append(s)
                case .askUser(let q, let options): notes.append("ask_user: \(q) \(options)")
                case .unsupported(let feature, let closest, _): notes.append("unsupported: \(feature) / \(closest ?? "-")")
                case .premiumLocked(let feature): notes.append("premium_locked: \(feature)")
                case .error(let code, let message): notes.append("error \(code): \(env.redact(message))")
                case .done(let o): outcome = o
                default: break
                }
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            let firstMs = first.map { Int($0.timeIntervalSince(started) * 1000) }
            // Let background work finish before the next turn (and before grading).
            let deadline = Date().addingTimeInterval(260)
            while Date() < deadline, !(await background.running.isEmpty) { try? await Task.sleep(for: .milliseconds(250)) }
            for info in await background.recent {
                if tasks[info.id] == nil { taskOrder.append(info.id) }
                let ms = tasks[info.id]?.ms ?? Int(Date().timeIntervalSince(info.started) * 1000)
                tasks[info.id] = TaskRecord(
                    turn: tasks[info.id]?.turn ?? i, goal: info.goal, status: info.status.rawValue, result: info.result,
                    detail: info.status == .done ? info.progress : nil, ms: ms)
            }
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
        // Worker calls: what ran (unmasked arguments from the tool layer), then what was proposed and didn't run.
        var workerRan = workerTrace.executed
        let workerMasks = await withTaskGroup(of: MaskSession.self) { g in
            for w in workers.all { g.addTask { await w.maskSession } }
            var out: [MaskSession] = []
            for await m in g { out.append(m) }
            return out
        }
        for p in workerTrace.proposed {
            if let idx = workerRan.firstIndex(where: { $0.name == p.name && $0.turn == p.turn }) {
                let e = workerRan.remove(at: idx)
                result.calls.append(CallRecord(turn: p.turn, name: p.name, args: e.args, source: "worker", executed: true))
            } else {
                var args = EJSON.parse(p.argumentsJSON).mapStrings { s in workerMasks.reduce(s) { $1.unmask($0) } }
                if case .object(var o) = args { o["_risk"] = nil; args = .object(o) }
                result.calls.append(CallRecord(turn: p.turn, name: p.name, args: args, source: "worker", executed: false))
            }
        }
        if !taskOrder.isEmpty { result.tasks = taskOrder.compactMap { tasks[$0] } }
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
        if mode == .real, !result.failures.isEmpty, let off = Self.labsOff(c) {
            // As shipped this needs a Labs switch: saying which one (and not acting another way) also passes.
            result.failures = Self.checkLabsOff(c, result, switchName: off, registry: registry)
        }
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
