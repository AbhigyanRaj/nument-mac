import Foundation
import OmiFoundation
import OmiLLM
import OmiMemory
import OmiPrivacy
import OmiStore

/// Limits and behaviour switches (Step 13.5 / 13.10 / 14.9).
public struct AgentConfiguration: Sendable {
    public var ownerName: String
    /// Omi speaks English only (1.2): replies, fixed lines and rule answers are English whatever the owner spoke.
    public var replyInEnglish = true
    /// Simple verified actions end the turn with their own result line (no second model round).
    public var oneRoundActions = true
    /// The agent prompt lists every tool's signature so the model needs no tools.load round.
    public var toolIndex = true
    /// Learn locally: feedback on tasks, workflows from multi-step runs that worked, shown for similar requests.
    public var learning = true
    /// A tool still running after this long gets a short spoken "On it." (zero turns it off).
    public var ackDelay: Duration = .milliseconds(1_200)   // most steps finish sooner: say nothing then
    /// LLM rounds per task.
    public var maxSteps: Int = 15
    /// Spend per task (₹).
    public var maxCostINR: Double = 5
    /// Model calls go ahead without the ledger's per-task approval (background workers; `maxCostINR` still stops them).
    public var costPreapproved = false
    /// "On it." after this long.
    public var longTaskNotice: Duration = .seconds(5)
    /// Interactive budget; afterwards the task continues in the background.
    public var interactiveBudget: Duration = .seconds(60)
    /// Hard ceiling for one task.
    public var maxTaskDuration: Duration = .seconds(600)
    /// Outer deadline around `ConfirmationHandler.confirm` (the UI's voice window is 6 s; keys get longer).
    public var confirmationTimeout: Duration = .seconds(30)
    /// Recall must not delay the first token (Step 14.5); late recall is skipped for the turn. Indexed lookups plus
    /// one on-device query embedding fit well inside this; 80 ms used to drop memories silently.
    public var recallBudget: Duration = .milliseconds(250)
    public var maxOutputTokens: Int = 1_024
    /// Evals: side-effecting tools return a dry-run result.
    public var dryRun = false
    /// Where Replay keeps its recipes; nil turns Replay off (tests, evals).
    public var replayURL: URL?
    /// Where Fastest Way keeps per-request method stats and weekly lessons; nil turns it off (tests, evals).
    public var fastestWayURL: URL?
    /// Text only; no nudges.
    public var quietMode = false
    /// The runtime is itself a background task: it must do the work, never start another background task.
    public var isBackgroundWorker = false
    /// Run NLTagger for unknown names when masking.
    public var useNameTagger = true
    /// Terms never masked (song titles, words that look like names). Product and app names are never people.
    public var doNotMask: Set<String> = [
        "Omi", "Voicely", "Claude", "Claude Code", "WhatsApp", "Gmail", "Chrome", "YouTube", "Spotify", "Slack", "Notion",
        "Figma", "Zoom", "Siri", "Alexa", "Swiggy", "Zomato", "Uber", "Ola", "GPay", "Paytm", "PhonePe", "Instagram",
    ]
    public var budgets = ContextBudgets()
    /// Chat turns (C1): compact prompt (`system-chat.md`), three tools, smaller context budgets.
    public var slimChat = true
    public var chatBudgets = ContextBudgets.chat
    /// `prepareTurn` may start chat requests before the owner finishes (C2).
    public var speculativeChat = true
    /// Also start action turns early (tool calls stay buffered until the turn is committed with the same words).
    public var speculativeAgent = true
    /// An uncommitted speculative request is dropped after this long.
    public var speculationLifetime: Duration = .seconds(15)
    public var risk = RiskEngine()
    public var timeZone: TimeZone = TimeZone(identifier: "Asia/Kolkata") ?? .current
    /// Run memory extraction in `endSession()`.
    public var extractMemoryOnSessionEnd = true

    /// The model job for action turns (`hard` for background workers).
    public var agentJob: Job = .agent

    public init(ownerName: String) {
        self.ownerName = ownerName
    }

