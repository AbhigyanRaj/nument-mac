import Foundation
import OmiAccount
import OmiAgent
import OmiBridge
import OmiFoundation
import OmiLLM
import OmiMemory
import OmiResolve
import OmiSecrets
import OmiStore
import OmiTools

/// Builds the AgentRuntime from the app's services (implementation.md Step 13 wiring).
///
/// AI is managed by Nument: the OpenAI and Gemini providers point at the Nument proxy
/// (`api.nument.in/v1/ai/openai`, `/v1/ai/gemini`) with the device access token as the key. Debug builds can talk to the
/// developer's gateway from `.env.local` instead with `OMI_DEV_DIRECT_GATEWAY=1`.
@MainActor
enum Brain {
    static let openAIBaseKey = "provider.openai.baseURL"
    static let geminiBaseKey = "provider.gemini.baseURL"

    /// Debug builds only: use the developer gateway from `.env.local` (no Nument account needed).
    nonisolated static let devDirect: Bool = {
        #if DEBUG
        return ProcessInfo.processInfo.environment["OMI_DEV_DIRECT_GATEWAY"] == "1"
        #else
        return false
        #endif
    }()

    /// Dev direct mode: import the gateway once from the repo's `.env.local` (never in release builds).
    static func seedDevGatewayIfNeeded(secrets: any SecretStore) {
        guard devDirect else { return }
        let defaults: UserDefaults? = OmiIdentifiers.defaults
        let haveKey = ((try? secrets.get(SecretKey.providerAPIKey("openai"))) ?? nil) != nil
        guard !haveKey || defaults?.string(forKey: openAIBaseKey) == nil else { return }
        guard let file = DotEnv.find(from: Bundle.main.bundleURL), let env = try? DotEnv.load(file), env["OMI_OPENAI_BASE"] != nil else {
            Log.app.notice("dev direct gateway: no .env.local with OMI_OPENAI_BASE")
            return
        }
        if let key = env["OMI_GATEWAY_KEY"] {
            try? secrets.set(SecretKey.providerAPIKey("openai"), key)
            try? secrets.set(SecretKey.providerAPIKey("gemini"), key)
        }
        if let o = env["OMI_OPENAI_BASE"] { defaults?.set(o, forKey: openAIBaseKey) }
        if let g = env["OMI_GEMINI_BASE"] { defaults?.set(g, forKey: geminiBaseKey) }
        Log.app.info("dev direct gateway imported from .env.local")
    }

    /// The AI is usable: signed in to Nument (or the dev gateway is set up).
    static var isConfigured: Bool {
        devDirect ? OmiIdentifiers.defaults.string(forKey: openAIBaseKey) != nil : NumentAccount.store.accessToken != nil
    }

    /// Where the two providers live and how they authenticate.
    static func endpoints(secrets: any SecretStore) -> (openAI: ProviderEndpoint?, gemini: ProviderEndpoint?) {
        if devDirect {
            let d = OmiIdentifiers.defaults
            let o = d.string(forKey: openAIBaseKey).flatMap(URL.init(string:))
            let g = d.string(forKey: geminiBaseKey).flatMap(URL.init(string:))
            return (o.map { ProviderEndpoint(baseURL: $0, secrets: secrets, secretKey: SecretKey.providerAPIKey("openai")) },
                    g.map { ProviderEndpoint(baseURL: $0, secrets: secrets, secretKey: SecretKey.providerAPIKey("gemini")) })
        }
        let keys = managedKeys(NumentAccount.store)
        let config = NumentAccount.config
        return (ProviderEndpoint(baseURL: config.openAIBase, secrets: keys, secretKey: SecretKey.providerAPIKey("openai"), managed: true),
                ProviderEndpoint(baseURL: config.geminiBase, secrets: keys, secretKey: SecretKey.providerAPIKey("gemini"), managed: true))
    }

    /// `web.search`: the Nument server searches (free sources first, then Google; cached), with this device's token.
    nonisolated static let webSearch: @Sendable (String, String?) async throws -> String = { query, kind in
        guard let token = NumentAccount.store.accessToken else { throw NumentAPIError.decoding }
        let api = NumentAPI(config: NumentAccount.config)
        let r = try await api.search(token: token, query: query, kind: kind == "auto" ? nil : kind)
        var lines: [String] = []
        if let a = r.answer, !a.isEmpty { lines.append("Answer: " + a) }
        for (i, row) in r.results.enumerated() {
            let host = URL(string: row.url)?.host?.replacingOccurrences(of: "www.", with: "") ?? ""
            lines.append("\(i + 1). \(row.title) (\(host)): \(row.snippet)")
        }
        // A spend change: refresh Settings' usage.
        await MainActor.run { NotificationCenter.default.post(name: .numentSpent, object: nil) }
        return lines.isEmpty ? "No results." : lines.joined(separator: "\n")
    }

