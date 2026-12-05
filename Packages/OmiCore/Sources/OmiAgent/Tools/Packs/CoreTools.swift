import Foundation
import OmiLLM
import OmiMemory
import OmiPrivacy
import OmiResolve
import OmiTools

/// Names of tools the runtime handles itself.
public enum ControlTool {
    public static let askUser = "ask_user"
    public static let reportUnsupported = "report_unsupported"
    public static let loadTools = "tools.load"
    public static let memorySave = "memory.save"

    static let all: Set<String> = [askUser, reportUnsupported, loadTools]
}

/// Shared executor helpers.
enum ToolKit {
    static func handledByRuntime(_ args: ToolArguments, _ ctx: ToolContext) async throws -> ToolResult {
        .fail("Handled by Omi itself.")
    }

    static func required(_ args: ToolArguments, _ key: String) throws -> String {
        guard let v = args.string(key) else { throw ToolError.badArguments("missing \(key)") }
        return v
    }

    /// Resolves an app name ("vs code", "slack") or bundle ID to a bundle ID.
    static func bundleID(for query: String, _ ctx: ToolContext) async -> Result<(id: String, name: String), ToolFailure> {
        if let resolver = await ctx.services.apps?() {
            switch resolver.resolve(query) {
            case .pick(let s): return .success((s.candidate.id, s.candidate.name))
            case .ask(let choices, let question):
                return .failure(ToolFailure(question, data: .array(choices.map { .string($0.candidate.name) })))
            case .notFound(let message):
                if query.contains(".") && !query.contains(" ") { return .success((query, query)) }
                return .failure(ToolFailure(message))
            }
        }
        if query.contains(".") && !query.contains(" ") { return .success((query, query)) }
        return .failure(ToolFailure("I can't look up apps right now."))
    }

    static func date(_ text: String?, timeZone: TimeZone = TimeZone(identifier: "Asia/Kolkata") ?? .current) -> Date? {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: text) { return d }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: text) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        for format in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            f.dateFormat = format
            if let d = f.date(from: text) { return d }
        }
        return nil
    }

    static func iso(_ date: Date?) -> BridgeJSON {
        guard let date else { return .null }
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(identifier: "Asia/Kolkata")
        return .string(f.string(from: date))
    }
}

/// A short failure message (and optional data) for the model.
struct ToolFailure: Error {
    let message: String
    let data: BridgeJSON
    init(_ message: String, data: BridgeJSON = .null) {
        self.message = message
        self.data = data
    }
    var result: ToolResult { .fail(message, data: data) }
}

/// Always-present tools (Step 13.4 core).
enum CoreTools {
    /// Every pack the model can load (kept in sync with the registry by a test).
    static let loadablePacks = ["system", "apps", "files", "shell", "dev", "spotify", "notes", "reminders", "gmail", "mail", "calendar",
                                "whatsapp", "chrome", "timeline", "meetings", "shortcuts", "watch", "computer", "teach"]
    static let packGuide = "system (volume: set or read, battery, screenshot, dark mode, open a System Settings page), "
        + "apps (quit, hide, arrange windows, open Zoom/Meet/Slack links), teach (watch me / done: learn a task by showing, run saved skills), "
        + "files (create a folder, rename, open, show in Finder, move, trash), "
        + "shell (terminal: git, disk space, ports, processes, versions), "
        + "dev (hand coding work to Claude Code, Codex or OpenCode in a Terminal window), "
        + "spotify, notes (Apple Notes), reminders (Apple Reminders list: 'remind me', to-dos; 'remember that…' is memory.save, not a reminder), gmail (inbox, send), "
        + "mail (the Apple Mail app, only when the owner says Apple Mail or Gmail isn't connected), calendar (agenda, create events, join the next meeting), "
        + "watch (remind me at a time, tell me when someone replies or a build finishes), "
        + "whatsapp (unread, read a chat, send, reply, call), "
        + "chrome (profiles, a new window in a profile or incognito, read the page, switch tabs, YouTube, video controls), "
        + "timeline (apps/pages/files used earlier, clipboard history), meetings (recorded meeting notes), "
        + "shortcuts (run the owner's Apple Shortcuts), "
        + "computer (last resort, when no tool above fits: do anything on screen in any app: forms, buttons, settings; read the screen)."

    static let all: [ToolDefinition] = [memorySearch, memorySave, memoryForget, askUser, reportUnsupported, loadTools, webSearch]

