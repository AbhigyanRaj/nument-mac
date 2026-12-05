import Foundation
import OmiFoundation
import OmiLLM
import OmiTools

extension ToolPack {
    /// Teach once by showing (`teach.*`) and running taught skills (`skill.run`).
    public static let teach: ToolPack = "teach"
}

/// What the teach tools use, set once by the app: where skills live (nil = off), the recorder, and the tools a skill
/// may run (defaults to the standard catalog). Local only: recordings and skills never leave the Mac.
public enum TeachSetup {
    struct State: Sendable {
        var book: SkillBook?
        var recorder: (any TeachRecording)?
        var registry: (@Sendable () -> ToolRegistry)?
    }
    static let state = Mutex(State())

    public static func install(book: SkillBook?, recorder: (any TeachRecording)?, registry: (@Sendable () -> ToolRegistry)? = nil) {
        state.withLock { $0 = State(book: book, recorder: recorder, registry: registry) }
    }

    public static var book: SkillBook? { state.withLock { $0.book } }

    /// Planner context for a request that matches a taught skill ("" when none does).
    public static func plannerHint(for text: String) async -> String {
        guard let book else { return "" }
        return await book.plannerHint(for: text)
    }
}

/// `teach.start` / `teach.finish` / `teach.cancel` / `teach.list` / `skill.run`.
enum TeachPack {
    static let all: [ToolDefinition] = [start, finish, cancel, list, run]
    static let names: Set<String> = Set(all.map(\.name))
    static let off = "Teaching isn't turned on in this build."

    static let start = ToolDefinition(
        name: "teach.start",
        description: "Start watching the owner do a task once so Omi can learn it as a skill ('watch me', 'let me show you', "
            + "'dekho kaise karte hain'). Omi records the apps, buttons, fields and pages used, never passwords. "
            + "The owner says 'done' when finished: then call teach.finish.",
        schema: .object([]), risk: .safe, timeout: .seconds(10), pack: .teach, sideEffects: true
    ) { _, _ in
        let (book, recorder) = TeachSetup.state.withLock { ($0.book, $0.recorder) }
        guard book?.isEnabled == true, let recorder else { return .fail(off) }
        switch await recorder.begin() {
        case .started(let keyboard):
            let note = keyboard ? "" : " (Turn on Input Monitoring for Omi to also catch Return and shortcuts.)"
            return .ok("Watching. Do it once the way you like, then say done." + note)
        case .alreadyRecording: return .ok("I'm already watching. Say done when you're finished.")
        case .needsPermission(let p):
            return .fail("I need \(p) permission to watch. Turn it on for Omi in System Settings, Privacy and Security.")
        }
    }

    static let finish = ToolDefinition(
        name: "teach.finish",
        description: "Stop watching and save what the owner just showed as a named skill ('done', 'that's it', 'ho gaya'). "
            + "Returns the steps: read them back briefly and ask if they're right. Name it after the task in the owner's words.",
        schema: .object([
            .init("name", .string(description: "Short skill name, e.g. 'send invoice' or 'morning setup'")),
            .init("vary", .string(description: "Words the owner said change each time, comma separated, e.g. 'Rahul, November'"),
                  required: false),
        ]),
        risk: .safe, timeout: .seconds(15), pack: .teach, sideEffects: true
    ) { args, ctx in
        let (book, recorder) = TeachSetup.state.withLock { ($0.book, $0.recorder) }
        guard let book, book.isEnabled, let recorder else { return .fail(off) }
        let name = try ToolKit.required(args, "name")
        guard let events = await recorder.end() else { return .fail("I wasn't watching. Say 'watch me' first.") }
        let vary = args.string("vary").map { [$0] } ?? []
        let skill = SkillBuilder.build(name: name, events: events, vary: vary, now: ctx.clock.now)
        guard !skill.steps.isEmpty else {
            return .fail("I didn't catch any steps I can repeat. Say 'watch me' and try again, a little slower.")
        }
        do { try await book.save(skill) } catch { return .fail("I couldn't save the skill.") }
        let inputs = skill.parameters.isEmpty ? "" : " It asks for " + skill.parameters.map(\.name).joined(separator: ", ") + "."
        let data: BridgeJSON = [
            "name": .string(skill.name),
            "steps": .array(skill.steps.map { .string($0.say) }),
            "inputs": .array(skill.parameters.map { .string($0.name) }),
        ]
        return .ok("Saved \"\(skill.name)\" with \(skill.steps.count) steps.\(inputs) Steps:\n\(skill.summary)\nAsk the owner if that's right.",
                   data: data)
    }

    static let cancel = ToolDefinition(
        name: "teach.cancel",
        description: "Stop watching and throw away what was recorded ('stop watching', 'never mind, don't learn that').",
        schema: .object([]), risk: .safe, timeout: .seconds(5), pack: .teach, sideEffects: true
    ) { _, _ in
        guard let recorder = TeachSetup.state.withLock({ $0.recorder }) else { return .fail(off) }
        guard await recorder.isActive() else { return .ok("I wasn't watching.") }
        await recorder.discard()
        return .ok("Stopped. I didn't keep anything.")
    }

