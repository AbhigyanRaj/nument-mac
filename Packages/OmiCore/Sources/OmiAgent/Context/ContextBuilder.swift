import Foundation
import OmiLLM
import OmiMemory
import OmiPrivacy

/// What's on screen at activation (Step 22.1), passed in by the app.
public struct LiveContext: Sendable, Equatable {
    public var frontmostApp: String?
    public var windowTitle: String?
    /// Selected text or focused field contents.
    public var selection: String?
    /// The selection was written by someone else (a chat, an email, a web page) → untrusted-wrapped.
    public var selectionIsUntrusted: Bool
    public var pageTitle: String?
    public var pageURL: String?
    public var nowPlaying: String?
    /// "owner", "uncertain", "keyboard".
    public var voiceID: String?
    /// Extra lines (battery, network) when relevant.
    public var extra: [String]
    /// What's open: Chrome tabs, what plays, next event, running apps (`WorldSnapshot.lines`). Titles are third-party
    /// text, so the block is wrapped as untrusted.
    public var world: [String]
    /// The chat-lane cut of `world` (what plays, the visible tab, an event soon).
    public var worldBrief: [String]

    public init(
        frontmostApp: String? = nil, windowTitle: String? = nil, selection: String? = nil, selectionIsUntrusted: Bool = true,
        pageTitle: String? = nil, pageURL: String? = nil, nowPlaying: String? = nil, voiceID: String? = nil,
        extra: [String] = [], world: [String] = [], worldBrief: [String] = []
    ) {
        self.frontmostApp = frontmostApp
        self.windowTitle = windowTitle
        self.selection = selection
        self.selectionIsUntrusted = selectionIsUntrusted
        self.pageTitle = pageTitle
        self.pageURL = pageURL
        self.nowPlaying = nowPlaying
        self.voiceID = voiceID
        self.extra = extra
        self.world = world
        self.worldBrief = worldBrief
    }
}

/// Token budgets per section (Step 13.3). ≈ 4 characters per token.
public struct ContextBudgets: Sendable, Equatable {
    public var coreNotebook = 700
    public var sessionSummary = 300
    public var memories = 1_200
    public var liveContext = 400
    public var world = 350
    public var worldCompact = 60
    public var workflows = 320
    public var workingMemory = 2_500
    public init() {}

    /// Chat turns (C1): small talk needs a few notes about the owner and the recent conversation, not the whole notebook,
    /// but questions about the owner's life ("who's my manager?") route here too, so the top 5 recalled memories fit.
    public static let chat: ContextBudgets = {
        var b = ContextBudgets()
        b.coreNotebook = 220
        b.sessionSummary = 120
        b.memories = 420
        b.liveContext = 60
        b.workingMemory = 1_000
        return b
    }()
}

/// The language of the owner's latest message. English gets English; Hindi and Hinglish get Hindi in Devanagari.
public enum TurnLanguage: String, Sendable, Equatable, Codable {
    case english, hinglish, hindi

    /// Rough detection when the ASR gives no tag: Devanagari → Hindi; common Hinglish words → Hinglish.
    public static func detect(_ text: String) -> TurnLanguage {
        if text.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) }) { return .hindi }
        let words = Set(text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        let hits = words.intersection(hinglishMarkers).count
        return hits >= 2 || (words.count <= 4 && hits >= 1) ? .hinglish : .english
    }

    /// Roman-script Hindi function words and common verbs (never English words: no "do", "to", "me", "the").
    static let hinglishMarkers: Set<String> = [
        "karo", "kar", "kardo", "karna", "karni", "karke", "hai", "hain", "tha", "thi", "hoon", "hu", "hun", "kya", "kyun", "ko", "ka",
        "ki", "ke", "se", "mein", "pe", "par", "mujhe", "mera", "meri", "mere", "bhej", "bhejo", "bheja", "bhejna", "bhejdo",
        "kholo", "khol", "batao", "bata", "nahi", "nahin", "haan", "aaj", "kal", "abhi", "yaar", "thoda", "thodi", "wala", "wali",
        "wale", "kaise", "kaun", "kitna", "kitni", "kitne", "chahiye", "dena", "dedo", "dekho", "dekh", "chalao", "chala", "lagao",
        "laga", "usko", "isko", "yeh", "woh", "bhi", "toh", "bolo", "bol", "kuch", "sab", "saare", "itna", "bas", "accha",
        "achha", "theek", "kam", "zyada", "jaldi", "padho", "suno", "sunao", "dhoondo", "dhundo", "rakhi", "rakha", "rakhna",
        "gaya", "gayi", "hua", "hui", "raha", "rahi", "aaya", "aayi", "bajao", "bachi", "bacha", "baje", "kab", "kahan", "apna",
        "apni", "unka", "unki", "humne", "maine", "tum", "aap", "ekdum", "mast", "bahut",
    ]

    var label: String {
        switch self {
        case .english: return "English (the owner may speak Hindi or Hinglish: understand it, answer in English)"
        // Owner decision: Hindi and Hinglish speech both get natural Hindi written in Devanagari, never Roman Hinglish.
        case .hinglish, .hindi: return "Hindi (Devanagari script)"
        }
    }
}

