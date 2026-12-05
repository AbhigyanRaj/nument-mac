import Foundation
import OmiFoundation
import OmiLLM

/// Tools behind Settings → Labs. The app sets which are off; a turned-off tool is neither shown to the model nor
/// runnable. Defaults to nothing hidden, so tests and evals see the full catalog.
public enum LabsTools {
    /// Labs switch → the tools it unlocks.
    /// WhatsApp sending and Gmail left Labs in 1.2 (they always confirm before sending); shell.run is always on.
    public static let groups: [String: [String]] = [
        "computerControl": ["computer.do"],
        "shellAndCode": ["dev.code", "dev.build"],
        "fileDelete": ["files.trash"],
        "proactive": ["watch.add", "watch.cancel", "watch.list"],
    ]

    /// The switch's name in Settings › Labs.
    public static let switchNames: [String: String] = [
        "computerControl": "Control any app", "shellAndCode": "Coding agents", "fileDelete": "Move files to Trash",
        "proactive": "Suggestions and watchers",
    ]

    /// The Labs switch that hides `tool` right now, by its Settings name.
    public static func offSwitch(for tool: String) -> String? {
        offSwitch(for: tool, hidden: hiddenNames.withLock { $0 })
    }

    static func offSwitch(for tool: String, hidden: Set<String>) -> String? {
        guard hidden.contains(tool), let key = groups.first(where: { $0.value.contains(tool) })?.key else { return nil }
        return switchNames[key] ?? key
    }
    private static let hiddenNames = Mutex<Set<String>>([])

    /// `enabled` holds the Labs switches that are on (keys of `groups`).
    public static func apply(enabled: Set<String>) {
        let hidden = hidden(enabled: enabled)
        hiddenNames.withLock { $0 = hidden }
    }

    /// Tools hidden when only `enabled` Labs switches are on.
    public static func hidden(enabled: Set<String>) -> Set<String> {
        Set(groups.filter { !enabled.contains($0.key) }.flatMap(\.value))
    }

    /// Hidden by a Labs switch. A Premium-locked tool stays offered even then: the model can only call tools in the
    /// request, so a hidden one made it improvise (a Google search for "weather"); offered, its call is intercepted
    /// and Omi shows the plan instead (`AgentRuntime.premiumLock(in:)`).
    public static func isHidden(_ name: String) -> Bool {
        if premiumLocks.withLock({ $0[name] != nil }) { return false }
        return hiddenNames.withLock { $0.contains(name) }
    }

    // MARK: Plans

    /// A tool the owner's plan doesn't include: the feature that unlocks it.
    public struct PremiumLock: Sendable, Equatable {
        public let feature: String
        public let title: String
        public init(feature: String, title: String) { self.feature = feature; self.title = title }
    }
    private static let premiumLocks = Mutex<[String: PremiumLock]>([:])
    /// Features of the plan beyond tools ("terminal_changes", "thinking_model"). Empty = everything (tests, evals).
    private static let lockedFeatures = Mutex<[String: String]>([:])

    /// Mirrors the signed-in plan. Defaults to nothing locked, so tests and evals see the full catalog.
    public static func apply(entitlements e: Entitlements) {
        var tools: [String: PremiumLock] = [:]
        var features: [String: String] = [:]
        if e.plan != .admin {
            for f in (e.catalog.isEmpty ? FeatureCatalog.all : e.catalog) where f.tier != .free && !e.features.contains(f.key) {
                features[f.key] = f.title
                for t in f.tools { tools[t] = PremiumLock(feature: f.key, title: f.title) }
            }
        }
        premiumLocks.withLock { $0 = tools }
        lockedFeatures.withLock { $0 = features }
    }

    public static func premiumLock(for tool: String) -> PremiumLock? { premiumLocks.withLock { $0[tool] } }

    /// A plan feature with no tool of its own ("terminal_changes"), when locked.
    public static func lockedFeature(_ key: String) -> PremiumLock? {
        lockedFeatures.withLock { $0[key] }.map { PremiumLock(feature: key, title: $0) }
    }
}