    static let list = ToolDefinition(
        name: "teach.list",
        description: "The skills the owner has taught Omi by showing ('what have I taught you', 'my skills').",
        schema: .object([]), risk: .safe, timeout: .seconds(5), pack: .teach
    ) { _, _ in
        guard let book = TeachSetup.book, book.isEnabled else { return .fail(off) }
        let skills = await book.all()
        guard !skills.isEmpty else { return .ok("No skills yet. Say 'watch me' and do a task once to teach one.") }
        let lines = skills.map { s in
            let inputs = s.parameters.isEmpty ? "" : ", asks for " + s.parameters.map(\.name).joined(separator: ", ")
            return "\(s.name): \(s.steps.count) steps\(inputs)"
        }
        return .ok(lines.joined(separator: "\n"), data: .array(skills.map { .string($0.name) }))
    }

    static let run = ToolDefinition(
        name: "skill.run",
        description: "Do a skill the owner taught by showing, step by step with Omi's tools. Use it whenever the request names "
            + "a taught skill. Fill params from the request; ask the owner for any input it says is missing.",
        schema: .object([
            .init("name", .string(description: "The skill's name")),
            .init("params", .string(description: "Inputs as 'name: value' pairs separated by ';', e.g. 'recipient: Rahul; month: November'"),
                  required: false),
        ]),
        risk: .reversible, timeout: .seconds(900), pack: .teach, sideEffects: true,
        preview: { args in
            let name = args.string("name") ?? "skill"
            return PreviewText(title: "Run \(name)", spoken: "Run \(name)?", spokenHinglish: "\(name) chala doon?")
        }
    ) { args, ctx in
        guard let book = TeachSetup.book, book.isEnabled else { return .fail(off) }
        let name = try ToolKit.required(args, "name")
        var found = await book.skill(named: name)
        if found == nil { found = await book.match(name) }
        guard let skill = found else {
            let known = await book.all().map(\.name)
            return .fail(known.isEmpty ? "No skills are taught yet." : "I don't have a skill called \(name). Skills: \(known.joined(separator: ", ")).")
        }
        let values = SkillRunner.parseParams(args["params"], for: skill)
        let calls: [SkillRunner.Call]
        switch SkillRunner.resolve(skill, values: values) {
        case .success(let c): calls = c
        case .failure(let missing):
            return .fail("\"\(skill.name)\" needs: \(missing.names.joined(separator: ", ")). Ask the owner, then call skill.run again with params.")
        }
        let registry = TeachSetup.state.withLock { $0.registry }?() ?? ToolRegistry.standard()
        return await execute(skill, calls, registry: registry, ctx: ctx)
    }

    /// Runs resolved steps through the same checks as the agent: schema, risk, a card for anything risky or that
    /// sends content, then the tool with its own timeout. Stops at the first step that fails or isn't approved.
    static func execute(_ skill: TaughtSkill, _ calls: [SkillRunner.Call], registry: ToolRegistry, ctx: ToolContext) async -> ToolResult {
        let risk = RiskEngine()
        var summaries: [String] = []
        for (i, call) in calls.enumerated() {
            let label = "Step \(i + 1) of \(calls.count)"
            guard !names.contains(call.tool), let def = registry.definition(call.tool) else {
                return .fail("\(label) (\(call.say)) needs \(call.tool), which isn't available now. \(done(i))")
            }
            var args = ToolArguments(call.args)
            let errors = SchemaValidator.validate(args.values, against: def.schema)
            guard errors.isEmpty else { return .fail("\(label) (\(call.say)) has bad inputs: \(errors.joined(separator: "; ")). \(done(i))") }
            let assessment = risk.assess(def, arguments: args)
            if assessment.refused { return .fail("\(label) (\(call.say)) isn't allowed. \(done(i))") }
            if assessment.needsConfirmation || def.sendsContent {
                let text = def.preview?(args)
                let preview = ActionPreview(
                    id: ActionPreview.actionHash(tool: def.name, arguments: args.values), tool: def.name,
                    title: text?.title ?? call.say, spokenPrompt: text?.spoken ?? "\(call.say)?",
                    fields: args.displayPairs.map { ActionPreview.Field(label: $0.0, value: $0.1) }, risk: assessment.level,
                    reasons: assessment.reasons, warnings: assessment.warnings, editableField: text?.editableField,
                    requiresStrongAuth: assessment.requiresStrongAuth)
                switch await ctx.confirmations.confirm(preview) {
                case .approved(let edited, _): if let edited { args = args.applying(edited) }
                default:
                    await book(skillID: skill.id, ok: false)
                    return .ok("Stopped before \(call.say.lowercased()), as you said. \(done(i))", verified: false)
                }
            }
            ctx.progress("\(label): \(call.say)")
            if ctx.dryRun {
                summaries.append("Dry run: \(def.name) not executed.")
                continue
            }
            let result = await AgentRuntime.perform(def, args, ctx, clock: ctx.clock)
            guard result.ok else {
                await book(skillID: skill.id, ok: false)
                return .fail("\(label) (\(call.say)) didn't work: \(result.summary) \(done(i))")
            }
            summaries.append(result.summary)
        }
        await book(skillID: skill.id, ok: true)
        let last = summaries.last.map { " \($0)" } ?? ""
        return .ok("Done: \(skill.name).\(last)", data: ["steps": .number(Double(calls.count))])
    }

    static func done(_ completed: Int) -> String {
        completed == 0 ? "Nothing was done." : "The \(completed == 1 ? "first step is" : "first \(completed) steps are") done."
    }

    static func book(skillID: String, ok: Bool) async {
        await TeachSetup.book?.recordRun(skillID, ok: ok)
    }
}