    /// The device token as the providers' key (read per request, so a new sign-in works without a rebuild).
    nonisolated static func managedKeys(_ store: AccountStore) -> ManagedKeyStore {
        ManagedKeyStore { store.accessToken }
    }

    static func makeLLM(secrets: any SecretStore, database: OmiDatabase) throws -> LLMClient {
        let res = Bundle.main.resourceURL ?? URL(fileURLWithPath: ".")
        var providers: [any LLMProvider] = []
        let transport = URLSessionTransport()
        let ep = endpoints(secrets: secrets)
        if let o = ep.openAI { providers.append(OpenAIResponsesProvider(endpoint: o, transport: transport)) }
        if let g = ep.gemini { providers.append(GeminiProvider(endpoint: g, transport: transport)) }
        let table = try RoutingTable.load(from: res.appendingPathComponent("models-llm.json"))
        let prices = try? PriceTable.load(from: res.appendingPathComponent("prices.json"))
        let ledger = prices.map { CostLedger(prices: $0) }
        return LLMClient(providers: providers, router: Router(table: table), ledger: ledger,
                         recorder: StoreLLMCallRecorder(repo: LLMCallRepository(database)))
    }

    static func makeRuntime(env: AppEnvironment, ownerName: String, assistantName: String = "Omi", confirmations: any ConfirmationHandler,
                            bridge: BridgeServer?, meetings: MeetingStore? = nil, google: GoogleAccounts? = nil) throws -> AgentRuntime {
        seedDevGatewayIfNeeded(secrets: env.secrets)
        let res = Bundle.main.resourceURL ?? URL(fileURLWithPath: ".")
        let llm = try makeLLM(secrets: env.secrets, database: env.database)
        let apps = AppTools.installedApps().map { AppCandidate(id: $0.bundleID, name: $0.name) }
        let appResolver = AppResolver(apps: apps)
        let rulesData = try Data(contentsOf: res.appendingPathComponent("rules.yaml"))
        let rules = try RulesEngine(data: rulesData, appLookup: RulesEngine.appLookup(appResolver))
        // On-device embeddings (Apple NaturalLanguage) when available; plain full-text recall otherwise.
        let recall = env.memoryIndexer.map { Recall(store: env.memory, indexer: $0) }
            ?? Recall(store: env.memory, embedder: nil, factIndex: VectorIndex())
        let lexicon = (try? Data(contentsOf: res.appendingPathComponent("Lexicons/relationships.json"))).flatMap { try? RelationshipLexicon(data: $0) }
        let whatsapp = AppWhatsApp(vision: WhatsAppVisionReader(llm: llm))
        var gmail: (@Sendable () async -> (any MailService)?)?
        var calendar: (@Sendable () async -> (any CalendarService)?)?
        if let google {
            gmail = { @Sendable in await MainActor.run { google.mail() } }
            calendar = { @Sendable in await MainActor.run { google.calendar() } }
        }
        var services = ToolServices(apps: { appResolver }, gmail: gmail, calendar: calendar,
                                    memory: env.memory, recall: recall, secrets: env.secrets,
                                    whatsapp: { whatsapp }, chrome: bridge.map(ChromeTools.init(bridge:)),
                                    timeline: env.timeline, lexicon: lexicon, meetings: meetings,
                                    watchers: ProactiveStore(env.database),
                                    computer: ComputerSetup.makeAgent(llm: llm, secrets: env.secrets, bridge: bridge))
        services.meetingQA = meetings.map { MeetingQA(store: $0, llm: llm) }
        services.webSearch = Brain.webSearch
        let background = BackgroundTasks()
        services.backgroundTasks = background
        let deps = AgentDependencies(
            llm: llm, prompts: try PromptLibrary(resources: res, assistantName: assistantName),
            confirmations: confirmations, services: services, rules: rules,
            stores: AgentStores(database: env.database),
            // People learned from conversations are recognised by name (masked, linked to their facts).
            knownEntities: { [memory = env.memory] in
                // An app name is never a person, even if memory once saved it as one ("Calculator").
                ((try? await memory.knownPeople()) ?? []).filter { e in !e.names.contains { Brain.installedAppNames.contains($0.lowercased()) } }
            },
            connectors: MCPConnectorTools(manager: env.connectors))
        // Never "there": memory extraction writes facts about the owner by this name ("there lives in Pune").
        var config = AgentConfiguration(ownerName: ownerName.isEmpty ? "the owner" : ownerName)
        config.replayURL = AppPaths.standard.root.appendingPathComponent("replay.json")
        config.fastestWayURL = AppPaths.standard.root.appendingPathComponent("fastest-way.json")
        config.doNotMask.formUnion(["Omi", "Voicely", "omi", "Nument", assistantName])   // the assistant is "me", never a hidden person
        // Background workers: same tools and confirmations, the thinking model, long budgets, no nested tasks.
        var workerDeps = deps
        workerDeps.services.backgroundTasks = nil
        workerDeps.rules = nil
        let workerConfig = config.backgroundWorker()
        let workerDependencies = workerDeps
        Task { await background.setFactory { AgentRuntime(configuration: workerConfig, dependencies: workerDependencies) } }
        // Teach once: skills recorded between "watch me" and "done" stay on this Mac (Application Support/taught-skills).
        Task { @MainActor in
            TeachSetup.install(book: SkillBook(folder: AppPaths.standard.root.appendingPathComponent("taught-skills", isDirectory: true)),
                               recorder: TeachRecorder())
        }
        return AgentRuntime(configuration: config, dependencies: deps)
    }
}