/// Everything one LLM request is built from.
public struct ContextInput: Sendable {
    public var systemPrompt: String
    public var ownerName: String
    /// Core notebook bullets (unmasked; masked here).
    public var coreNotebook: String
    /// Rolling session summary + recent entities (`WorkingMemory.render()`).
    public var sessionSummary: String
    /// Rendered recall + open loops.
    public var memories: String
    public var live: LiveContext
    public var now: Date
    public var timeZone: TimeZone
    /// Earlier turns of this session, verbatim (unmasked; masked here).
    public var turns: [MemoryTurn]
    public var userText: String
    public var language: TurnLanguage
    /// Chat turns: no frontmost app, window title, page or selection (the turn isn't about the screen).
    public var compact: Bool
    /// Workflows that worked for similar requests (`WorkflowMemory.render`); agent turns only.
    public var workflows: String
    /// Known code projects ("voicely-omi: ~/Desktop/voicely-omi; …"), agent turns only: "all my projects" needs no search.
    public var projects: String

    public init(
        systemPrompt: String, ownerName: String, coreNotebook: String = "", sessionSummary: String = "", memories: String = "",
        live: LiveContext = LiveContext(), now: Date, timeZone: TimeZone = TimeZone(identifier: "Asia/Kolkata") ?? .current,
        turns: [MemoryTurn] = [], userText: String, language: TurnLanguage = .english, compact: Bool = false,
        workflows: String = "", projects: String = ""
    ) {
        self.compact = compact
        self.workflows = workflows
        self.projects = projects
        self.systemPrompt = systemPrompt
        self.ownerName = ownerName
        self.coreNotebook = coreNotebook
        self.sessionSummary = sessionSummary
        self.memories = memories
        self.live = live
        self.now = now
        self.timeZone = timeZone
        self.turns = turns
        self.userText = userText
        self.language = language
    }
}

/// The assembled request prefix + conversation.
public struct BuiltContext: Sendable {
    public var messages: [Message]
    /// Index of the last message in the cache-stable prefix (system prompt → core notebook).
    public var cachePrefixEnd: Int
    /// Mask results of every personal piece (for the outbound audit).
    public var maskResults: [MaskResult]
}

/// Assembles each LLM request (Step 13.3, Appendix C.2). Order is cache-stable: system prompt → (tool specs, sent
/// separately) → core notebook → recent turns → dynamic sections → the user's turn. Personal sections are masked.
public struct ContextBuilder: Sendable {
    public var budgets: ContextBudgets

    public init(budgets: ContextBudgets = ContextBudgets()) {
        self.budgets = budgets
    }

