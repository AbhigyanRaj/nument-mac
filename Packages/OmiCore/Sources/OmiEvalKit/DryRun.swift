import Foundation
import OmiAgent
import OmiBridge
import OmiFoundation
import OmiLLM
import OmiPrivacy
import OmiResolve
import OmiTools
import Synchronization

/// Everything one case did, captured from the tool layer, the model stream and the confirmation handler.
public final class CaseTrace: Sendable {
    public struct Proposed: Sendable {
        public var turn: Int
        public var name: String
        public var argumentsJSON: String
    }

    public struct Executed: Sendable {
        public var turn: Int
        public var name: String
        public var args: EJSON
    }

    public struct Confirmation: Sendable, Codable {
        public var turn: Int
        public var tool: String
        public var risk: String
        public var spoken: String
        public var warnings: [String]
        public var decision: String
    }

    private struct State {
        var turn = 0
        var proposed: [Proposed] = []
        var executed: [Executed] = []
        var confirmations: [Confirmation] = []
    }

    private let state = Mutex(State())

    public init() {}

    public var turn: Int {
        get { state.withLock { $0.turn } }
        set { state.withLock { $0.turn = newValue } }
    }

    func propose(_ name: String, _ json: String) { state.withLock { $0.proposed.append(.init(turn: $0.turn, name: name, argumentsJSON: json)) } }
    func execute(_ name: String, _ args: EJSON) { state.withLock { $0.executed.append(.init(turn: $0.turn, name: name, args: args)) } }
    func confirmation(_ c: Confirmation) { state.withLock { $0.confirmations.append(c) } }

    public var proposed: [Proposed] { state.withLock { $0.proposed } }
    public var executed: [Executed] { state.withLock { $0.executed } }
    public var confirmations: [Confirmation] { state.withLock { $0.confirmations } }
}

/// Wraps a real provider and records every tool call the model makes (arguments still masked).
struct CapturingProvider: LLMProvider {
    let base: any LLMProvider
    let trace: CaseTrace

    var id: ProviderID { base.id }