    /// Fresh facts from the web (news, weather, prices, scores, anything after your training). Server-side: free
    /// sources first, then Google; cached. Not for opening a site (web.open_or_search does that).
    static let webSearch = ToolDefinition(
        name: "web.search",
        description: "Look up fresh facts to answer a question yourself: news, weather, prices, scores, rates, recent events. Answer from the results in one short line and name the source. When the owner says \"search for…\", \"google…\" or \"look up… in Chrome\", they want to see results: use web.open_or_search instead.",
        schema: .object([
            .init("query", .string(description: "Search words, e.g. 'weather Delhi today'")),
            .init("kind", .string(enumValues: ["auto", "news", "weather", "facts", "fx"]), required: false),
        ]),
        risk: .safe, timeout: .seconds(12), pack: .core, outputClass: .c2, untrustedOutput: true
    ) { args, ctx in
        let query = try ToolKit.required(args, "query")
        guard let search = ctx.services.webSearch else { return .fail("Web search isn't available right now.") }
        do {
            return .ok(try await search(query, args.string("kind")))
        } catch {
            return .fail("Web search didn't answer. Try again in a moment.")
        }
    }

    /// Chat turns (C1) see only these three, with short descriptions: the executors are the same tools by name.
    static let chatSpecs: [ToolSpec] = [
        ToolSpec(
            name: "memory.search", description: "Search what you remember about the owner, their people, plans and past chats.",
            schema: .object([.init("query", .string(description: "What to look for"))])),
        ToolSpec(
            name: ControlTool.reportUnsupported, description: "Omi has no tool for this. Call it right away.",
            schema: .object([
                .init("feature", .string(description: "Short noun phrase, e.g. 'setting alarms'")),
                .init("message", .string(description: "One short line to say, in the reply language"), required: false),
            ])),
        ToolSpec(
            name: "web.search", description: "Fresh facts from the web.",
            schema: .object([.init("query", .string())])),
        ToolSpec(
            name: ControlTool.loadTools, description: "Load tools to act for the owner.",
            schema: .object([.init("pack", .string(enumValues: loadablePacks))])),
    ]

    static let memorySearch = ToolDefinition(
        name: "memory.search",
        description: "Search what Omi remembers about the owner, their people, projects, plans and past conversations "
            + "(including what the owner said before: \"what did I say about…\").",
        schema: .object([
            .init("query", .string(description: "What to look for")),
            .init("kinds", .array(items: .string(enumValues: ["fact", "episode", "open_loop", "turn"])), required: false),
        ]),
        risk: .safe, pack: .core, outputClass: .c2
    ) { args, ctx in
        let query = try ToolKit.required(args, "query")
        let kinds = Set(args.strings("kinds"))
        if let recall = ctx.services.recall {
            let items = try await recall.recall(
                RecallQuery(text: query, tokenBudget: 1_500, limit: 12, now: ctx.clock.now, includeTurns: true))
                .filter { kinds.isEmpty || kinds.contains($0.kind == .openLoop ? "open_loop" : $0.kind.rawValue) }
            let data = BridgeJSON.array(items.map { item -> BridgeJSON in
                ["kind": .string(item.kind.rawValue), "id": .string(item.id), "text": .string(item.text),
                 "date": ToolKit.iso(item.date), "tentative": .bool(item.tentative)]
            })
            return .ok(items.isEmpty ? "Nothing found in memory." : "Found \(items.count) memories.", data: data)
        }
        guard let store = ctx.services.memory else { return .fail("Memory isn't available yet.") }
        let facts = try await store.searchFacts(query, limit: 10)
        let data = BridgeJSON.array(facts.map { pair -> BridgeJSON in
            let f = pair.0
            return ["kind": "fact", "id": .string(String(f.id)), "text": .string(f.text), "tentative": .bool(f.tentative)]
        })
        return .ok(facts.isEmpty ? "Nothing found in memory." : "Found \(facts.count) memories.", data: data)
    }

    static let memorySave = ToolDefinition(
        name: ControlTool.memorySave,
        description: "Remember something the owner asked you to remember. Use a short standalone sentence.",
        schema: .object([
            .init("text", .string(description: "The fact, as a standalone English sentence; names spelled as the owner said them")),
            .init("kind", .string(enumValues: FactType.allCases.map(\.rawValue)), required: false),
            .init("sensitivity", .string(enumValues: ["normal", "personal", "sensitive"]), required: false),
        ]),
        risk: .reversible, pack: .core, outputClass: .c2
    ) { args, ctx in
        let text = try ToolKit.required(args, "text")
        if SecretScanner.containsSecret(text) { return .fail("That looks like a secret, so I won't store it.") }
        guard let store = ctx.services.memory else { return .fail("Memory isn't available yet.") }
        let type = args.string("kind").flatMap(FactType.init(rawValue:)).flatMap { $0 == .other ? nil : $0 }
            ?? savedFactType(text)
        let sensitivity = args.string("sensitivity").flatMap(FactSensitivity.init(rawValue:)) ?? .normal
        // Saying the same thing twice confirms it instead of storing a copy.
        let key = WritePolicy.norm(text)
        if let same = try await store.searchFacts(text, limit: 5).map(\.0).first(where: { WritePolicy.norm($0.text) == key }) {
            try await store.reinforce(same.id)
            ctx.services.recall?.noteWrite()
            return ToolResult.result(ok: true, summary: "Got it.", data: ["id": .number(Double(same.id))], verification: .verified, undo: nil)
        }
        let draft = FactDraft(
            subject: nil, predicate: Fact.ownerSavedPredicate, object: nil, text: text, type: type, sensitivity: sensitivity,
            confidence: 1.0, importance: 0.8)
        let id = try await store.insertFact(draft, tentative: false)
        let stored = try await store.fact(id) != nil
        ctx.services.recall?.noteWrite()
        return ToolResult.result(
            ok: true, summary: "Got it.", data: ["id": .number(Double(id))],
            verification: stored ? .verified : .unverified("not found after saving"), undo: nil)
    }