    public func build(_ input: ContextInput, masker: Masker) -> BuiltContext {
        var results: [MaskResult] = []
        func mask(_ text: String, _ dataClass: DataClass = .c2) -> String {
            guard !text.isEmpty else { return text }
            let r = masker.mask(text, dataClass: dataClass, sensitiveAllowed: true)
            results.append(r)
            return r.text
        }

        var messages: [Message] = [.system(input.systemPrompt)]
        var prefixEnd = 0
        let notebook = Self.clip(input.coreNotebook, tokens: budgets.coreNotebook)
        if !notebook.isEmpty {
            messages.append(.system("## About \(input.ownerName)\n" + mask(notebook)))
            prefixEnd = 1
        }

        // Working memory: newest turns that fit the budget, oldest first. Masked oldest first, so a turn keeps the
        // same placeholders (⟨PERSON_1⟩) in every later request and the cached prefix still matches.
        var budgetChars = budgets.workingMemory * 4
        var kept: [MemoryTurn] = []
        for turn in input.turns.reversed() {
            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if text.count > budgetChars { break }
            budgetChars -= text.count
            kept.append(turn)
        }
        var recent: [Message] = []
        for turn in kept.reversed() {
            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch turn.role {
            case .user: recent.append(.user(mask(text)))
            case .assistant: recent.append(.assistant(mask(text)))
            case .tool: recent.append(.assistant("[" + mask(text) + "]"))
            }
        }
        var dynamic: [String] = []
        dynamic.append("## Now\n" + nowLine(input, windowTitle: input.compact ? nil : input.live.windowTitle.map { mask($0) }))
        let live = input.compact
            ? (text: input.live.nowPlaying.map { "Spotify: \($0)" } ?? "", untrusted: false) : liveSection(input.live)
        if !live.text.isEmpty {
            let clipped = Self.clip(live.text, tokens: budgets.liveContext)
            var text = mask(clipped)
            if live.untrusted { text = UntrustedContent.wrap(text, source: "screen:selection") }
            dynamic.append("## Live context\n" + text)
        }
        let world = input.compact ? input.live.worldBrief : input.live.world
        if !world.isEmpty {
            let text = mask(Self.clip(world.joined(separator: "\n"), tokens: input.compact ? budgets.worldCompact : budgets.world))
            dynamic.append("## What's open\n" + UntrustedContent.wrap(text, source: "screen:open-apps"))
        }
        if !input.compact, !input.projects.isEmpty {
            dynamic.append("## Code projects\n" + mask(Self.clip(input.projects, tokens: 150)))
        }
        if !input.compact, !input.workflows.isEmpty {
            dynamic.append("## What worked before\n" + mask(Self.clip(input.workflows, tokens: budgets.workflows)))
        }
        let summary = Self.clip(input.sessionSummary, tokens: budgets.sessionSummary)
        if !summary.isEmpty { dynamic.append("## This conversation so far\n" + mask(summary)) }
        let memories = Self.clip(input.memories, tokens: budgets.memories)
        if !memories.isEmpty { dynamic.append("## Relevant memories\n" + mask(memories)) }

        messages += recent
        // Volatile context (time, front app, memories) goes after the past turns, so system + notebook + earlier
        // turns stay a byte-stable prefix that the provider cache keeps hitting across a conversation.
        messages.append(.system(dynamic.joined(separator: "\n\n")))
        if input.language != .english {
            // Right next to the request, where the model can't miss it (it sometimes drifted into Roman Hinglish).
            messages.append(.system("Reply in natural Hindi written in Devanagari script (देवनागरी). Never use Roman letters for Hindi words. Avoid gendered first-person verbs about yourself."))
        }
        messages.append(.user(mask(input.userText)))
        return BuiltContext(messages: messages, cachePrefixEnd: prefixEnd, maskResults: results)
    }

    func nowLine(_ input: ContextInput, windowTitle: String?) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_IN")
        f.timeZone = input.timeZone
        f.dateFormat = "EEEE, d MMMM yyyy, h:mm a"
        var parts = ["\(f.string(from: input.now)) (\(input.timeZone.identifier))"]
        if let app = input.live.frontmostApp, !input.compact {
            var s = "Frontmost: \(app)"
            if let title = windowTitle, !title.isEmpty { s += ", \"\(Minimizer.truncate(title, max: 80))\"" }
            parts.append(s)
        }
        if let voice = input.live.voiceID { parts.append("Voice: \(voice)") }
        parts.append("Reply language: \(input.language.label)")
        return parts.joined(separator: " · ")
    }

    func liveSection(_ live: LiveContext) -> (text: String, untrusted: Bool) {
        var lines: [String] = []
        if let t = live.pageTitle { lines.append("Page: \(t)" + (live.pageURL.map { " (\($0))" } ?? "")) }
        if let s = live.nowPlaying { lines.append("Spotify: \(s)") }
        lines += live.extra
        var untrusted = false
        if let sel = live.selection?.trimmingCharacters(in: .whitespacesAndNewlines), !sel.isEmpty {
            lines.append("Selection: \(Minimizer.truncate(sel, max: 1_200))")
            untrusted = live.selectionIsUntrusted
        }
        return (lines.joined(separator: "\n"), untrusted)
    }

    static func clip(_ text: String, tokens: Int) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > tokens * 4 ? Minimizer.truncate(t, max: tokens * 4) : t
    }
}