/// Writes every LLM call (timings, tokens, ₹) to `llm_call` for History and the Speed page.
extension Brain {
    /// Lower-cased names of the apps in /Applications, /System/Applications and their Utilities folders.
    nonisolated static let installedAppNames: Set<String> = {
        let dirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
                    NSHomeDirectory() + "/Applications"]
        var names: Set<String> = ["finder"]
        for d in dirs {
            for f in (try? FileManager.default.contentsOfDirectory(atPath: d)) ?? [] where f.hasSuffix(".app") {
                names.insert(String(f.dropLast(4)).lowercased())
            }
        }
        return names
    }()
}

struct StoreLLMCallRecorder: LLMCallRecorder {
    let repo: LLMCallRepository
    func record(_ c: LLMCallLog) async {
        try? await repo.insert(LLMCallRecord(id: c.id, taskID: c.taskID, provider: c.provider, model: c.model,
            job: c.job, inputTokens: c.inputTokens, cachedTokens: c.cachedTokens, outputTokens: c.outputTokens,
            ttftMs: c.ttftMs, totalMs: c.totalMs, costINR: c.costINR, status: c.status,
            maskedExcerpt: c.maskedExcerpt, createdAt: c.createdAt))
        // Settings shows today's spend from the server; nudge a refresh after anything that cost money.
        if (c.costINR ?? 0) > 0 { await MainActor.run { NotificationCenter.default.post(name: .numentSpent, object: nil) } }
    }
}

extension Notification.Name {
    /// An AI call through the Nument proxy finished (spend changed).
    static let numentSpent = Notification.Name("com.nument.spent")
}

/// WhatsAppService backed by the MainActor driver (one shared driver). `vision` adds the screenshot fallback for
/// owner-initiated chat list reads; background polls never use it.
final class AppWhatsApp: WhatsAppService, @unchecked Sendable {
    @MainActor private static let driver = WhatsAppDriver()
    init(vision: WhatsAppVisionReader? = nil) {
        guard let vision else { return }
        Task { @MainActor in Self.driver.vision = { pid in try await vision.read(pid: pid) } }
    }
    func chats() async throws -> [WhatsAppUI.ChatRow] { try await Task { @MainActor in try await Self.driver.chats() }.value }
    func chatList(front: Bool) async throws -> WhatsAppUI.ChatListRead {
        try await Task { @MainActor in try await Self.driver.chatList(front: front) }.value
    }
    func read(_ chat: String, limit: Int) async throws -> [WhatsAppUI.Message] {
        try await Task { @MainActor in try await Self.driver.readMessages(chat, limit: limit) }.value
    }
    func send(_ text: String, to chat: String) async throws -> ToolResult {
        try await Task { @MainActor in try await Self.driver.send(text, to: chat) }.value
    }
    func call(_ chat: String, video: Bool) async throws -> ToolResult {
        try await Task { @MainActor in try await Self.driver.call(chat, video: video) }.value
    }
}