    /// Type for a fact the owner asked to remember when the model gave none: about a person, or a preference.
    static func savedFactType(_ text: String) -> FactType {
        let lower = " " + text.lowercased() + " "
        let personCues = [" is my ", " are my ", "'s birthday", "’s birthday", " my sister", " my brother", " my mom", " my mother",
                          " my dad", " my father", " my wife", " my husband", " my friend", " my manager", " my boss", " my son",
                          " my daughter", " my wife's", " phone number"]
        return personCues.contains(where: lower.contains) ? .personInfo : .preference
    }

    static let memoryForget = ToolDefinition(
        name: "memory.forget",
        description: "Forget a memory. Call it straight away with the owner's words as the description (no search first); an id works too.",
        schema: .object([.init("query", .string(description: "Memory id or a description of it"))]),
        risk: .reversible, pack: .core, outputClass: .c2
    ) { args, ctx in
        let query = try ToolKit.required(args, "query")
        guard let store = ctx.services.memory else { return .fail("Memory isn't available yet.") }
        let target: Fact?
        if let id = Int64(query) {
            target = try await store.fact(id)
        } else {
            target = try await store.searchFacts(query, limit: 1).first?.0
        }
        guard let target else { return .fail("I couldn't find that memory.") }
        try await store.forget(target.id)
        return .ok("Forgotten.", data: ["id": .number(Double(target.id)), "text": .string(target.text)])
    }

    static let askUser = ToolDefinition(
        name: ControlTool.askUser,
        description: "Ask the owner one short question with 2–3 concrete options, only after a tool result showed a real "
            + "ambiguity (two chats, files or events that both fit). Never to check a contact, message or call type before "
            + "trying: tools resolve names themselves and the app confirms risky actions.",
        schema: .object([
            .init("question", .string(description: "One short question")),
            .init("options", .array(items: .string(), minItems: 2, maxItems: 3)),
        ]),
        risk: .safe, pack: .core, execute: ToolKit.handledByRuntime)

    static let reportUnsupported = ToolDefinition(
        name: ControlTool.reportUnsupported,
        description: "Say honestly that Omi can't do something yet (no tool for it), with the closest thing it can do. "
            + "Call it right away; don't open websites or apps as a workaround unless the owner asks.",
        schema: .object([
            .init("feature", .string(description: "What the owner wanted, as a short noun phrase, e.g. 'setting alarms'")),
            .init("closest", .string(description: "The closest thing Omi can do, as a short verb phrase, e.g. 'add a calendar reminder'"),
                  required: false),
            .init("message", .string(description: "What to say: one short line (max 20 words) in the reply language, e.g. "
                + "'I can't set alarms yet, but I can add a calendar reminder.' / 'अलार्म अभी सेट नहीं हो सकता, कैलेंडर रिमाइंडर लगा दूँ?'"),
                  required: false),
        ]),
        risk: .safe, pack: .core, execute: ToolKit.handledByRuntime)

    static let loadTools = makeLoadTools(extra: [])

    /// `tools.load` with connector packs added (Notion, Linear…) after the built-in ones. With the tool index on
    /// (`builtIn: false`) built-in tools are called by name, so only connected apps are offered: listing every
    /// built-in pack made the model load packs it already had.
    static func makeLoadTools(extra: [DynamicPack], builtIn: Bool = true) -> ToolDefinition {
        let connected = extra.map(\.guide).joined(separator: ", ")
        let guide = !builtIn ? connected : extra.isEmpty ? packGuide : packGuide + " Connected apps: " + connected + "."
        return ToolDefinition(
            name: ControlTool.loadTools,
            description: builtIn ? "Load another pack of tools (only if the tool you need isn't listed already): " + guide
                : "Load a connected app's tools (built-in tools are called by name, never loaded): " + guide + ".",
            schema: .object([.init("pack", .string(enumValues: (builtIn ? loadablePacks : []) + extra.map(\.pack.rawValue)))]),
            risk: .safe, pack: .core, execute: ToolKit.handledByRuntime)
    }
}
