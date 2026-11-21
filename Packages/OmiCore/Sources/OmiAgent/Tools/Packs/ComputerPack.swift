import Foundation
import OmiComputer
import OmiLLM
import OmiMemory
import OmiPrivacy
import OmiTools

extension ToolPack {
    public static let computer: ToolPack = "computer"
}

/// Computer use (any app, multi-step): `computer.do` runs the OmiComputer agent; `screen.read` describes the front
/// window. The agent's own confirmations go through the same ConfirmationHandler as every other risky tool.
enum ComputerPack {
    static let all: [ToolDefinition] = [doTask, readScreen]
    static let notReady = "Computer control isn't set up. Turn on Accessibility for Omi in System Settings, Privacy and Security."

    /// Owner facts for form answers: the core notebook plus memories relevant to the task.
    static func facts(for task: String, _ ctx: ToolContext) async -> String {
        var parts: [String] = []
        if let store = ctx.services.memory, let all = try? await store.allActiveFacts() {
            let text = CoreNotebook.render(CoreNotebook.select(all, now: ctx.clock.now))
            if !text.isEmpty { parts.append(text) }
        }
        if let recall = ctx.services.recall,
           let items = try? await recall.recall(RecallQuery(text: task, tokenBudget: 600, limit: 10)) {
            let lines = items.filter { !$0.tentative && $0.kind == .fact }.map { "- \($0.text)" }
            let known = Set(parts.joined(separator: "\n").split(separator: "\n").map(String.init))
            let fresh = lines.filter { !known.contains($0) }
            if !fresh.isEmpty { parts.append(fresh.joined(separator: "\n")) }
        }
        if !ctx.ownerName.isEmpty, ctx.ownerName != "the owner", ctx.ownerName != "there" { parts.insert("- Name: \(ctx.ownerName)", at: 0) }
        return String(parts.joined(separator: "\n").prefix(4_000))
    }

    /// Maps an OmiComputer confirmation onto the app's confirmation card.
    static func confirmer(_ ctx: ToolContext) -> @Sendable (ComputerConfirmation) async -> Bool {
        let handler = ctx.confirmations
        return { c in
            var args = JSONObject()
            for f in c.fields { args[f.label] = .string(f.value) }
            let preview = ActionPreview(
                id: ActionPreview.actionHash(tool: "computer.do", arguments: .object(args)), tool: "computer.do", title: c.title,
                spokenPrompt: c.spoken, fields: c.fields.map { .init(label: $0.label, value: $0.value) }, risk: .risky,
                reasons: [c.reason], warnings: c.category == .pay ? ["This pays, books or buys something."] : [])
            if case .approved = await handler.confirm(preview) { return true }
            return false
        }
    }

    static func result(_ r: ComputerRunResult) -> ToolResult {
        let data: BridgeJSON = ["status": .string(r.status.rawValue), "steps": .number(Double(r.steps)), "actions": .number(Double(r.actions)),
                                "cost_inr": .number((r.costINR * 1000).rounded() / 1000), "layer": .string(r.layer.rawValue),
                                "ms": .number(Double(r.wallMs)), "from_memory": .bool(r.usedSkill)]
        switch r.status {
        case .done: return .ok(r.message, data: data)
        case .askOwner:
            return .fail("Needs the owner: \(r.message) Ask them, then call computer.do again with the answer (what's filled stays).", data: data)
        case .declined: return .ok(r.message, data: data, verified: false)
        case .cancelled: return .fail("Stopped.", data: data)
        case .blocked, .limit, .failed: return .fail(r.message, data: data)
        }
    }

    /// The installed app's real name for a spoken one. Ambiguous names go back to the model to ask; unknown names stay
    /// as said (a running helper app may still match by name on screen).
    static func resolveApp(_ spoken: String, _ ctx: ToolContext) async -> Result<String, ToolFailure> {
        let lower = spoken.lowercased()
        if ["chrome", "google chrome", "browser"].contains(lower) { return .success("Google Chrome") }
        switch await ToolKit.bundleID(for: spoken, ctx) {
        case .success(let app): return .success(app.name == app.id ? spoken : app.name)
        case .failure(let f): return f.data == .null ? .success(spoken) : .failure(f)
        }
    }

    static let doTask = ToolDefinition(
        name: "computer.do",
        description: "Do a task on the owner's screen in any app or website by looking at it and clicking/typing like a person: "
            + "fill forms (answers come from memory), click buttons, change app or System Settings options, copy between apps, "
            + "multi-step flows across apps. Last resort: only when no direct tool fits (folders and files, volume, opening apps, "
            + "Chrome profiles, music, messages, notes, reminders and mail have their own). Give the whole task in one call, in plain words. "
            + "It asks the owner itself before submit / send / pay / delete; it never types passwords or codes.",
        schema: .object([
            .init("task", .string(description: "The full task, e.g. 'fill the Google Form in my Chrome tab and submit it'")),
            .init("app", .string(description: "App to use if not the one in front, e.g. 'Slack', 'System Settings', 'Chrome'"), required: false),
            .init("chrome_profile", .string(description: "Chrome profile when it matters: 'personal', 'college', a name or email"), required: false),
            .init("url", .string(description: "Page to open first in Chrome, if the task needs a specific site"), required: false),
        ]),
        risk: .reversible, timeout: .seconds(210), pack: .computer, sideEffects: true, outputClass: .c2, untrustedOutput: true
    ) { args, ctx in
        guard let agent = ctx.services.computer else { return .fail(notReady) }
        var task = try ToolKit.required(args, "task")
        if let url = args.string("url") { task += " (start at \(url))" }
        let chrome = ChromePack.profile(args.string("chrome_profile")).map {
            ChromeTarget(directory: $0.directory, email: $0.email, name: $0.name)
        }
        var app = args.string("app")
        if chrome != nil || args.string("url") != nil {
            app = "Google Chrome"
        } else if let spoken = app {
            // "Cloud" → Claude, "my VPN" → the installed VPN app: the same fuzzy lookup as apps.open.
            switch await resolveApp(spoken, ctx) {
            case .success(let name): app = name
            case .failure(let f): return f.result
            }
        }
        if let url = args.string("url"), let chromeTools = ctx.services.chrome {
            _ = await chromeTools.openOrSearch(url, profile: ChromePack.profile(args.string("chrome_profile")))
        }
        let facts = await facts(for: task, ctx)
        let progress = ctx.progress
        let r = await agent.run(task: task, app: app, chrome: chrome, facts: facts, confirm: confirmer(ctx), progress: { line in progress(line) })
        return result(r)
    }

    static let readScreen = ToolDefinition(
        name: "screen.read",
        description: "Read what's on the owner's screen right now (the front window's text, fields and buttons). For 'what's on my "
            + "screen', 'read this', or before deciding how to help with an app.",
        schema: .object([.init("app", .string(description: "App to read if not the front one"), required: false)]),
        risk: .safe, timeout: .seconds(20), pack: .computer, outputClass: .c2, untrustedOutput: true
    ) { args, ctx in
        guard let agent = ctx.services.computer else { return .fail(notReady) }
        let r = await agent.read(app: args.string("app"))
        return r.ok ? .ok(Minimizer.screenText(r.text), data: ["layer": .string(r.layer.rawValue)], verified: r.whole) : .fail(r.text)
    }
}