/// All tools the agent knows, grouped in packs (Step 13.4).
public struct ToolRegistry: Sendable {
    private var tools: [String: ToolDefinition] = [:]

    public init(_ definitions: [ToolDefinition] = []) {
        for d in definitions { tools[d.name] = d }
    }

    /// The v1 catalog (Appendix A subset): core, system, apps, files, shell, dev, spotify, notes, gmail, calendar.
    public static func standard() -> ToolRegistry {
        ToolRegistry(
            CoreTools.all + SystemPack.all + AppsPack.all + FilesPack.all + ShellPack.all + DevPack.all + SpotifyPack.all
                + NotesPack.all + GmailPack.all + CalendarPack.all + WhatsAppPack.all + ChromePack.all + TimelinePack.all + MeetingsPack.all
                + ShortcutsPack.all + WatchPack.all + ComputerPack.all + RemindersPack.all + MailPack.all + LinksPack.all + TaskPack.all + TeachPack.all)
    }

    /// Adds or replaces a tool (tests and evals swap executors this way).
    public mutating func register(_ definition: ToolDefinition) {
        tools[definition.name] = definition
    }

    public mutating func remove(_ name: String) {
        tools[name] = nil
    }

    public func definition(_ name: String) -> ToolDefinition? { LabsTools.isHidden(name) ? nil : tools[name] }

    public var all: [ToolDefinition] { tools.values.sorted { $0.name < $1.name } }

    public var packs: [ToolPack] { Array(Set(tools.values.map(\.pack)).subtracting([.hidden])).sorted() }

    /// Specs for the model: the given packs (core always), sorted by pack then name so the prefix stays byte-stable.
    public func specs(for packs: Set<ToolPack>) -> [ToolSpec] {
        let wanted = packs.union([.core])
        return tools.values
            .filter { $0.exposedToModel && wanted.contains($0.pack) && !LabsTools.isHidden($0.name) }
            .sorted { ($0.pack == .core ? "" : $0.pack.rawValue, $0.name) < ($1.pack == .core ? "" : $1.pack.rawValue, $1.name) }
            .map(\.spec)
    }