    /// A background worker's settings: the thinking model, long budgets, no chat lane, no shortcuts that end a turn
    /// after one action, nothing spoken mid-task.
    public func backgroundWorker() -> AgentConfiguration {
        var c = self
        c.agentJob = .hard
        c.maxSteps = 150
        c.maxCostINR = 10
        // The ledger's per-task cap (₹5) would stop a worker halfway: its own ₹10 budget is the limit.
        c.costPreapproved = true
        // Long jobs: up to 30 minutes of work (the ₹ budget still ends a runaway task first).
        c.maxTaskDuration = .seconds(1_800)
        c.interactiveBudget = .seconds(1_800)
        c.longTaskNotice = .seconds(1_800)
        c.ackDelay = .zero
        c.oneRoundActions = false
        c.replayURL = nil       // one writer per file: the foreground runtime owns Replay and Fastest Way
        c.fastestWayURL = nil
        c.slimChat = false
        c.speculativeChat = false
        c.speculativeAgent = false
        c.quietMode = true
        c.isBackgroundWorker = true
        c.extractMemoryOnSessionEnd = false
        return c
    }
}

/// Database repositories the runtime records into (tasks/steps/undo, turns, sessions, feature requests).
public struct AgentStores: Sendable {
    public var sessions: SessionRepository
    public var turns: TurnRepository
    public var tasks: TaskRepository
    public var undo: UndoRepository
    public var featureRequests: FeatureRequestRepository
    public var learning: LearningRepository

    public init(database: OmiDatabase, clock: any OmiClock = SystemClock()) {
        sessions = SessionRepository(database, clock: clock)
        turns = TurnRepository(database, clock: clock)
        tasks = TaskRepository(database, clock: clock)
        undo = UndoRepository(database, clock: clock)
        featureRequests = FeatureRequestRepository(database, clock: clock)
        learning = LearningRepository(database, clock: clock)
    }
}

/// Everything the runtime talks to. Only `llm`, `prompts` and `confirmations` are required.
public struct AgentDependencies: Sendable {
    public var llm: LLMClient
    public var prompts: PromptLibrary
    public var confirmations: any ConfirmationHandler
    public var tools: ToolRegistry
    public var services: ToolServices
    public var rules: RulesEngine?
    public var stores: AgentStores?
    /// Contacts and other known entities for masking (from the resolver's index).
    public var knownEntities: @Sendable () async -> [KnownEntity]
    /// Core notebook text; nil → computed from `services.memory`.
    public var coreNotebook: (@Sendable () async -> String)?
    /// Session-end extraction; nil → built from `llm` + `services.memory` when memory is available.
    public var extractor: MemoryExtractor?
    public var clock: any OmiClock
    /// Packs that appear at runtime (MCP connectors). Loaded lazily per turn.
    public var connectors: (any DynamicToolProvider)?

    public init(
        llm: LLMClient, prompts: PromptLibrary, confirmations: any ConfirmationHandler,
        tools: ToolRegistry = .standard(), services: ToolServices = ToolServices(), rules: RulesEngine? = nil,
        stores: AgentStores? = nil, knownEntities: @escaping @Sendable () async -> [KnownEntity] = { [] },
        coreNotebook: (@Sendable () async -> String)? = nil, extractor: MemoryExtractor? = nil,
        clock: any OmiClock = SystemClock(), connectors: (any DynamicToolProvider)? = nil
    ) {
        self.connectors = connectors
        self.llm = llm
        self.prompts = prompts
        self.confirmations = confirmations
        self.tools = tools
        self.services = services
        self.rules = rules
        self.stores = stores
        self.knownEntities = knownEntities
        self.coreNotebook = coreNotebook
        self.extractor = extractor
        self.clock = clock
    }
}

/// House style for everything Omi says or shows.
public enum ReplyStyle {
    /// No em or en dashes in user-facing text (system.md): "1:30–2:30" → "1:30-2:30", "fast — cheap" → "fast, cheap".
    /// Devanagari digits become Western digits ("६४" → "64"): the panel, the evals and the Hindi TTS expect them.
    public static func scrubDashes(_ text: String) -> String {
        let text = westernDigits(text)
        guard text.contains("\u{2014}") || text.contains("\u{2013}") else { return text }
        return text.replacingOccurrences(of: " \u{2014} ", with: ", ").replacingOccurrences(of: "\u{2014}", with: ", ")
            .replacingOccurrences(of: " \u{2013} ", with: ", ").replacingOccurrences(of: "\u{2013}", with: "-")
    }

