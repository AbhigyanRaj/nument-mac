import Foundation
import OmiFoundation
import OmiLLM
import OmiMemory
import OmiPrivacy
import OmiStore

/// Limits and behaviour switches (Step 13.5 / 13.10 / 14.9).
public struct AgentConfiguration: Sendable {
    public var ownerName: String
    /// LLM rounds per task.
    public var maxSteps: Int = 15
    /// Spend per task (₹).
    public var maxCostINR: Double = 5
    /// "On it." after this long.
    public var longTaskNotice: Duration = .seconds(5)
    /// Interactive budget; afterwards the task continues in the background.
    public var interactiveBudget: Duration = .seconds(60)
    /// Hard ceiling for one task.
    public var maxTaskDuration: Duration = .seconds(600)
    /// Outer deadline around `ConfirmationHandler.confirm` (the UI's voice window is 6 s; keys get longer).
    public var confirmationTimeout: Duration = .seconds(15)
    /// Recall must not delay the first token (Step 14.5); late recall is skipped for the turn.
    public var recallBudget: Duration = .milliseconds(80)
    public var maxOutputTokens: Int = 1_024
    /// Evals: side-effecting tools return a dry-run result.
    public var dryRun = false
    /// Text only; no nudges.
    public var quietMode = false
    /// Run NLTagger for unknown names when masking.
    public var useNameTagger = true
    /// Terms never masked (song titles, words that look like names). Product and app names are never people.
    public var doNotMask: Set<String> = [
        "Omi", "Voicely", "Claude", "Claude Code", "WhatsApp", "Gmail", "Chrome", "YouTube", "Spotify", "Slack", "Notion",
        "Figma", "Zoom", "Siri", "Alexa", "Swiggy", "Zomato", "Uber", "Ola", "GPay", "Paytm", "PhonePe", "Instagram",
    ]
    public var budgets = ContextBudgets()
    public var risk = RiskEngine()
    public var timeZone: TimeZone = TimeZone(identifier: "Asia/Kolkata") ?? .current
    /// Run memory extraction in `endSession()`.
    public var extractMemoryOnSessionEnd = true

    public init(ownerName: String) {
        self.ownerName = ownerName
    }
}

/// Database repositories the runtime records into (tasks/steps/undo, turns, sessions, feature requests).
public struct AgentStores: Sendable {
    public var sessions: SessionRepository
    public var turns: TurnRepository
    public var tasks: TaskRepository
    public var undo: UndoRepository
    public var featureRequests: FeatureRequestRepository

    public init(database: OmiDatabase, clock: any OmiClock = SystemClock()) {
        sessions = SessionRepository(database, clock: clock)
        turns = TurnRepository(database, clock: clock)
        tasks = TaskRepository(database, clock: clock)
        undo = UndoRepository(database, clock: clock)
        featureRequests = FeatureRequestRepository(database, clock: clock)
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

    public init(
        llm: LLMClient, prompts: PromptLibrary, confirmations: any ConfirmationHandler,
        tools: ToolRegistry = .standard(), services: ToolServices = ToolServices(), rules: RulesEngine? = nil,
        stores: AgentStores? = nil, knownEntities: @escaping @Sendable () async -> [KnownEntity] = { [] },
        coreNotebook: (@Sendable () async -> String)? = nil, extractor: MemoryExtractor? = nil,
        clock: any OmiClock = SystemClock()
    ) {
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
    public static func scrubDashes(_ text: String) -> String {
        guard text.contains("\u{2014}") || text.contains("\u{2013}") else { return text }
        return text.replacingOccurrences(of: " \u{2014} ", with: ", ").replacingOccurrences(of: "\u{2014}", with: ", ")
            .replacingOccurrences(of: " \u{2013} ", with: ", ").replacingOccurrences(of: "\u{2013}", with: "-")
    }
}

/// Short user-facing lines (Appendix K: plain, no apologies, say what's next).
enum AgentCopy {
    static func pick(_ lang: TurnLanguage, _ en: String, _ hi: String) -> String { lang == .english ? en : hi }

    static func cancelled(_ l: TurnLanguage) -> String { pick(l, "Okay, cancelled.", "Theek hai, cancel kar diya.") }
    static func timedOut(_ l: TurnLanguage) -> String {
        pick(l, "No answer, so I didn't do it.", "Jawab nahi mila, toh nahi kiya.")
    }
    static func strongAuth(_ l: TurnLanguage) -> String {
        pick(l, "That one needs Touch ID, so I didn't do it.", "Iske liye Touch ID chahiye, toh nahi kiya.")
    }
    static func loop(_ l: TurnLanguage) -> String {
        pick(l, "I'm going in circles. Want me to try another way?", "Baat ghoom ke wahin aa rahi hai. Kuch aur try karein?")
    }
    static func stepLimit(_ l: TurnLanguage) -> String {
        pick(l, "This is taking too many steps, so I paused. Keep going?", "Bahut steps ho gaye, isliye roka hai. Aage badhein?")
    }
    static func costLimit(_ l: TurnLanguage) -> String {
        pick(l, "This is getting expensive, so I paused. Keep going?", "Yeh mehenga ho raha hai, isliye roka hai. Aage badhein?")
    }
    static func timeLimit(_ l: TurnLanguage) -> String {
        pick(l, "This took too long, so I stopped. Try again?", "Bahut time lag gaya, isliye roka. Phir se try karein?")
    }
    static func nothingToUndo(_ l: TurnLanguage) -> String { pick(l, "Nothing to undo.", "Undo karne ko kuch nahi hai.") }
    static func undoFailed(_ l: TurnLanguage) -> String {
        pick(l, "I couldn't undo that one.", "Woh undo nahi ho paaya.")
    }
    /// Fallback when the model gives no `message`: "I can't do that yet. I can add a reminder instead."
    static func unsupported(feature: String, closest: String?, _ l: TurnLanguage) -> String {
        let c = closest.map(cleanClosest).flatMap { $0.isEmpty ? nil : $0 }
        switch l {
        case .english: return "I can't do that yet." + (c.map { " I can \($0) instead." } ?? "")
        case .hinglish, .hindi: return "Yeh abhi nahi ho paayega." + (c.map { " Uski jagah: \($0)." } ?? "")
        }
    }

    /// "I can open the Clock app instead." → "open the Clock app".
    static func cleanClosest(_ s: String) -> String {
        var t = s.trimmingCharacters(in: CharacterSet(charactersIn: " .!"))
        for prefix in ["I can ", "I could ", "i can ", "i could ", "Main ", "Mai "] where t.hasPrefix(prefix) {
            t = String(t.dropFirst(prefix.count))
        }
        for suffix in [" instead", " Instead"] where t.hasSuffix(suffix) { t = String(t.dropLast(suffix.count)) }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: " .,"))
    }
    static func nudge(_ text: String, _ l: TurnLanguage) -> String {
        let t = text.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return pick(l, "By the way, still open: \(t).", "Waise, yeh abhi baaki hai: \(t).")
    }
    static func defaultPrompt(_ l: TurnLanguage) -> String { pick(l, "Go ahead with this?", "Kar doon?") }
}
