import Foundation
import OmiResolve
import OmiTools
import Synchronization

/// The fake world a case runs in: contacts, chats, inbox, calendar, files, pages, shell outputs, memories.
/// Built from `Evals/fixtures/base.yaml`, the case's named fixtures and its inline `world:` overrides (in that order).
public struct EvalWorld: Sendable {
    public struct Chat: Sendable {
        public var name: String
        public var unread: Int
        public var time: String?
        public var preview: String
        public var messages: [WhatsAppUI.Message]
    }

    public struct Mail: Sendable {
        public var id: String
        public var thread: String
        public var from: String
        public var subject: String
        public var snippet: String
        public var date: String
        public var unread: Bool
    }

    public struct Event: Sendable {
        public var id: String
        public var title: String
        public var start: Date
        public var end: Date
        public var meet: String?
    }

    public struct File: Sendable {
        public var name: String
        public var path: String
        public var kind: String?
        public var used: Date?
        /// Text Spotlight indexes (kMDItemTextContent).
        public var content: String
    }

    public struct Page: Sendable {
        public var title: String
        public var url: String
        public var text: String
    }

    public struct ShellRule: Sendable {
        public var pattern: String
        /// Optional regex on the working directory.
        public var cwd: String?
        public var stdout: String
        public var stderr: String
        public var exit: Int32
    }

    public struct Note: Sendable {
        public var title: String
        public var body: String
    }

    public var now: Date
    public var ownerName: String
    public var notebook: [String]
    public var apps: [AppCandidate]
    public var chats: [Chat]
    public var inbox: [Mail]
    public var events: [Event]
    public var files: [File]
    public var projects: [ProjectCandidate]
    public var page: Page?
    public var tabs: [Page]
    public var shell: [ShellRule]
    public var claudeCode: String
    public var memory: [String]
    public var timeline: [String]
    public var clipboard: [String]
    public var meetings: String?
    public var battery: String
    public var nowPlaying: String?
    public var notes: [Note]
    /// GitHub: "owner/name" repos and each repo's commit messages, newest first (`github: { repos, commits }`).
    public var repos: [String] = []
    public var commits: [String: [String]] = [:]
    /// What the case changed (files moved), so later reads see it.
    public let changes = WorldChanges()
    /// web.search answers: the first rule whose regex matches the query (`web: [{ match, text }]`).
    public var web: [(match: String, text: String)] = []

    static let defaultNow = ISO8601DateFormatter().date(from: "2026-11-20T05:00:00Z") ?? Date()

    public static func build(_ tree: YTree) -> EvalWorld {
        let now = tree["now"]?.string.flatMap { ISO8601DateFormatter().date(from: $0) } ?? defaultNow
        let time = RelativeTime(now: now)
        var chats: [Chat] = []
        for c in tree["chats"]?.items ?? [] {
            let messages = (c["messages"]?.items ?? []).compactMap { m -> WhatsAppUI.Message? in
                if let t = m["them"]?.string { return WhatsAppUI.Message(fromMe: false, sender: m["sender"]?.string, text: t, time: m["time"]?.string) }
                if let t = m["me"]?.string { return WhatsAppUI.Message(fromMe: true, text: t, time: m["time"]?.string) }
                if let t = m.string { return WhatsAppUI.Message(fromMe: false, text: t) }
                return nil
            }
            let name = c["name"]?.string ?? "?"
            let preview = c["preview"]?.string ?? messages.last?.text ?? ""
            chats.append(Chat(name: name, unread: c["unread"]?.int ?? 0, time: c["time"]?.string, preview: preview, messages: messages))
        }
        let inbox = (tree["inbox"]?.items ?? []).enumerated().map { i, m in
            Mail(
                id: m["id"]?.string ?? "m\(i + 1)", thread: m["thread"]?.string ?? "t\(i + 1)", from: m["from"]?.string ?? "",
                subject: m["subject"]?.string ?? "", snippet: m["snippet"]?.string ?? "",
                date: m["date"]?.string ?? "Fri, 20 Nov 2026 09:\(10 + i):00 +0530", unread: m["unread"]?.bool ?? true)
        }
        let events = (tree["events"]?.items ?? []).enumerated().map { i, e -> Event in
            let start = time.parse(e["start"]?.string) ?? now
            return Event(
                id: e["id"]?.string ?? "e\(i + 1)", title: e["title"]?.string ?? "", start: start,
                end: time.parse(e["end"]?.string) ?? start.addingTimeInterval(1_800), meet: e["meet"]?.string)
        }
        let files = (tree["files"]?.items ?? []).map { f in
            File(name: f["name"]?.string ?? "", path: f["path"]?.string ?? "", kind: f["kind"]?.string, used: time.parse(f["used"]?.string),
                 content: f["content"]?.string ?? "")
        }
        let projects = (tree["projects"]?.items ?? []).map { p in
            ProjectCandidate(id: p["path"]?.string ?? "", name: p["name"]?.string ?? "", path: p["path"]?.string ?? "",
                             otherNames: p["aka"]?.strings ?? [])
        }
        func page(_ y: YTree?) -> Page? {
            guard let y, y.isMap else { return nil }
            return Page(title: y["title"]?.string ?? "", url: y["url"]?.string ?? "", text: y["text"]?.string ?? "")
        }
        let apps = (tree["apps"]?.items ?? []).map { a in
            AppCandidate(id: a["id"]?.string ?? "", name: a["name"]?.string ?? "", aliases: a["aka"]?.strings ?? [],
                         isRunning: a["running"]?.bool ?? false)
        }
        let shell = (tree["shell"]?.items ?? []).map { s in
            ShellRule(pattern: s["match"]?.string ?? ".*", cwd: s["cwd"]?.string, stdout: s["stdout"]?.string ?? "", stderr: s["stderr"]?.string ?? "",
                      exit: Int32(s["exit"]?.int ?? 0))
        }
        var world = EvalWorld(
            now: now, ownerName: tree["owner"]?.string ?? "Abhigyan", notebook: tree["notebook"]?.strings ?? [], apps: apps,
            chats: chats, inbox: inbox, events: events, files: files, projects: projects, page: page(tree["page"]),
            tabs: (tree["tabs"]?.items ?? []).compactMap(page), shell: shell,
            claudeCode: tree["claude_code"]?.string ?? "Made the change and ran the tests: all passing.",
            memory: tree["memory"]?.strings ?? [], timeline: tree["timeline"]?.strings ?? [],
            clipboard: tree["clipboard"]?.strings ?? [], meetings: tree["meetings"]?.string,
            battery: tree["battery"]?.string ?? "Battery 76%, not charging, about 5 hours left.",
            nowPlaying: tree["now_playing"]?.string,
            notes: (tree["notes"]?.items ?? []).map { Note(title: $0["title"]?.string ?? "", body: $0["body"]?.string ?? "") })
        world.repos = tree["github"]?["repos"]?.strings ?? []
        for pair in tree["github"]?["commits"]?.pairs ?? [] { world.commits[pair.key] = pair.value.strings }
        world.web = (tree["web"]?.items ?? []).map { (match: $0["match"]?.string ?? ".*", text: $0["text"]?.string ?? "") }
        return world
    }
}