    /// "४५०० का १८" → "4500 का 18".
    public static func westernDigits(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { (0x0966...0x096F).contains($0.value) }) else { return text }
        var out = String.UnicodeScalarView()
        for s in text.unicodeScalars {
            if (0x0966...0x096F).contains(s.value), let d = Unicode.Scalar(s.value - 0x0966 + 0x30) { out.append(d) } else { out.append(s) }
        }
        return String(out)
    }
}

/// Short user-facing lines (Appendix K: plain, no apologies, say what's next). Hindi and Hinglish turns get Hindi in Devanagari.
enum AgentCopy {
    /// Spoken when a Premium feature is asked for on the Free plan; the panel shows the plan card.
    static func premiumLocked(_ l: TurnLanguage) -> String {
        pick(l, "That's part of Nument Premium. I've put the details on your screen.",
             "यह Nument Premium का हिस्सा है। डिटेल्स मैंने स्क्रीन पर दिखा दी हैं।")
    }

    static func pick(_ lang: TurnLanguage, _ en: String, _ hi: String) -> String { lang == .english ? en : hi }

    static func onIt(_ l: TurnLanguage) -> String { pick(l, "On it.", "अभी करता हूँ।") }
    static func cancelled(_ l: TurnLanguage) -> String { pick(l, "Okay, cancelled.", "ठीक है, कैंसल कर दिया।") }
    static func timedOut(_ l: TurnLanguage) -> String {
        pick(l, "No answer, so I didn't do it.", "जवाब नहीं मिला, तो नहीं किया।")
    }
    static func strongAuth(_ l: TurnLanguage) -> String {
        pick(l, "That one needs Touch ID, so I didn't do it.", "इसके लिए Touch ID चाहिए, तो नहीं किया।")
    }
    static func loop(_ l: TurnLanguage) -> String {
        pick(l, "I'm going in circles. Want me to try another way?", "बात घूमकर वहीं आ रही है। कोई और तरीका आज़माएँ?")
    }
    static func stepLimit(_ l: TurnLanguage) -> String {
        pick(l, "This is taking too many steps, so I paused. Keep going?", "बहुत स्टेप हो गए, इसलिए रोका है। आगे बढ़ें?")
    }
    static func costLimit(_ l: TurnLanguage) -> String {
        pick(l, "This is getting expensive, so I paused. Keep going?", "यह महँगा हो रहा है, इसलिए रोका है। आगे बढ़ें?")
    }
    static func timeLimit(_ l: TurnLanguage) -> String {
        pick(l, "This took too long, so I stopped. Try again?", "बहुत समय लग गया, इसलिए रोका। फिर से कोशिश करें?")
    }
    static func nothingToUndo(_ l: TurnLanguage) -> String { pick(l, "Nothing to undo.", "वापस करने को कुछ नहीं है।") }
    static func undoFailed(_ l: TurnLanguage) -> String {
        pick(l, "I couldn't undo that one.", "वह वापस नहीं हो पाया।")
    }
    /// Fallback when the model gives no `message`: "I can't do that yet. I can add a reminder instead."
    static func unsupported(feature: String, closest: String?, _ l: TurnLanguage) -> String {
        let c = closest.map(cleanClosest).flatMap { $0.isEmpty ? nil : $0 }
        switch l {
        case .english: return "I can't do that yet." + (c.map { " I can \($0) instead." } ?? "")
        case .hinglish, .hindi: return "यह अभी नहीं हो पाएगा।" + (c.map { " इसकी जगह: \($0)।" } ?? "")
        }
    }

    /// "I can open the Clock app instead." → "open the Clock app".
    static func cleanClosest(_ s: String) -> String {
        var t = s.trimmingCharacters(in: CharacterSet(charactersIn: " .!"))
        for prefix in ["I can ", "I could ", "i can ", "i could ", "Main ", "Mai ", "मैं "] where t.hasPrefix(prefix) {
            t = String(t.dropFirst(prefix.count))
        }
        for suffix in [" instead", " Instead"] where t.hasSuffix(suffix) { t = String(t.dropLast(suffix.count)) }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: " .,"))
    }
    static func nudge(_ text: String, _ l: TurnLanguage) -> String {
        let t = text.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return pick(l, "By the way, still open: \(t).", "वैसे, यह अभी बाकी है: \(t)।")
    }
    static func defaultPrompt(_ l: TurnLanguage) -> String { pick(l, "Go ahead with this?", "कर दूँ?") }
}