    static func words(_ lower: String) -> Set<String> {
        Set(lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
    }

    /// Keyword match: "a b" = phrase, "bhej*" = word prefix (bheja, bhejo, bhejna), else a whole word.
    static func matches(lower: String, words: Set<String>, _ list: [String]) -> Bool {
        list.contains { k in
            let k = k.lowercased()
            if k.contains(" ") { return lower.contains(k) }
            if k.hasSuffix("*") { let p = String(k.dropLast()); return words.contains { $0.hasPrefix(p) } }
            return words.contains(k)
        }
    }

    /// True when `text` mentions any keyword (connector packs use this for pre-selection).
    public static func mentions(_ text: String, any keywords: [String]) -> Bool {
        let lower = text.lowercased()
        return matches(lower: lower, words: words(lower), keywords)
    }

    /// Slim specs for chat-routed turns (C1): memory.search, report_unsupported, tools.load with short descriptions.
    /// Only tools present in this registry are listed (tests and evals may remove some).
    /// One line per tool outside `core` ("youtube.play(query): Play a video on YouTube"), sorted by name, so the
    /// model can call any tool directly instead of spending a round on tools.load. Stable across turns (cached prefix).
    /// Tools switched off in Labs are listed too, marked, so Omi can say which switch turns them on.
    public func signatureIndex() -> String {
        tools.values
            .filter { $0.exposedToModel && ($0.pack != .core || LabsTools.isHidden($0.name)) }
            .sorted { $0.name < $1.name }
            .map { def in
                if let lock = LabsTools.premiumLock(for: def.name) {
                    return Self.signature(def) + " [Premium: \(lock.title). Call it when asked; Omi shows the plan.]"
                }
                guard let off = LabsTools.offSwitch(for: def.name) else { return Self.signature(def) }
                return "\(def.name): OFF. Asked for this, reply only: Turn on \"\(off)\" in Settings, Labs, and I can do it."
            }
            .joined(separator: "\n")
    }

    /// The tool even when Labs hides it (to explain that it's off).
    public func anyDefinition(_ name: String) -> ToolDefinition? { tools[name] }

    static func signature(_ def: ToolDefinition) -> String {
        var args: [String] = []
        if case .object(let props, _) = def.schema {
            for p in props {
                var a = p.name + (p.required ? "" : "?")
                if case .string(_, let values?, _) = p.schema, values.count <= 6 { a += ": " + values.joined(separator: "|") }
                args.append(a)
            }
        }
        var desc = def.description
        if let end = desc.range(of: ". ") { desc = String(desc[..<end.lowerBound]) }
        desc = desc.trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if desc.count > 90 { desc = String(desc.prefix(90)) + "…" }
        return "\(def.name)(\(args.joined(separator: ", "))): \(desc)"
    }

    public func chatSpecs() -> [ToolSpec] {
        CoreTools.chatSpecs.filter { tools[$0.name]?.exposedToModel == true }
    }

    /// Local, instant pack pre-selection from the request and the frontmost app (Step 13.4).
    public static func preselect(text: String, frontmostApp: String? = nil) -> Set<ToolPack> {
        let lower = text.lowercased()
        let words = Self.words(lower)
        func any(_ list: [String]) -> Bool { Self.matches(lower: lower, words: words, list) }
        var packs: Set<ToolPack> = [.core]
        if any(["watch me", "let me show you", "show you how", "dekho kaise", "teach", "taught", "skill", "skills"]) { packs.insert(.teach) }
        if any(["mail", "email", "emails", "inbox", "gmail", "reply", "unread", "bill", "statement", "due", "order", "delivery",
                "booking", "ticket"]) { packs.insert(.gmail) }
        if any(["apple mail", "mail app"]) { packs.insert(.mail) }   // Gmail stays the default for "mail"
        if any(["meeting", "meetings", "calendar", "event", "schedule", "free", "agenda", "kal", "tomorrow", "today",
                "remind", "invite", "busy", "join", "zoom", "meet", "standup", "stand-up", "stand up", "lecture", "lunch",
                "appointment"]) { packs.insert(.calendar) }
        if any(["reminders", "reminder", "remind", "remind me", "yaad dila", "todo", "todos", "to-do", "to do", "grocery", "groceries", "checklist"]) {
            packs.insert(.reminders)
        }
        if any(["volume", "awaaz", "awaz", "louder", "quieter", "softer", "loud", "quiet", "tez", "dheere", "dheema", "mute", "unmute", "battery", "screenshot", "dark", "light mode", "display", "brightness",
                "sound", "timer", "timers", "countdown", "stopwatch", "settings", "wifi", "wi-fi", "bluetooth", "notifications", "focus", "do not disturb", "permission"]) {
            packs.insert(.system)
        }
        if any(["quit", "close", "hide", "window", "windows", "arrange", "left", "right", "maximize", "side by side", "zoom",
                "slack link", "meet link", "link"]) {
            packs.insert(.apps)
        }
        if any(["file", "files", "folder", "folders", "move", "trash", "delete", "pdf", "downloads", "desktop", "documents",
                "screenshots", "dhoondo", "rakhi", "create", "rename", "naam badal", "reveal", "show in finder", "finder"]) {
            packs.insert(.files)
        }
        // Making a file ("create todo.txt", "make a csv") and file stats ("largest", "newest") are one shell command.
        let namesFile = lower.range(of: #"\b[\w-]+\.(txt|md|csv|json|py|js|html|sh|swift|yaml|yml)\b"#, options: .regularExpression) != nil
        if namesFile || (any(["file", "files", "csv", "markdown", "script"]) && any(["create", "make", "write", "save", "generate"]))
            || (any(["file", "files", "pdf", "downloads", "folder"]) && any(["largest", "biggest", "smallest", "newest", "latest",
                                                                             "most recent", "oldest", "size", "sizes", "how many"])) {
            packs.formUnion([.shell, .files])
        }
        if any(["terminal", "command", "run", "shell", "git", "npm", "bun", "port", "server", "install", "process", "processes",
                "disk", "storage", "space", "cpu", "ram", "node", "python", "version", "kill", "push", "commit", "pull", "branch",
                "readme", "lsof", "brew", "github", "repo*", "commits", "cursor", "vscode", "vs code", "xcode", "editor"]) {
            packs.insert(.shell)
        }
        if any(["code", "bug", "fix", "refactor", "test", "tests", "repo", "project", "claude", "implement", "feature", "add",
                "backend", "frontend", "app", "claude code", "cloud code", "codex", "opencode", "open code"]) {
            packs.insert(.dev)
            packs.insert(.shell)
        }
        if any(["spotify", "song", "songs", "music", "play", "playlist", "gaana", "gana", "track", "pause", "next",
                "lofi", "lo-fi", "bajao"]) { packs.insert(.spotify) }
        if any(["note", "notes", "jot", "write down", "likh"]) { packs.insert(.notes) }
        if any(["whatsapp", "message*", "msg", "text", "bhej*", "bol*", "call", "chat*", "maa", "mom", "papa", "unread", "tell",
                "reply", "group", "forward", "sister", "brother", "didi", "bhai*", "dad", "mummy", "ping", "wish", "padh*"]) {
            packs.insert(.whatsapp)
        }
        if any(["chrome", "page", "tab", "tabs", "youtube", "you tube", "yt", "website", "site", "browser", "video", "article", "link", "gist",
                "profile", "profiles", "incognito", "new window"]) {
            packs.insert(.chrome)
        }
        if any(["copied", "copy", "clipboard", "opened", "visited", "was i", "earlier", "yesterday", "kal", "last night", "looking at",
                "was looking", "i saw", "viewed", "history", "browsing"]) { packs.insert(.timeline) }
        if any(["meeting", "meet", "call", "standup", "sync", "said", "discussed"]) { packs.insert(.meetings) }
        if any(["shortcut", "shortcuts"]) { packs.insert(.shortcuts) }
        if any(["remind", "reminder", "reminders", "yaad dila", "notify", "let me know", "tell me when", "ping me when", "alert me",
                "bata dena", "batana jab", "watching", "watches"]) { packs.insert(.watch) }
        // Anything on screen without a dedicated tool: forms, buttons, settings, other apps, multi-app flows.
        if any(["fill", "form", "forms", "click", "scroll", "navigate", "screen", "on my screen", "go to", "type in", "slack", "notion",
                "sheet", "sheets", "spreadsheet", "excel", "settings", "system settings", "toggle", "enable", "disable", "turn on",
                "turn off", "tick", "uncheck", "button", "field", "dropdown", "submit", "sign up", "register", "book",
                "copy", "paste", "teams", "discord", "telegram", "figma", "finder", "textedit", "keynote", "bhar*", "daba*",
                "calculator", "use it", "use the app", "in the app", "press", "tap", "select", "drag", "cursor", "cursors",
                "pages", "numbers", "preview", "photos", "music app", "app store", "xcode", "postman", "canva"]) {
            packs.insert(.computer)
            packs.insert(.shell)   // the fast path (AppleScript, terminal) sits next to clicking
        }
        switch frontmostApp?.lowercased() {
        case .some(let app) where app.contains("terminal") || app.contains("devin") || app.contains("code")
            || app.contains("iterm") || app.contains("ghostty"):
            packs.formUnion([.shell, .dev])
        case .some(let app) where app.contains("spotify"): packs.insert(.spotify)
        case .some(let app) where app.contains("notes"): packs.insert(.notes)
        case .some(let app) where app.contains("mail"): packs.formUnion([.gmail, .mail])
        case .some(let app) where app.contains("finder"): packs.formUnion([.files, .dev])
        case .some(let app) where app.contains("whatsapp"): packs.insert(.whatsapp)
        case .some(let app) where app.contains("chrome"): packs.insert(.chrome)
        default: break
        }
        return packs
    }
}