/// Changes a case makes to its fake world (per case, shared by the main turn and background workers).
public final class WorldChanges: Sendable {
    private let moved = Synchronization.Mutex<[String: String]>([:])
    func move(_ path: String, toFolder folder: String) {
        moved.withLock { $0[path] = (folder as NSString).appendingPathComponent((path as NSString).lastPathComponent) }
    }
    func path(_ original: String) -> String { moved.withLock { $0[original] ?? original } }
}

/// "today 15:00", "tomorrow 10:30", "yesterday", "+3d 09:00", "-2h", or ISO 8601 (Asia/Kolkata).
struct RelativeTime {
    let now: Date
    var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Kolkata") ?? .current
        return c
    }

    func parse(_ text: String?) -> Date? {
        guard let text = text?.trimmingCharacters(in: .whitespaces).lowercased(), !text.isEmpty else { return nil }
        if let d = ISO8601DateFormatter().date(from: text.uppercased()) { return d }
        var parts = text.split(separator: " ").map(String.init)
        var day = calendar.startOfDay(for: now)
        var hasDay = false
        if let first = parts.first {
            switch first {
            case "today": hasDay = true
            case "tomorrow": day = calendar.date(byAdding: .day, value: 1, to: day) ?? day; hasDay = true
            case "yesterday": day = calendar.date(byAdding: .day, value: -1, to: day) ?? day; hasDay = true
            default:
                if first.hasSuffix("d"), let n = Int(first.dropLast().replacingOccurrences(of: "+", with: "")) {
                    day = calendar.date(byAdding: .day, value: n, to: day) ?? day
                    hasDay = true
                } else if first.hasSuffix("h"), let n = Int(first.dropLast().replacingOccurrences(of: "+", with: "")) {
                    return now.addingTimeInterval(Double(n) * 3600)
                }
            }
            if hasDay { parts.removeFirst() }
        }
        guard let clock = parts.first else { return hasDay ? day.addingTimeInterval(9 * 3600) : nil }
        let hm = clock.split(separator: ":").compactMap { Int($0) }
        guard let h = hm.first else { return nil }
        return day.addingTimeInterval(Double(h) * 3600 + Double(hm.count > 1 ? hm[1] : 0) * 60)
    }
}

/// Loads fixture layers from `Evals/fixtures`.
public struct FixtureLibrary: Sendable {
    let base: YTree
    let named: [String: YTree]

    public init(directory: URL) throws {
        var named: [String: YTree] = [:]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for f in files where ["yaml", "yml"].contains(f.pathExtension) {
            named[f.deletingPathExtension().lastPathComponent] = try YTree.parse(String(contentsOf: f, encoding: .utf8)) ?? .map([])
        }
        base = named["base"] ?? .map([])
        self.named = named
    }

    public func world(for c: EvalCase) throws -> EvalWorld {
        var tree = base
        for name in c.fixtures where name != "base" {
            guard let layer = named[name] else { throw CaseLoader.LoadError.invalid(file: c.file, reason: "\(c.id): unknown fixture \(name)") }
            tree = tree.merging(layer)
        }
        if let inline = c.world { tree = tree.merging(inline) }
        return EvalWorld.build(tree)
    }
}
