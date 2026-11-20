import Foundation
import OmiLLM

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
                + ComputerPack.all)
    }

    /// Adds or replaces a tool (tests and evals swap executors this way).
    public mutating func register(_ definition: ToolDefinition) {
        tools[definition.name] = definition
    }

    public mutating func remove(_ name: String) {
        tools[name] = nil
    }

    public func definition(_ name: String) -> ToolDefinition? { tools[name] }

    public var all: [ToolDefinition] { tools.values.sorted { $0.name < $1.name } }

    public var packs: [ToolPack] { Array(Set(tools.values.map(\.pack)).subtracting([.hidden])).sorted() }

    /// Specs for the model: the given packs (core always), sorted by pack then name so the prefix stays byte-stable.
    public func specs(for packs: Set<ToolPack>) -> [ToolSpec] {
        let wanted = packs.union([.core])
        return tools.values
            .filter { $0.exposedToModel && wanted.contains($0.pack) }
            .sorted { ($0.pack == .core ? "" : $0.pack.rawValue, $0.name) < ($1.pack == .core ? "" : $1.pack.rawValue, $1.name) }
            .map(\.spec)
    }

    /// Local, instant pack pre-selection from the request and the frontmost app (Step 13.4).
    public static func preselect(text: String, frontmostApp: String? = nil) -> Set<ToolPack> {
        let lower = text.lowercased()
        let words = Set(lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        /// "a b" = phrase, "bhej*" = word prefix (bheja, bhejo, bhejna), else a whole word.
        func any(_ list: [String]) -> Bool {
            list.contains { k in
                if k.contains(" ") { return lower.contains(k) }
                if k.hasSuffix("*") { let p = String(k.dropLast()); return words.contains { $0.hasPrefix(p) } }
                return words.contains(k)
            }
        }
        var packs: Set<ToolPack> = [.core]
        if any(["mail", "email", "emails", "inbox", "gmail", "reply", "unread"]) { packs.insert(.gmail) }
        if any(["meeting", "meetings", "calendar", "event", "schedule", "free", "agenda", "kal", "tomorrow", "today",
                "remind", "invite", "busy"]) { packs.insert(.calendar) }
        if any(["volume", "awaaz", "mute", "unmute", "battery", "screenshot", "dark", "light mode", "display", "brightness",
                "sound"]) { packs.insert(.system) }
        if any(["quit", "close", "hide", "window", "windows", "arrange", "left", "right", "maximize", "side by side"]) {
            packs.insert(.apps)
        }
        if any(["file", "files", "folder", "move", "trash", "delete", "pdf", "downloads", "desktop", "documents", "screenshots",
                "dhoondo", "rakhi"]) {
            packs.insert(.files)
        }
        if any(["terminal", "command", "run", "shell", "git", "npm", "bun", "port", "server", "install", "process", "processes",
                "disk", "storage", "space", "cpu", "ram", "node", "python", "version", "kill", "push", "commit", "pull", "branch",
                "readme", "lsof", "brew"]) {
            packs.insert(.shell)
        }
        if any(["code", "bug", "fix", "refactor", "test", "tests", "repo", "project", "claude", "implement", "feature", "add",
                "backend", "frontend", "app"]) {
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
        if any(["chrome", "page", "tab", "tabs", "youtube", "website", "site", "browser", "video", "article", "link", "gist"]) {
            packs.insert(.chrome)
        }
        if any(["copied", "copy", "clipboard", "opened", "visited", "was i", "earlier", "yesterday", "kal"]) { packs.insert(.timeline) }
        if any(["meeting", "meet", "call", "standup", "sync", "said", "discussed"]) { packs.insert(.meetings) }
        // Anything on screen without a dedicated tool: forms, buttons, settings, other apps, multi-app flows.
        if any(["fill", "form", "forms", "click", "scroll", "navigate", "screen", "on my screen", "go to", "type in", "slack", "notion",
                "sheet", "sheets", "spreadsheet", "excel", "settings", "system settings", "toggle", "enable", "disable", "turn on",
                "turn off", "tick", "uncheck", "button", "field", "dropdown", "submit", "sign up", "register", "book",
                "copy", "paste", "teams", "discord", "telegram", "figma", "finder", "textedit", "keynote", "bhar*", "daba*"]) {
            packs.insert(.computer)
        }
        switch frontmostApp?.lowercased() {
        case .some(let app) where app.contains("terminal") || app.contains("devin") || app.contains("code")
            || app.contains("iterm") || app.contains("ghostty"):
            packs.formUnion([.shell, .dev])
        case .some(let app) where app.contains("spotify"): packs.insert(.spotify)
        case .some(let app) where app.contains("notes"): packs.insert(.notes)
        case .some(let app) where app.contains("mail"): packs.insert(.gmail)
        case .some(let app) where app.contains("finder"): packs.insert(.files)
        case .some(let app) where app.contains("whatsapp"): packs.insert(.whatsapp)
        case .some(let app) where app.contains("chrome"): packs.insert(.chrome)
        default: break
        }
        return packs
    }
}