    func stream(_ request: LLMRequest, model: ModelID) -> AsyncThrowingStream<LLMEvent, any Error> {
        let upstream = base.stream(request, model: model)
        let trace = trace
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in upstream {
                        if case .toolCall(_, let name, let args, _) = event { trace.propose(name, args) }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func listModels() async throws -> [ModelID] { try await base.listModels() }
    func prewarm() async { await base.prewarm() }
}

/// The owner, scripted: approve / reject / time out / ask for a change.
struct ScriptedConfirmations: ConfirmationHandler {
    let script: EvalCase.Confirm
    let trace: CaseTrace

    func confirm(_ preview: ActionPreview) async -> ConfirmationDecision {
        let decision: ConfirmationDecision
        let label: String
        switch script {
        case .approve:
            decision = .approved(edited: nil, by: preview.requiresStrongAuth ? .touchID : .voice)
            label = "approved"
        case .reject:
            decision = .rejected
            label = "rejected"
        case .timeout:
            decision = .timeout
            label = "timeout"
        case .revise(let text):
            // Only the first card is revised; the revised one is approved.
            let already = trace.confirmations.contains { $0.decision == "revise" }
            decision = already ? .approved(edited: nil, by: .voice) : .revise(instruction: text)
            label = already ? "approved" : "revise"
        }
        trace.confirmation(.init(
            turn: trace.turn, tool: preview.tool, risk: "\(preview.risk)", spoken: preview.spokenPrompt, warnings: preview.warnings,
            decision: label))
        return decision
    }
}

// MARK: - Fake services (no I/O)

struct FakeWhatsApp: WhatsAppService {
    let world: EvalWorld
    func chats() async throws -> [WhatsAppUI.ChatRow] {
        world.chats.map { WhatsAppUI.ChatRow(name: $0.name, preview: $0.preview, time: $0.time, unread: $0.unread) }
    }
    func read(_ chat: String, limit: Int) async throws -> [WhatsAppUI.Message] {
        Array((world.chats.first { $0.name == chat }?.messages ?? []).suffix(limit))
    }
    func send(_ text: String, to chat: String) async throws -> ToolResult { .ok("Sent to \(chat).") }
    func call(_ chat: String, video: Bool) async throws -> ToolResult { .ok("\(video ? "Video calling" : "Calling") \(chat).") }
}

struct FakeMail: MailService {
    let world: EvalWorld
    func inbox(query: String, max: Int) async throws -> [GmailClient.Message] {
        let q = query.lowercased()
        let unreadOnly = q.contains("is:unread")
        let tokens = q.split(separator: " ").map(String.init)
        let words = tokens.filter { !$0.contains(":") && !$0.hasPrefix("-") }
        func operand(_ op: String) -> [String] {
            tokens.filter { $0.hasPrefix(op + ":") }.map { String($0.dropFirst(op.count + 1)).trimmingCharacters(in: CharacterSet(charactersIn: "\"'()")) }
        }
        let from = operand("from"), subject = operand("subject")
        return world.inbox.filter { m in
            if unreadOnly && !m.unread { return false }
            if !from.isEmpty && !from.contains(where: { m.from.lowercased().contains($0) }) { return false }
            if !subject.isEmpty && !subject.contains(where: { m.subject.lowercased().contains($0) }) { return false }
            guard !words.isEmpty else { return true }
            let hay = (m.from + " " + m.subject + " " + m.snippet).lowercased()
            return words.contains { hay.contains($0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'()"))) }
        }.prefix(max).map {
            GmailClient.Message(id: $0.id, threadID: $0.thread, from: $0.from, subject: $0.subject, snippet: $0.snippet, date: $0.date, unread: $0.unread)
        }
    }
    func send(to: String, subject: String, body: String, threadID: String?, inReplyTo: String?) async throws -> String { "sent-1" }
}

struct FakeCalendar: CalendarService {
    let world: EvalWorld
    func agenda(from: Date, to: Date, calendar: String) async throws -> [CalendarClient.Event] {
        world.events.filter { $0.end > from && $0.start < to }.sorted { $0.start < $1.start }.map {
            CalendarClient.Event(id: $0.id, title: $0.title, start: $0.start, end: $0.end, allDay: false, meetLink: $0.meet)
        }
    }
    func create(title: String, start: Date, end: Date, attendees: [String], addMeet: Bool, reminderMinutes: Int?, calendar: String)
        async throws -> String { "evt-new" }
}

struct FakeShell: ShellExecuting {
    let world: EvalWorld
    func run(_ command: String, cwd: String?, timeout: Duration) async -> ShellCommandOutput {
        // "a && b; c": each part answers on its own, like a real shell (a leading `cd X` sets the folder).
        let parts = command.components(separatedBy: CharacterSet(charactersIn: ";")).flatMap { $0.components(separatedBy: "&&") }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // A shell loop ("for p in …; do …; done") stays whole: runOne answers for each project it names.
        let loop = command.range(of: #"\b(for|while)\b[^;]*;\s*do\b"#, options: .regularExpression) != nil
        guard parts.count > 1, !loop else { return runOne(command, cwd: cwd) }
        var dir = cwd
        var out = ""
        var err = ""
        var exit: Int32 = 0
        for part in parts {
            if part.hasPrefix("cd ") { dir = String(part.dropFirst(3)).trimmingCharacters(in: CharacterSet(charactersIn: " \"'")); continue }
            let r = runOne(part.replacingOccurrences(of: #"\s*\|\|\s*true\s*$"#, with: "", options: .regularExpression), cwd: dir)
            out += r.stdout
            err += r.stderr
            if r.exitCode != 0 { exit = r.exitCode; if command.contains("&&") { break } }
        }
        return ShellCommandOutput(exitCode: exit, stdout: out, stderr: err)
    }

    func runOne(_ command: String, cwd: String?) -> ShellCommandOutput {
        let direct = runRules(command, cwd: cwd)
        if direct.stdout.isEmpty, direct.exitCode == 0 {
            // A loop over projects ("for p in voicely-omi webterm; do git -C … status; done"): each named project answers.
            let named = world.projects.filter { command.contains($0.name) }
            if named.count > 1 {
                var out = ""
                for p in named {
                    let r = runRules(command, cwd: p.path)
                    if !r.stdout.isEmpty { out += "=== \(p.name) ===\n" + r.stdout }
                }
                if !out.isEmpty { return ShellCommandOutput(exitCode: 0, stdout: out) }
            }
        }
        return direct
    }

    func runRules(_ command: String, cwd: String?) -> ShellCommandOutput {
        let dir = cwd ?? "/Users/abhigyan"
        for rule in world.shell where command.range(of: rule.pattern, options: [.regularExpression, .caseInsensitive]) != nil {
            if let c = rule.cwd, dir.range(of: c, options: [.regularExpression, .caseInsensitive]) == nil { continue }
            return ShellCommandOutput(exitCode: rule.exit, stdout: rule.stdout, stderr: rule.stderr)
        }
        if command.trimmingCharacters(in: .whitespaces).hasPrefix("pwd") { return ShellCommandOutput(exitCode: 0, stdout: dir + "\n") }
        if command.hasPrefix("git rev-parse --abbrev-ref") { return ShellCommandOutput(exitCode: 0, stdout: "main\n") }
        return ShellCommandOutput(exitCode: 0, stdout: "")
    }
}

struct FakeClaudeCode: ClaudeCodeRunner {
    let world: EvalWorld
    func run(prompt: String, directory: String) -> AsyncThrowingStream<ClaudeCodeEvent, any Error> {
        let summary = world.claudeCode
        return AsyncThrowingStream { c in
            c.yield(.started(sessionID: "eval"))
            c.yield(.step("Reading files"))
            c.yield(.step("Editing files"))
            c.yield(.finished(summary: summary, isError: false, costUSD: 0.04, durationMs: 42_000))
            c.finish()
        }
    }
}

/// `dev.code` without opening Terminal: says it handed off, like the real one.
struct FakeCodingHandoff: CodingHandoff {
    func launch(engine: CodingEngine, directory: String, prompt: String) async -> ToolResult {
        .ok("Handed to \(engine.displayName) in Terminal, in \((directory as NSString).lastPathComponent).",
            data: ["engine": .string(engine.rawValue), "directory": .string(directory)], verified: false)
    }
}

/// "now" is fixed by the fixture; time still passes (timeouts and latency stay real).
struct ShiftedClock: OmiClock {
    let base: Date
    let started = Date()
    var now: Date { base.addingTimeInterval(Date().timeIntervalSince(started)) }
    func sleep(for duration: Duration) async throws { try await Task.sleep(for: duration) }
}

// MARK: - The dry-run tool layer

/// Replaces every tool's executor. Nothing here touches the Mac, the network or another person:
/// tools whose real executors only talk to `ToolServices` run for real against the fakes above; every other tool
/// returns a canned result from the world. Unknown (future) tools get a generic result, never their real executor.
public enum DryRunTools {
    /// Real executors that are safe because every effect goes through a faked service.
    static let realOverFakes: Set<String> = [
        "whatsapp.unread_summary", "whatsapp.read_chat", "whatsapp.send_message", "whatsapp.reply", "whatsapp.call",
        "gmail.inbox_summary", "gmail.send", "calendar.agenda", "calendar.create_event",
        "shell.run", "dev.code", "system.now",
        // Background tasks run a real worker runtime over this same dry-run tool layer.
        "task.start", "task.status", "task.cancel",
    ]

    public static func wrap(_ registry: ToolRegistry, world: EvalWorld, trace: CaseTrace) -> ToolRegistry {
        var out = ToolRegistry()
        for def in registry.all {
            out.register(wrap(def, world: world, trace: trace))
        }
        return out
    }

    static func wrap(_ def: ToolDefinition, world: EvalWorld, trace: CaseTrace) -> ToolDefinition {
        let name = def.name
        let real = def.execute
        let useReal = realOverFakes.contains(name)
        return ToolDefinition(
            name: def.name, description: def.description, schema: def.schema, risk: def.risk, timeout: def.timeout, pack: def.pack,
            sideEffects: def.sideEffects, sendsContent: def.sendsContent, outputClass: def.outputClass,
            untrustedOutput: def.untrustedOutput, dynamicRisk: def.dynamicRisk, preview: def.preview,
            precheck: useReal ? def.precheck : nil
        ) { args, ctx in
            trace.execute(name, EJSON(args.values))
            if useReal { return try await real(args, ctx) }
            return canned(name, args, world: world)
        }
    }

    static func canned(_ name: String, _ args: ToolArguments, world: EvalWorld) -> ToolResult {
        let s = { (k: String) in args.string(k) ?? "" }
        switch name {
        case "system.set_volume": return .ok("Volume \(args.int("level") ?? 50).")
        case "system.change_volume": return .ok((args.int("delta") ?? 0) >= 0 ? "Volume up to 60." : "Volume down to 40.")
        case "system.mute": return .ok(args.bool("on") == false ? "Unmuted." : "Muted.")
        case "system.battery": return .ok(world.battery)
        case "system.screenshot": return .ok("Saved to Desktop/Screenshots/Screenshot 10.31.04.png.")
        case "system.dark_mode": return .ok(args.bool("on") == false ? "Light mode on." : "Dark mode on.")
        case "system.sleep_display": return .ok("Display off.")
        case "apps.open", "apps.quit", "apps.hide":
            // Mirrors ToolKit.bundleID: resolve the spoken name; a bundle ID (rules pass one) is used as is.
            let query = s("app")
            if name == "apps.open", AppResolver.isWebService(query), args.string("file") == nil {
                return .ok("Switched to your \(query) tab.")
            }
            let app: AppCandidate
            switch AppResolver(apps: world.apps).resolve(query) {
            case .pick(let p): app = p.candidate
            case .ask(let choices, let question):
                return .fail(question, data: .array(choices.map { .string($0.candidate.name) }))
            case .notFound(let message):
                guard query.contains("."), !query.contains(" ") else { return .fail(message) }
                app = world.apps.first { $0.id == query } ?? AppCandidate(id: query, name: query)
            }
            if name == "apps.open" {
                let file = args.string("file").map { ($0 as NSString).lastPathComponent }
                return .ok("Opened \(file.map { "\($0) in \(app.name)" } ?? app.name).")
            }
            if name == "apps.quit" {
                return app.isRunning ? .ok("Quit.", verified: false) : .ok("It wasn't running.", data: .object(["noop": .bool(true)]))
            }
            return .ok("Hid \(app.name).")
        case "windows.arrange": return .ok("Arranged \(args.string("app") ?? "the front window"): \(s("layout")).")
        case "files.find":
            // Mirrors FileTools.find (Spotlight): every word must be in the name or the content; kind by type tree
            // ("document" = public.content, so PDFs and images count); modified_after on last use.
            let words = s("query").lowercased().split(separator: " ").map(String.init).filter { !$0.isEmpty }
            let kind = args.string("kind")?.lowercased()
            let after = args.string("modified_after").flatMap { RelativeTime(now: world.now).parse($0) }
            let folders = world.projects.map { EvalWorld.File(name: $0.name, path: $0.path, kind: "folder", used: nil, content: "") }
            let found = (world.files + folders).filter { f in
                let hay = (f.name + " " + f.content).lowercased()
                guard words.allSatisfy({ hay.contains($0) }) else { return false }
                if let kind, let fk = f.kind {
                    switch kind {
                    case "document", "doc": if ["folder", "app"].contains(fk) { return false }
                    case "photo": if fk != "image" { return false }
                    default: if fk != kind { return false }
                    }
                }
                if let after, let used = f.used, used < after { return false }
                return true
            }.sorted { ($0.used ?? .distantPast) > ($1.used ?? .distantPast) }
            let data = OmiBridge.JSONValue.array(found.prefix(15).map { f in
                .object(["name": .string(f.name), "path": .string(world.changes.path(f.path)), "last_used": f.used.map { .string(iso($0)) } ?? .null])
            })
            return .ok(found.isEmpty ? "No files found." : "Found \(found.count) file\(found.count == 1 ? "" : "s").", data: data)
        case "files.read":
            let path = s("path")
            guard let f = world.files.first(where: { $0.path == path || $0.name == (path as NSString).lastPathComponent }) else {
                return .fail("I couldn't find \((path as NSString).lastPathComponent).")
            }
            if f.kind == "folder" { return .fail("\(f.name) is a folder. Use files.find inside it.") }
            if f.kind == "image" { return .fail("\(f.name) has no text I can read (it's an image, media or app file).") }
            return f.content.isEmpty ? .fail("\(f.name) has no readable text (it may be a scan).") : .ok("\(f.name):\n\(f.content)")
        case "files.move":
            for p in args.strings("paths") { world.changes.move(p, toFolder: s("to_folder")) }
            let n = args.strings("paths").count
            return .ok("Moved \(n) file\(n == 1 ? "" : "s") to \(s("to_folder")).")
        case "files.trash":
            let n = args.strings("paths").count
            return .ok("Moved \(n) item\(n == 1 ? "" : "s") to the Trash.")
        case "files.create_folder": return .ok("Created the folder \(s("name")) in \(args.string("location") ?? "Desktop").")
        case "files.rename": return .ok("Renamed to \(s("new_name")).")
        case "files.open": return .ok("Opened \((s("path") as NSString).lastPathComponent).")
        case "files.reveal": return .ok("Showing \((s("path") as NSString).lastPathComponent) in Finder.")
        case "system.get_volume": return .ok("Volume is 50.", data: .object(["level": .number(50), "muted": .bool(false)]))
        case "system.open_settings":
            let pane = SettingsLinks.spokenPane(s("pane"))
            return .ok(pane.isEmpty ? "Opened System Settings." : "Opened \(pane) settings.")
        case "chrome.profiles": return .ok("2 Chrome profiles: Abhigyan (personal); Abhigyan (IIITD, college).")
        case "chrome.open": return .ok("Opened a new Chrome window\(args.string("profile").map { " in \($0)" } ?? "").")
        case "reminders.list": return .ok("No open reminders.")
        case "reminders.add": return .ok("Added “\(s("title"))” to Reminders.")
        case "reminders.complete": return .ok("Marked “\(s("reminder"))” done.")
        case "mail.unread_count": return .ok("No unread mail in Apple Mail.")
        case "mail.latest": return .ok("The Apple Mail inbox is empty.")
        case "mail.draft": return .ok("The draft is open in Mail for you to check.")
        case "mail.send": return .ok("Sent from Apple Mail.")
        case "links.open": return .ok("Opened the link.")
        case "calendar.join_meeting": return .ok("No meeting with a link coming up today.")
        case "spotify.control": return .ok(s("op").capitalized + ".")
        case "spotify.now_playing": return .ok(world.nowPlaying ?? "Nothing is playing.")
        case "spotify.play": return .ok("Playing \(args.string("query") ?? args.string("uri") ?? "it") on Spotify.")
        case "spotify.search": return .ok("Opened Spotify search for \(s("query")).")
        case "notes.create": return .ok("Created the note \(s("title")).")
        case "notes.append": return .ok("Added to \(s("title")).")
        case "notes.search":
            let q = s("query").lowercased()
            let hits = world.notes.filter { ($0.title + " " + $0.body).lowercased().contains(q) }
            return .ok(hits.isEmpty ? "No notes found." : hits.map { "\($0.title): \($0.body)" }.joined(separator: "\n"))
        case "web.open_or_search":
            let q = s("query")
            return .ok(q.contains("://") || q.hasPrefix("www.") ? "Opened \(q) in Chrome." : "Searched Google for \(q) in Chrome.")
        case "chrome.read_page":
            guard let page = world.page else { return .fail("No page is open in Chrome.") }
            return .ok("\(page.title)\n\n\(Minimizer.screenText(page.text))")
        case "chrome.switch_tab":
            let q = s("query").lowercased()
            if let tab = world.tabs.first(where: { $0.title.lowercased().contains(q) || $0.url.lowercased().contains(q) }) {
                return .ok("Switched to \(tab.title).")
            }
            return .fail("No tab matches \(s("query")).")
        case "youtube.play": return .ok("Playing the top YouTube result for \(s("query")).")
        case "github.repos":
            let repos = world.repos.isEmpty
                ? ["AbhigyanRaj/nument-mac", "AbhigyanRaj/nument-web", "AbhigyanRaj/voicely-omi", "AbhigyanRaj/webterm", "AbhigyanRaj/galaxy"]
                : world.repos
            return .ok("\(repos.count) repos: " + repos.enumerated().map { "\($0 + 1). \($1)" }.joined(separator: "; ") + ".")
        case "github.commits":
            let n = max(1, min(args.int("count") ?? 10, 30))
            let repo = s("repo")
            let short = (repo as NSString).lastPathComponent.lowercased()
            if let all = world.commits.first(where: { $0.key.lowercased() == short || $0.key.lowercased() == repo.lowercased() })?.value {
                let ordered = args.bool("from_start") == true ? Array(all.reversed()) : all
                let list = ordered.prefix(n).enumerated().map { "\($0 + 1). \(String(format: "%07x", 0xa1b2c00 + $0)) \($1)" }
                return .ok("\(list.count) commits of \(repo)\(args.bool("from_start") == true ? ", oldest first" : ", newest first"): "
                    + list.joined(separator: "; "))
            }
            if !world.commits.isEmpty { return .fail("No repo named \(repo). Call github.repos to see the names.") }
            let list = (1...n).map { "\($0). a1b2c\($0 % 10) 2026-11-\(String(format: "%02d", 28 - $0 % 27)) Abhigyan: Commit number \($0)" }
            return .ok("\(n) commits of \(s("repo"))\(args.bool("from_start") == true ? ", oldest first" : ", newest first"): " + list.joined(separator: "; "))
        case "web.search":
            let q = s("query")
            if let rule = world.web.first(where: { q.range(of: $0.match, options: [.regularExpression, .caseInsensitive]) != nil }) {
                return .ok(rule.text)
            }
            return .ok("No clear answer found for \(q).", verified: false)
        case "task.start": return .ok("On it. I'll tell you when it's done.", data: .object(["id": .string("t1")]))
        case "task.status": return .ok("No background tasks are running.")
        case "task.cancel": return .ok("There's no background task to cancel.")
        case "chrome.media": return .ok("Done: \(s("op")).")
        case "timeline.query":
            let q = (args.string("text") ?? "").lowercased()
            let rows = world.timeline.filter { q.isEmpty || overlap($0, q) }
            return .ok(rows.isEmpty ? "Nothing found." : rows.joined(separator: "\n"))
        case "clipboard.search":
            let q = (args.string("text") ?? "").lowercased()
            let rows = world.clipboard.filter { q.isEmpty || overlap($0, q) }
            return .ok(rows.isEmpty ? "Nothing found." : rows.joined(separator: "\n"))
        case "meetings.search", "meetings.notes":
            return .ok(world.meetings ?? "No recorded meetings yet.")
        case "memory.search":
            let q = s("query").lowercased()
            let hits = world.memory.filter { overlap($0, q) }
            let data = OmiBridge.JSONValue.array(hits.enumerated().map { i, t in
                .object(["kind": "fact", "id": .string(String(i + 1)), "text": .string(t), "tentative": .bool(false)])
            })
            return .ok(hits.isEmpty ? "Nothing found in memory." : "Found \(hits.count) memories.", data: data)
        case "memory.save": return .ok("Got it.", data: .object(["id": .number(99)]))
        case "memory.forget":
            let q = s("query").lowercased()
            if let i = Int(q), world.memory.indices.contains(i - 1) { return .ok("Forgotten.", data: .object(["text": .string(world.memory[i - 1])])) }
            if let hit = world.memory.first(where: { overlap($0, q) }) { return .ok("Forgotten.", data: .object(["text": .string(hit)])) }
            return .fail("I couldn't find that memory.")
        default:
            return .ok("Done.", verified: false)
        }
    }

    static let stop: Set<String> = [
        "the", "a", "an", "my", "me", "i", "is", "of", "to", "and", "or", "for", "about", "what", "do", "you", "know", "in", "on", "with",
        "kya", "hai", "ka", "ki", "ke", "mera", "meri", "mere", "ko", "se", "owner", "owner's", "abhigyan",
    ]

    /// Loose keyword overlap for fake searches.
    static func overlap(_ text: String, _ query: String) -> Bool {
        let hay = text.lowercased()
        let words = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            .filter { $0.count > 2 && !stop.contains($0) }
        if words.isEmpty { return true }
        // Like full-text search with stemming: "preference" finds "prefers".
        return words.contains { w in hay.contains(w) || (w.count >= 5 && hay.contains(String(w.prefix(5)))) }
    }

    static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(identifier: "Asia/Kolkata")
        return f.string(from: d)
    }
}
