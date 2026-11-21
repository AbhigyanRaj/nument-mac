import Foundation
import OmiFoundation
import OmiLLM
import OmiMemory
import OmiPrivacy
import OmiResolve
import OmiStore
import OmiTools

/// State of one turn. Confined to the `AgentRuntime` actor (child tasks only touch it through actor methods).
final class TurnRun: @unchecked Sendable {
    let continuation: AsyncStream<AgentEvent>.Continuation
    let input: AgentInput
    let language: TurnLanguage
    let started: Date
    var taskID: String?
    var spoken = ""
    var display = ""
    var steps: [AgentStep] = []
    var toolNotes: [String] = []
    var models: Set<String> = []
    var saidOnIt = false
    var movedToBackground = false
    var audit: OutboundAuditSummary

    init(continuation: AsyncStream<AgentEvent>.Continuation, input: AgentInput, language: TurnLanguage, started: Date) {
        self.continuation = continuation
        self.input = input
        self.language = language
        self.started = started
        self.audit = OutboundAuditSummary(model: "agent", date: started)
    }

    func emit(_ event: AgentEvent) { continuation.yield(event) }

    /// Speaks a whole line (limits, cancellations, rule replies).
    func say(_ line: String) {
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        let piece = spoken.isEmpty ? t : " " + t
        spoken += piece
        emit(.spokenDelta(piece))
    }

    func outcome(_ status: TurnOutcome.Status, usedLLM: Bool) -> TurnOutcome {
        TurnOutcome(status: status, spoken: spoken, display: display, taskID: taskID, usedLLM: usedLLM, steps: steps)
    }
}

/// The agent core (Step 13): Tier-0 rules first, otherwise the LLM tool loop with masking, risk, confirmations,
/// verification honesty, limits, memory recall and a gentle open-loop nudge. One conversation session at a time;
/// a new `handle` call cancels the turn in progress (barge-in).
public actor AgentRuntime {
    private var config: AgentConfiguration
    private let deps: AgentDependencies
    private let builder: ContextBuilder
    private var clock: any OmiClock { deps.clock }

    // Session state
    private var sessionID: String?
    private var sessionStartedAt: Date?
    private var mask = MaskSession()
    private var working = WorkingMemory()
    private var log: [MemoryTurn] = []
    private var taint = TaintTracker()
    private var nudged = false
    private var explicitRemember = false
    private var doNotRemember = false
    private var loadedPacks: Set<ToolPack> = []
    /// This turn's registry: the static catalog plus the connector packs in play (nil outside a turn).
    private var turnTools: ToolRegistry?
    /// Connector packs available this turn (loadable by `tools.load`).
    private var dynamicPacks: Set<ToolPack> = []
    private var tools: ToolRegistry { turnTools ?? deps.tools }
    private var notebookCache: String?
    private var currentTurn: Task<Void, Never>?
    private let chatBuilder: ContextBuilder
    /// A turn is between `handle` and its `.done` (speculation is skipped then: the context would be stale).
    private var turnRunning = false
    private var turnToken = 0
    /// Speculative chat request started by `prepareTurn` (C2), consumed by `commitTurn`.
    private var speculation: Speculation?
    /// Bumped by every prepare / commit / cancel so an older `prepareTurn` that resumes late does nothing.
    private var speculationGeneration = 0

    public init(configuration: AgentConfiguration, dependencies: AgentDependencies) {
        self.config = configuration
        self.deps = dependencies
        self.builder = ContextBuilder(budgets: configuration.budgets)
        self.chatBuilder = ContextBuilder(budgets: configuration.chatBudgets)
    }

    // MARK: - Public API

    /// The session's token table (History "what was sent", tests).
    public var maskSession: MaskSession { mask }
    public var currentSessionID: String? { sessionID }
    public var quietMode: Bool { config.quietMode }
    public func setQuietMode(_ on: Bool) { config.quietMode = on }

    /// Starts a session explicitly (otherwise the first `handle` starts one).
    @discardableResult
    public func startSession(trigger: SessionTrigger = .tap) async -> String {
        await ensureSession(trigger: trigger)
        return sessionID ?? ""
    }

    /// "Don't remember this conversation".
    public func setDoNotRemember() async {
        doNotRemember = true
        if let id = sessionID { try? await deps.stores?.sessions.setDoNotRemember(id) }
    }

    /// Runs one request. The stream ends after `.done`.
    public func handle(_ input: AgentInput) -> AsyncStream<AgentEvent> {
        discardSpeculation(reason: "handle")
        return start(input, prefetched: nil)
    }

    private func start(_ input: AgentInput, prefetched: Speculation?) -> AsyncStream<AgentEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: AgentEvent.self)
        let previous = currentTurn
        previous?.cancel()
        turnToken += 1
        let token = turnToken
        turnRunning = true
        let task = Task {
            await previous?.value
            await self.runTurn(input, continuation, prefetched: prefetched)
            continuation.finish()
            self.turnEnded(token)
        }
        currentTurn = task
        continuation.onTermination = { reason in
            if case .cancelled = reason { task.cancel() }
        }
        return stream
    }

    private func turnEnded(_ token: Int) {
        if token == turnToken { turnRunning = false }
    }

    // MARK: - Speculative start (C2)

    /// Starts the model request for `text` before the owner has finished (e.g. at the first silence), for turns
    /// that route to the `chat` job only. Nothing is executed and nothing is recorded: tool calls the model makes are
    /// buffered with its text until `commitTurn`. Returns true when a request is in flight for this text.
    /// Calling it again with the same words keeps the request; with different words it restarts.
    @discardableResult
    public func prepareTurn(text: String, language: TurnLanguage? = nil, live: LiveContext = LiveContext()) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = Self.speculationKey(trimmed)
        guard config.speculativeChat, !key.isEmpty else { return false }
        if let s = speculation, s.key == key { return true }
        discardSpeculation(reason: "replaced")
        let generation = speculationGeneration
        guard !turnRunning, deps.rules?.match(trimmed) == nil, routesToChat(trimmed, live: live) else { return false }
        let lang = language ?? TurnLanguage.detect(trimmed)
        let masker = await makeMasker()
        let mentioned = mentionedEntities(trimmed, masker: masker)
        guard let context = try? await buildContext(trimmed, live: live, language: lang, masker: masker, mentioned: mentioned),
              context.job == .chat, generation == speculationGeneration, !turnRunning
        else { return false }
        var audit = OutboundAuditSummary(model: "agent", date: clock.now)
        for r in context.maskResults { audit.add(r) }
        // No task id: the task row only exists once the turn is committed (llm_call.task_id is a foreign key).
        let request = LLMRequest(
            job: context.job, messages: context.messages, tools: tools(for: context), cachePrefixEnd: context.cachePrefixEnd,
            maxOutputTokens: config.maxOutputTokens, maskedExcerpt: audit.line + "\n" + audit.maskedExcerpt)
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: LLMEvent.self, bufferingPolicy: .unbounded)
        let llm = deps.llm
        let producer = Task.detached {
            do {
                for try await event in llm.stream(request) { continuation.yield(event) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        // The consumer stopped early (barge-in, cancel): stop the request too.
        continuation.onTermination = { _ in producer.cancel() }
        speculationGeneration += 1
        let id = speculationGeneration
        speculation = Speculation(
            id: id, key: key, language: lang, context: context, stream: stream, producer: producer, started: clock.now)
        Log.event(.agent, "speculation_started", ["words": .count(trimmed.split(separator: " ").count)])
        let lifetime = config.speculationLifetime
        Task { [weak self] in
            try? await Task.sleep(for: lifetime)
            await self?.expireSpeculation(id)
        }
        return true
    }

    /// Runs the final words. Reuses the in-flight speculative request when the words match what `prepareTurn` saw
    /// (case, punctuation and spacing ignored) and the turn still routes to chat; otherwise cancels it and starts
    /// fresh, exactly like `handle`.
    public func commitTurn(
        text: String, language: TurnLanguage? = nil, source: InputSource = .voice, live: LiveContext = LiveContext()
    ) -> AsyncStream<AgentEvent> {
        let input = AgentInput(text, language: language, source: source, live: live)
        var prefetched: Speculation?
        if let s = speculation {
            speculation = nil
            speculationGeneration += 1
            if s.key == Self.speculationKey(text), !turnRunning {
                prefetched = s
            } else {
                s.cancel()
                Log.event(.agent, "speculation_discarded", ["reason": .identifier(turnRunning ? "busy" : "text_changed")])
            }
        }
        return start(input, prefetched: prefetched)
    }

    /// Drops a speculative request (Esc, the owner kept talking, the panel closed).
    public func cancelSpeculation() {
        discardSpeculation(reason: "cancelled")
    }

    /// True while a speculative request is waiting for `commitTurn` (tests, debug).
    public var hasSpeculation: Bool { speculation != nil }

    private func discardSpeculation(reason: String) {
        speculationGeneration += 1
        guard let s = speculation else { return }
        speculation = nil
        s.cancel()
        Log.event(.agent, "speculation_discarded", ["reason": .identifier(reason)])
    }

    private func expireSpeculation(_ id: Int) {
        guard let s = speculation, s.id == id else { return }
        discardSpeculation(reason: "expired")
    }

    /// "Hey, how are you?" and "hey how are you" are the same words.
    static func speculationKey(_ text: String) -> String {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    /// Stops the turn in progress (Esc, "stop", barge-in). Pending confirmations are cancelled.
    public func cancel() {
        currentTurn?.cancel()
    }

    /// Ends the session (panel closed + idle): records it and runs memory extraction (Step 14.4).
    /// Returns the number of facts written.
    @discardableResult
    public func endSession() async -> Int {
        discardSpeculation(reason: "session_end")   // its context was masked with this session's tokens
        currentTurn?.cancel()
        await currentTurn?.value
        currentTurn = nil
        let id = sessionID
        let started = sessionStartedAt ?? clock.now
        let turns = log
        let masker = await makeMasker()
        let remember = explicitRemember
        let skip = doNotRemember
        sessionID = nil
        sessionStartedAt = nil
        mask = MaskSession()
        await working.reset()
        log = []
        taint = TaintTracker()
        nudged = false
        explicitRemember = false
        doNotRemember = false
        loadedPacks = []
        notebookCache = nil
        if let id { try? await deps.stores?.sessions.end(id) }

        guard config.extractMemoryOnSessionEnd, !skip, turns.contains(where: { $0.role == .user }) else { return 0 }
        let extractor = deps.extractor
            ?? deps.services.memory.map { MemoryExtractor(llm: deps.llm, prompts: deps.prompts, store: $0) }
        guard let extractor else { return 0 }
        do {
            let written = try await extractor.extract(
                turns: turns, masker: masker, ownerName: config.ownerName, sessionID: id, startedAt: started,
                endedAt: clock.now, explicitRemember: remember, today: clock.now)
            if let id { try? await deps.stores?.sessions.markEpisodeExtracted(id) }
            Log.event(.memory, "memory_extracted", ["facts": .count(written.count)])
            return written.count
        } catch {
            Log.error(.memory, OmiError.wrap(error), context: "memory_extraction_failed")
            return 0
        }
    }

    // MARK: - Turn

    private func runTurn(_ input: AgentInput, _ continuation: AsyncStream<AgentEvent>.Continuation, prefetched: Speculation? = nil) async {
        let text = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = input.language ?? TurnLanguage.detect(text)
        let run = TurnRun(continuation: continuation, input: input, language: language, started: clock.now)
        guard !text.isEmpty else {
            prefetched?.cancel()
            run.emit(.done(run.outcome(.answered, usedLLM: false)))
            return
        }
        await ensureSession(trigger: input.source == .typed ? .typed : .tap)
        taint.addOwner(text)
        let lower = text.lowercased()
        if ["remember", "yaad rakh", "yaad rakhna", "note that"].contains(where: lower.contains) { explicitRemember = true }
        if let id = sessionID {
            try? await deps.stores?.turns.append(sessionID: id, role: .user, text: text, language: language.rawValue)
        }

        let masker = await makeMasker()
        let mentioned = mentionedEntities(text, masker: masker)
        let nudge = await nudgeCandidate(mentioned: mentioned)

        var outcome: TurnOutcome
        var usedLLM = false
        do {
            if let match = deps.rules?.match(text), let ruled = try await runRule(match, run) {
                prefetched?.cancel()
                outcome = ruled
            } else {
                usedLLM = true
                outcome = try await runLLM(text, run, masker: masker, mentioned: mentioned, prefetched: prefetched)
            }
        } catch is CancellationError {
            outcome = run.outcome(.cancelled, usedLLM: usedLLM)
        } catch {
            let omi = OmiError.wrap(error)
            Log.error(.agent, omi, context: "turn_failed")
            run.emit(.error(code: omi.code.rawValue, message: omi.userMessage))
            run.say(omi.userMessage)
            outcome = run.outcome(.failed, usedLLM: usedLLM)
        }
        if Task.isCancelled, outcome.status != .cancelled { outcome = run.outcome(.cancelled, usedLLM: usedLLM) }

        if let loop = nudge, outcome.status == .answered || outcome.status == .ruleExecuted, !nudged, !config.quietMode {
            let line = AgentCopy.nudge(loop.text, language)
            nudged = true
            run.say(line)
            run.emit(.nudge(line))
            try? await deps.services.memory?.markNudged(loop.id)
            outcome.spoken = run.spoken
        }

        await finishTurn(text, run, outcome)
        run.emit(.done(outcome))
    }

    private func finishTurn(_ text: String, _ run: TurnRun, _ outcome: TurnOutcome) async {
        let now = clock.now
        let reply = [run.spoken, run.display].filter { !$0.isEmpty }.joined(separator: "\n")
        await working.append(MemoryTurn(.user, text, at: run.started))
        log.append(MemoryTurn(.user, text, at: run.started))
        for note in run.toolNotes {
            await working.append(MemoryTurn(.tool, note, at: now))
            log.append(MemoryTurn(.tool, note, at: now))
        }
        if !reply.isEmpty {
            await working.append(MemoryTurn(.assistant, reply, at: now))
            log.append(MemoryTurn(.assistant, reply, at: now))
            if let id = sessionID {
                try? await deps.stores?.turns.append(sessionID: id, role: .assistant, text: reply, language: run.language.rawValue)
            }
        }
        if let taskID = run.taskID, let tasks = deps.stores?.tasks {
            let status: TaskStatus
            switch outcome.status {
            case .answered, .ruleExecuted, .unsupported: status = .done
            case .cancelled: status = .cancelled
            case .failed: status = .failed
            case .needsInput, .limitReached: status = .needsInput
            }
            if let ledger = deps.llm.ledger {
                let spent = await ledger.spent(taskID: taskID)
                if spent > 0 { try? await tasks.addCost(taskID, inr: spent) }
            }
            try? await tasks.finish(taskID, status: status, models: Array(run.models))
        }
        Log.event(
            .agent, "turn_done",
            ["status": .identifier(outcome.status.rawValue), "steps": .count(run.steps.count), "llm": .bool(outcome.usedLLM)])
    }

    // MARK: - Tier 0

    private func runRule(_ match: RuleMatch, _ run: TurnRun) async throws -> TurnOutcome? {
        let lang: TurnLanguage = match.language == .hi ? .hinglish : .english
        switch match.tool {
        case "agent.cancel":
            return run.outcome(.cancelled, usedLLM: false)
        case "agent.quiet_mode":
            let on = match.args["on"] != "off"
            config.quietMode = on
            run.emit(.quietMode(on))
            run.say(match.reply)
            return run.outcome(.ruleExecuted, usedLLM: false)
        case "agent.undo":
            return await runUndo(match, run, lang)
        default:
            break
        }
        guard let (name, args) = RuleAdapter.map(match, live: run.input.live, text: run.input.text),
              let def = deps.tools.definition(name), def.risk <= .reversible
        else {
            return nil
        }
        run.taskID = try? await deps.stores?.tasks.start(title: match.ruleID, sessionID: sessionID).id
        let arguments = ToolArguments(args)
        let stepID = await beginStep(def, arguments, level: def.risk, run)
        let result: ToolResult
        if config.dryRun && def.sideEffects {
            result = .ok("Dry run: \(def.name) not executed.", verified: false)
        } else {
            result = await Self.perform(def, arguments, toolContext(run, stepID: stepID), clock: clock)
        }
        try Task.checkCancellation()
        await endStep(stepID, def, level: def.risk, result, confirmedBy: nil, run)
        let reply: String
        if !result.ok {
            reply = result.summary
        } else if result.data["noop"]?.boolValue == true {
            reply = result.summary   // "It wasn't running.": the rule's "Closed Zoom." would be untrue
        } else if case .unverified = result.verification, !config.dryRun {
            reply = result.summary   // not confirmed: the tool's honest wording, never the rule's canned "done"
        } else if !match.reply.isEmpty {
            reply = match.reply
        } else {
            reply = def.sideEffects ? "" : result.summary
        }
        run.say(reply)
        return run.outcome(result.ok ? .ruleExecuted : .failed, usedLLM: false)
    }

    private func runUndo(_ match: RuleMatch, _ run: TurnRun, _ lang: TurnLanguage) async -> TurnOutcome {
        guard let repo = deps.stores?.undo, let entry = try? await repo.latestUndoable() else {
            run.say(AgentCopy.nothingToUndo(lang))
            return run.outcome(.ruleExecuted, usedLLM: false)
        }
        guard let recipe = try? JSONDecoder().decode(UndoRecipe.self, from: Data(entry.payloadJSON.utf8)) else {
            run.say(AgentCopy.undoFailed(lang))
            return run.outcome(.failed, usedLLM: false)
        }
        let ok = config.dryRun ? true : await Self.performUndo(recipe)
        if ok {
            try? await repo.markUndone(entry.id)
            run.say(match.reply.isEmpty ? "Undone." : match.reply)
            return run.outcome(.ruleExecuted, usedLLM: false)
        }
        run.say(AgentCopy.undoFailed(lang))
        return run.outcome(.failed, usedLLM: false)
    }

    static func performUndo(_ recipe: UndoRecipe) async -> Bool {
        switch recipe {
        case .setAppearanceDark(let dark): return await SystemTools.setDarkMode(dark).ok
        case .restoreWindowFrames: return false
        default: return FileTools.undo(recipe)
        }
    }

    // MARK: - LLM loop (Step 13.5)

    private enum CallsResult {
        case proceed([Part])
        case stop(TurnOutcome)
    }

    /// Everything the first model request of a turn is built from (shared by `runLLM` and `prepareTurn`).
    struct TurnContext: Sendable {
        var job: Job
        /// Chat turn with the compact prompt and the three chat tools (C1).
        var slim: Bool
        var packs: Set<ToolPack>
        var messages: [Message]
        var cachePrefixEnd: Int
        var maskResults: [MaskResult]
    }

    /// Small talk and general questions use the faster `chat` route. Routing looks at the words only: the front app
    /// (Terminal, an editor) adds tools but doesn't make small talk a task.
    private func routesToChat(_ text: String, live: LiveContext) -> Bool {
        let wordPacks = ToolRegistry.preselect(text: text, frontmostApp: nil).union(loadedPacks)
        return ChatRouting.isConversational(text, packs: wordPacks, live: live)
    }

    private func buildContext(
        _ text: String, live: LiveContext, language: TurnLanguage, masker: Masker, mentioned: [String]
    ) async throws -> TurnContext {
        // Connector requests ("in Notion…") always take the agent route with the server's tools.
        let connectorPacks = await prepareConnectors(text)
        let job: Job = connectorPacks.isEmpty && routesToChat(text, live: live) ? .chat : .agent
        var chatPrompt: String?
        if job == .chat, config.slimChat { chatPrompt = try? deps.prompts.render(.systemChat, ["owner_name": config.ownerName]) }
        let slim = chatPrompt != nil
        let systemPrompt = try chatPrompt ?? deps.prompts.render(.system, ["owner_name": config.ownerName])
        let budgets = slim ? config.chatBudgets : config.budgets
        var memories = ""
        if let recall = deps.services.recall {
            let query = RecallQuery(text: text, entityIDs: mentioned, tokenBudget: budgets.memories, now: clock.now, timeZone: config.timeZone)
            let items = await Race.run(timeout: config.recallBudget, clock: clock) { (try? await recall.recall(query)) ?? [] }
            if let items, !items.isEmpty {
                memories = Recall.render(items)
            } else if items == nil {
                Log.event(.memory, "recall_skipped_late")
            }
        }
        let notebook = await coreNotebookText()
        var packs = ToolRegistry.preselect(text: text, frontmostApp: live.frontmostApp).union(loadedPacks)
        packs.formUnion(connectorPacks)
        let input = ContextInput(
            systemPrompt: systemPrompt, ownerName: config.ownerName, coreNotebook: notebook,
            sessionSummary: await working.render(), memories: memories, live: live, now: clock.now,
            timeZone: config.timeZone, turns: await working.turns, userText: text, language: language, compact: slim)
        let built = (slim ? chatBuilder : builder).build(input, masker: masker)
        return TurnContext(
            job: job, slim: slim, packs: packs, messages: built.messages, cachePrefixEnd: built.cachePrefixEnd,
            maskResults: built.maskResults)
    }

    private func tools(for context: TurnContext) -> [ToolSpec] {
        context.slim ? self.tools.chatSpecs() : self.tools.specs(for: context.packs)
    }

    private func runLLM(_ text: String, _ run: TurnRun, masker: Masker, mentioned: [String], prefetched: Speculation? = nil)
        async throws -> TurnOutcome
    {
        run.emit(.thinking)
        run.taskID = (try? await deps.stores?.tasks.start(title: Minimizer.truncate(text, max: 80), sessionID: sessionID).id)
            ?? OmiID.make(at: clock.now)
        run.audit.taskID = run.taskID

        var context: TurnContext
        var firstStream: AsyncThrowingStream<LLMEvent, any Error>?
        if let p = prefetched, p.language == run.language, routesToChat(text, live: run.input.live) {
            context = p.context
            firstStream = p.stream
            Log.event(.agent, "speculation_used", ["lead_ms": .count(Int(clock.now.timeIntervalSince(p.started) * 1000))])
        } else {
            if let p = prefetched {
                p.cancel()
                Log.event(.agent, "speculation_discarded", ["reason": .identifier("route_changed")])
            }
            context = try await buildContext(text, live: run.input.live, language: run.language, masker: masker, mentioned: mentioned)
        }
        for r in context.maskResults { run.audit.add(r) }
        var messages = context.messages
        var packs = context.packs
        var seen = Set<String>()

        for _ in 1...max(1, config.maxSteps) {
            try Task.checkCancellation()
            if let stop = checkTime(run) { return stop }
            context.packs = packs
            let request = LLMRequest(
                job: context.job, messages: messages, tools: tools(for: context), cachePrefixEnd: context.cachePrefixEnd,
                maxOutputTokens: config.maxOutputTokens, taskID: run.taskID,
                maskedExcerpt: run.audit.line + "\n" + run.audit.maskedExcerpt)
            let completion: LLMCompletion
            do {
                if let prefetchedStream = firstStream {
                    firstStream = nil
                    completion = try await streamStep(prefetchedStream, run)
                } else {
                    completion = try await streamStep(deps.llm.stream(request), run)
                }
            } catch is LLMCostApprovalRequired {
                run.say(AgentCopy.costLimit(run.language))
                return run.outcome(.limitReached, usedLLM: true)
            }
            let assistant = completion.assistantMessage
            if !assistant.parts.isEmpty { messages.append(assistant) }
            if completion.toolCalls.isEmpty { return run.outcome(.answered, usedLLM: true) }
            if context.slim, completion.toolCalls.contains(where: { $0.name == ControlTool.loadTools }) {
                // The chat model wants to act: the rest of the turn is an agent turn (full prompt, every loaded tool).
                context.slim = false
                context.job = .agent
                messages[0] = .system(try deps.prompts.render(.system, ["owner_name": config.ownerName]))
                Log.event(.agent, "chat_escalated")
            }

            switch try await handleCalls(completion.toolCalls, run, masker: masker, packs: &packs, seen: &seen) {
            case .stop(let outcome): return outcome
            case .proceed(let parts): messages.append(Message(role: .tool, parts: parts))
            }
            if await overCost(run) {
                run.say(AgentCopy.costLimit(run.language))
                return run.outcome(.limitReached, usedLLM: true)
            }
        }
        run.say(AgentCopy.stepLimit(run.language))
        return run.outcome(.limitReached, usedLLM: true)
    }

    private func overCost(_ run: TurnRun) async -> Bool {
        guard let ledger = deps.llm.ledger, let taskID = run.taskID else { return false }
        return await ledger.spent(taskID: taskID) >= config.maxCostINR
    }

    private func checkTime(_ run: TurnRun) -> TurnOutcome? {
        let elapsed = clock.now.timeIntervalSince(run.started)
        if elapsed >= config.maxTaskDuration.timeInterval {
            run.say(AgentCopy.timeLimit(run.language))
            return run.outcome(.limitReached, usedLLM: true)
        }
        if elapsed >= config.longTaskNotice.timeInterval, !run.saidOnIt {
            run.saidOnIt = true
            run.emit(.onIt)
        }
        if elapsed >= config.interactiveBudget.timeInterval, !run.movedToBackground {
            run.movedToBackground = true
            run.emit(.movedToBackground)
        }
        return nil
    }

    /// Streams one model call: text → unmask → ⁂ split → spoken/display deltas; tool calls collected.
    private func streamStep(_ events: AsyncThrowingStream<LLMEvent, any Error>, _ run: TurnRun) async throws -> LLMCompletion {
        var completion = LLMCompletion()
        var unmasker = mask.streamingUnmasker()
        var splitter = ReplySplitter(spokenWordBudget: 20)
        var first = true
        func emitText(_ raw: String) {
            guard !raw.isEmpty else { return }
            let text = ReplyStyle.scrubDashes(raw)
            for chunk in splitter.feed(text) {
                switch chunk {
                case .spoken(var s):
                    if first, !run.spoken.isEmpty { s = " " + s }
                    first = false
                    run.spoken += s
                    run.emit(.spokenDelta(s))
                case .display(var s):
                    if splitter.displayText.count == s.count, !run.display.isEmpty { s = "\n" + s }
                    run.display += s
                    run.emit(.displayDelta(s))
                }
            }
        }
        for try await event in events {
            switch event {
            case .model(_, let model, _): run.models.insert(model.rawValue)
            case .textDelta(let t):
                completion.text += t
                emitText(unmasker.feed(t))
            case .toolCall(let id, let name, let args, let signature):
                completion.toolCalls.append(.init(id: id, name: name, argumentsJSON: args, signature: signature))
            case .usage(let u): completion.usage = u
            case .done(let reason): completion.finishReason = reason
            }
        }
        emitText(unmasker.finish())
        _ = splitter.finish()
        return completion
    }

    // MARK: - Connector packs

    /// Builds this turn's registry: connector packs are listed in `tools.load`; only the ones the request mentions
    /// (or that were loaded earlier in the session) get their tool definitions. Returns the pre-selected packs.
    private func prepareConnectors(_ text: String) async -> Set<ToolPack> {
        turnTools = nil
        dynamicPacks = []
        guard let provider = deps.connectors else { return [] }
        let builtIn = Set(deps.tools.packs)
        let available = await provider.packs().filter { $0.pack != .core && $0.pack != .hidden && !builtIn.contains($0.pack) }
        guard !available.isEmpty else { return [] }
        var registry = deps.tools
        registry.register(CoreTools.makeLoadTools(extra: available.sorted { $0.pack < $1.pack }))
        turnTools = registry
        dynamicPacks = Set(available.map(\.pack))
        var selected: Set<ToolPack> = []
        for d in available where loadedPacks.contains(d.pack) || ToolRegistry.mentions(text, any: d.keywords) {
            selected.insert(d.pack)
            await addConnectorPack(d.pack)
        }
        return selected
    }

    private func addConnectorPack(_ pack: ToolPack) async {
        guard let provider = deps.connectors, var registry = turnTools else { return }
        for def in await provider.definitions(for: pack) where def.pack == pack { registry.register(def) }
        turnTools = registry
    }

    // MARK: - Tool calls

    struct PreparedCall: Sendable {
        let call: LLMCompletion.ToolCall
        let definition: ToolDefinition
        let arguments: ToolArguments
        let risk: RiskAssessment
    }

    private enum Preparation {
        case ready(PreparedCall)
        case invalid(Part)
    }

    private enum CallOutcome: Sendable {
        case part(Part)
        case stop(TurnOutcome.Status, String)
    }

    private func handleCalls(
        _ calls: [LLMCompletion.ToolCall], _ run: TurnRun, masker: Masker, packs: inout Set<ToolPack>, seen: inout Set<String>
    ) async throws -> CallsResult {
        if let ask = calls.first(where: { $0.name == ControlTool.askUser }) {
            let args = (try? JSONValue.parse(ask.argumentsJSON)) ?? .null
            let question = mask.unmask(args["question"]?.stringValue ?? "")
            let options = (args["options"]?.arrayValue ?? []).compactMap(\.stringValue).map(mask.unmask)
            run.say(question)
            run.emit(.askUser(question: question, options: options))
            return .stop(run.outcome(.needsInput, usedLLM: true))
        }
        if let unsupported = calls.first(where: { $0.name == ControlTool.reportUnsupported }) {
            let args = (try? JSONValue.parse(unsupported.argumentsJSON)) ?? .null
            let feature = mask.unmask(args["feature"]?.stringValue ?? "do that")
            let closest = args["closest"]?.stringValue.map(mask.unmask).flatMap { $0.isEmpty ? nil : $0 }
            let written = args["message"]?.stringValue.map { ReplyStyle.scrubDashes(mask.unmask($0)) }
                .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            let message = written ?? AgentCopy.unsupported(feature: feature, closest: closest, run.language)
            run.say(message)
            run.emit(.unsupported(feature: feature, closest: closest, message: message))
            _ = try? await deps.stores?.featureRequests.add(utterance: run.input.text, feature: feature)
            return .stop(run.outcome(.unsupported, usedLLM: true))
        }

        var parts: [(Int, Part)] = []
        var batch: [(Int, PreparedCall)] = []

        for (index, call) in calls.enumerated() {
            if call.name == ControlTool.loadTools {
                let pack = ToolPack(rawValue: ((try? JSONValue.parse(call.argumentsJSON))?["pack"]?.stringValue ?? ""))
                if dynamicPacks.contains(pack), !tools.packs.contains(pack) { await addConnectorPack(pack) }
                if tools.packs.contains(pack) {
                    packs.insert(pack)
                    loadedPacks.insert(pack)
                    let names = tools.all.filter { $0.pack == pack }.map(\.name).joined(separator: ", ")
                    parts.append((index, Self.payloadPart(call, ["ok": true, "summary": .string("Loaded: \(names)")])))
                } else {
                    parts.append((index, Self.errorPart(call, "unknown_pack", "No pack named \(pack.rawValue).")))
                }
                continue
            }
            let key = call.name + "|" + ((try? JSONValue.parse(call.argumentsJSON))?.canonical ?? call.argumentsJSON)
            if seen.contains(key) {
                if let stop = try await flushBatch(&batch, into: &parts, run, masker: masker) { return .stop(stop) }
                run.say(AgentCopy.loop(run.language))
                return .stop(run.outcome(.needsInput, usedLLM: true))
            }
            seen.insert(key)
            switch prepare(call) {
            case .invalid(let part): parts.append((index, part))
            case .ready(let prepared):
                if prepared.risk.needsConfirmation || prepared.risk.refused {
                    if let stop = try await flushBatch(&batch, into: &parts, run, masker: masker) { return .stop(stop) }
                    batch = [(index, prepared)]
                    if let stop = try await flushBatch(&batch, into: &parts, run, masker: masker) { return .stop(stop) }
                } else {
                    batch.append((index, prepared))
                }
            }
        }
        if let stop = try await flushBatch(&batch, into: &parts, run, masker: masker) { return .stop(stop) }
        return .proceed(parts.sorted { $0.0 < $1.0 }.map(\.1))
    }

    /// Runs the pending batch and appends its results; returns an outcome when a call stopped the turn.
    private func flushBatch(
        _ batch: inout [(Int, PreparedCall)], into parts: inout [(Int, Part)], _ run: TurnRun, masker: Masker
    ) async throws -> TurnOutcome? {
        let pending = batch
        batch = []
        for (i, outcome) in try await runBatch(pending, run, masker: masker) {
            switch outcome {
            case .part(let p): parts.append((i, p))
            case .stop(let status, let line):
                run.say(line)
                return run.outcome(status, usedLLM: true)
            }
        }
        return nil
    }

    private func runBatch(_ batch: [(Int, PreparedCall)], _ run: TurnRun, masker: Masker) async throws -> [(Int, CallOutcome)] {
        if batch.isEmpty { return [] }
        if batch.count == 1, let (i, p) = batch.first {
            return [(i, try await executeCall(p, run, masker: masker))]
        }
        return try await withThrowingTaskGroup(of: (Int, CallOutcome).self) { group in
            for (i, p) in batch {
                group.addTask { (i, try await self.executeCall(p, run, masker: masker)) }
            }
            var out: [(Int, CallOutcome)] = []
            for try await r in group { out.append(r) }
            return out.sorted { $0.0 < $1.0 }
        }
    }

    /// Validate → unmask → risk (Step 13.5).
    private func prepare(_ call: LLMCompletion.ToolCall) -> Preparation {
        guard let def = tools.definition(call.name), def.exposedToModel else {
            return .invalid(Self.errorPart(call, "unknown_tool", "No tool named \(call.name). Try tools.load or report_unsupported."))
        }
        let rawText = call.argumentsJSON.trimmingCharacters(in: .whitespaces).isEmpty ? "{}" : call.argumentsJSON
        guard let raw = try? JSONValue.parse(rawText), var object = raw.objectValue else {
            return .invalid(Self.errorPart(call, "bad_arguments", "Arguments must be a JSON object."))
        }
        let suggested = RiskEngine.parseSuggested(object["_risk"])
        object["_risk"] = nil
        let masked = JSONValue.object(object)
        if def.sendsContent, masked.allStrings.contains(where: { $0.contains(MaskToken.secret) }) {
            return .invalid(Self.errorPart(call, "secret", "Secrets can't be sent. Leave them out."))
        }
        var references: [String: ResolvedReference] = [:]
        for (key, value) in object {
            if let s = value.stringValue, let ref = try? mask.resolveReference(s) { references[key] = ref }
        }
        let values = masked.mapStrings { mask.unmask($0) }
        let errors = SchemaValidator.validate(values, against: def.schema)
        if !errors.isEmpty {
            return .invalid(Self.errorPart(call, "bad_arguments", errors.prefix(4).joined(separator: "; ")))
        }
        let args = ToolArguments(values: values, references: references)
        let risk = config.risk.assess(def, arguments: args, modelSuggested: suggested, taint: taint)
        return .ready(PreparedCall(call: call, definition: def, arguments: args, risk: risk))
    }

    /// Confirm if needed → execute → verify → record → mask for the model.
    private func executeCall(_ p: PreparedCall, _ run: TurnRun, masker: Masker) async throws -> CallOutcome {
        let def = p.definition
        var args = p.arguments
        let stepID = await beginStep(def, args, level: p.risk.level, run)
        if p.risk.refused {
            let message = p.risk.reasons.first ?? OmiError.Code.shellRefused.userMessage()
            await endStep(stepID, def, level: p.risk.level, .fail(message), confirmedBy: nil, run, status: .refused)
            return .part(Self.errorPart(p.call, "refused", message))
        }
        if let precheck = def.precheck {
            let ctx = toolContext(run, stepID: stepID)
            let original = args
            let checked = await Race.run(timeout: .seconds(10), clock: clock) { await precheck(original, ctx) }
            switch checked {
            case .proceed(let normalized)?: args = normalized
            case .fail(let result)?:
                await endStep(stepID, def, level: p.risk.level, result, confirmedBy: nil, run, status: .skipped)
                return .part(resultPart(p.call, def, result, masker: masker, run))
            case nil: break
            }
        }
        var confirmedBy: ApprovalMethod?
        if p.risk.needsConfirmation {
            let preview = makePreview(def, args, p.risk, run.language)
            run.emit(.confirmationNeeded(preview))
            run.emit(.listening)
            let handler = deps.confirmations
            let decision = await Race.run(timeout: config.confirmationTimeout, clock: clock) { await handler.confirm(preview) }
            try Task.checkCancellation()
            let resolved = decision ?? .timeout
            run.emit(.confirmationResolved(id: preview.id, decision: resolved))
            switch resolved {
            case .approved(let edited, let method):
                if p.risk.requiresStrongAuth && method != .touchID {
                    await endStep(stepID, def, level: p.risk.level, .fail("Needs Touch ID"), confirmedBy: nil, run, status: .cancelled)
                    return .stop(.cancelled, AgentCopy.strongAuth(run.language))
                }
                if let edited, !edited.isEmpty { args = args.applying(edited) }
                confirmedBy = method
            case .rejected:
                await endStep(stepID, def, level: p.risk.level, .fail("Cancelled by owner"), confirmedBy: nil, run, status: .cancelled)
                return .stop(.cancelled, AgentCopy.cancelled(run.language))
            case .timeout:
                await endStep(stepID, def, level: p.risk.level, .fail("No answer"), confirmedBy: nil, run, status: .cancelled)
                return .stop(.cancelled, AgentCopy.timedOut(run.language))
            case .revise(let instruction):
                await endStep(stepID, def, level: p.risk.level, .fail("Owner asked for changes"), confirmedBy: nil, run, status: .skipped)
                let masked = masker.mask(instruction, dataClass: .c2, sensitiveAllowed: true).text
                return .part(Self.errorPart(
                    p.call, "owner_wants_changes",
                    "Not run. The owner wants changes first: \"\(masked)\". Revise and call the tool again."))
            }
        }

        let result: ToolResult
        if config.dryRun && def.sideEffects {
            result = .ok("Dry run: \(def.name) not executed.", verified: false)
        } else {
            result = await Self.perform(def, args, toolContext(run, stepID: stepID), clock: clock)
        }
        try Task.checkCancellation()
        await endStep(stepID, def, level: p.risk.level, result, confirmedBy: confirmedBy, run)
        if def.name == ControlTool.memorySave, result.ok { explicitRemember = true }
        return .part(resultPart(p.call, def, result, masker: masker, run))
    }

    /// Runs an executor with its timeout; errors become short messages (never stack traces).
    nonisolated static func perform(_ def: ToolDefinition, _ args: ToolArguments, _ ctx: ToolContext, clock: any OmiClock) async
        -> ToolResult
    {
        let outcome: Result<ToolResult, any Error>? = await Race.run(timeout: def.timeout, clock: clock) {
            do { return .success(try await def.execute(args, ctx)) } catch { return .failure(error) }
        }
        guard let outcome else {
            if Task.isCancelled { return .fail("Cancelled.") }
            return .fail("Timed out after \(Int(def.timeout.timeInterval)) s.")
        }
        switch outcome {
        case .success(let r): return r
        case .failure(let error): return .fail(describe(error))
        }
    }

    nonisolated static func describe(_ error: any Error) -> String {
        switch error {
        case let e as ToolError:
            switch e {
            case .badArguments(let s): return "Bad argument: \(s)."
            case .notFound(let s): return "Not found: \(s)."
            case .permission(let s): return s
            case .failed(let s): return s
            }
        case is CancellationError: return "Cancelled."
        case let e as OmiError: return e.userMessage
        default: return OmiError(.internalError).userMessage
        }
    }

    private func toolContext(_ run: TurnRun, stepID: String) -> ToolContext {
        let continuation = run.continuation
        return ToolContext(
            services: deps.services, mask: mask, dryRun: config.dryRun, clock: clock, confirmations: deps.confirmations,
            taskID: run.taskID, prompts: deps.prompts, ownerName: config.ownerName,
            progress: { line in continuation.yield(.stepProgress(stepID: stepID, line: line)) })
    }

    private func makePreview(_ def: ToolDefinition, _ args: ToolArguments, _ risk: RiskAssessment, _ lang: TurnLanguage)
        -> ActionPreview
    {
        let text = def.preview?(args)
        let spoken: String
        if lang == .english {
            spoken = text?.spoken ?? AgentCopy.defaultPrompt(lang)
        } else {
            spoken = text?.spokenHinglish ?? text?.spoken ?? AgentCopy.defaultPrompt(lang)
        }
        let title = text?.title
            ?? def.name.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ").capitalized
        return ActionPreview(
            id: ActionPreview.actionHash(tool: def.name, arguments: args.values), tool: def.name, title: title,
            spokenPrompt: spoken, fields: args.displayPairs.map { ActionPreview.Field(label: $0.0, value: $0.1) },
            risk: risk.level, reasons: risk.reasons, warnings: risk.warnings, editableField: text?.editableField,
            requiresStrongAuth: risk.requiresStrongAuth)
    }

    // MARK: - Step recording

    private func beginStep(_ def: ToolDefinition, _ args: ToolArguments, level: RiskLevel, _ run: TurnRun) async -> String {
        var id = OmiID.make(at: clock.now)
        if let taskID = run.taskID, let tasks = deps.stores?.tasks,
            let record = try? await tasks.appendStep(
                taskID: taskID, tool: def.name, argsJSON: args.values.serialized(), risk: level.rawValue)
        {
            id = record.id
        }
        let step = AgentStep(id: id, tool: def.name, risk: level, status: .running)
        run.emit(.stepStarted(step))
        return id
    }

    private func endStep(
        _ id: String, _ def: ToolDefinition, level: RiskLevel, _ result: ToolResult, confirmedBy: ApprovalMethod?,
        _ run: TurnRun, status: AgentStep.Status? = nil
    ) async {
        let verification: String
        switch result.verification {
        case .verified: verification = "verified"
        case .unverified(let r): verification = "unverified: \(r)"
        case .failed(let r): verification = "failed: \(r)"
        }
        let finalStatus = status ?? (result.ok ? .done : .failed)
        let step = AgentStep(
            id: id, tool: def.name, risk: level, status: finalStatus, summary: result.summary, verification: verification,
            confirmedBy: confirmedBy)
        run.steps.append(step)
        run.emit(.stepFinished(step))
        if status == nil { run.toolNotes.append("\(def.name): \(result.summary)") }
        guard let tasks = deps.stores?.tasks, run.taskID != nil else { return }
        let resultJSON = JSONValue.object([
            "ok": .bool(result.ok), "summary": .string(result.summary), "data": JSONBridge.toLLM(result.data),
        ]).serialized()
        let by: ConfirmedBy? = confirmedBy.map {
            switch $0 {
            case .voice: return .voice
            case .key: return .key
            case .touchID: return .touchID
            }
        } ?? (status == nil ? .notNeeded : nil)
        try? await tasks.finishStep(
            id, status: finalStatus.rawValue, resultJSON: resultJSON, verification: verification, confirmedBy: by)
        if let undo = result.undo, result.ok, let data = try? JSONEncoder().encode(undo) {
            try? await deps.stores?.undo.add(stepID: id, kind: def.name, payloadJSON: String(decoding: data, as: UTF8.self))
        }
    }

    // MARK: - Results for the model

    private func resultPart(_ call: LLMCompletion.ToolCall, _ def: ToolDefinition, _ result: ToolResult, masker: Masker, _ run: TurnRun)
        -> Part
    {
        var payload = JSONObject()
        payload["ok"] = .bool(result.ok)
        payload["summary"] = .string(result.summary)
        switch result.verification {
        case .verified: payload["verification"] = "verified"
        case .unverified(let r):
            payload["verification"] = .string("unverified: \(r)")
            payload["note"] = "Not confirmed. Tell the owner plainly you couldn't confirm it and offer to check."
        case .failed(let r): payload["verification"] = .string("failed: \(r)")
        }
        if result.data != .null { payload["data"] = JSONBridge.toLLM(result.data) }
        if result.undo != nil { payload["undo_available"] = true }
        let raw = JSONValue.object(payload)
        if def.untrustedOutput { taint.addUntrusted(raw.allStrings.joined(separator: "\n")) }
        let masked = raw.mapStrings { s in
            let r = masker.mask(s, dataClass: def.outputClass)
            run.audit.add(r)
            return r.text
        }
        return .toolResult(id: call.id, name: call.name, json: masked.serialized(), untrusted: def.untrustedOutput)
    }

    static func errorPart(_ call: LLMCompletion.ToolCall, _ code: String, _ hint: String) -> Part {
        payloadPart(call, ["ok": false, "error": .string(code), "hint": .string(hint)])
    }

    static func payloadPart(_ call: LLMCompletion.ToolCall, _ object: JSONObject) -> Part {
        .toolResult(id: call.id, name: call.name, json: JSONValue.object(object).serialized(), untrusted: false)
    }

    // MARK: - Session helpers

    private func ensureSession(trigger: SessionTrigger) async {
        guard sessionID == nil else { return }
        sessionStartedAt = clock.now
        if let record = try? await deps.stores?.sessions.start(trigger: trigger) {
            sessionID = record.id
        } else {
            sessionID = OmiID.make(at: clock.now)
        }
    }

    /// Opens the provider connection early (call on tap / wake) so the first request skips the TLS handshake.
    public func prewarm() async {
        await deps.llm.prewarm(for: .agent)
        await deps.llm.prewarm(for: .chat)
    }

    private func makeMasker() async -> Masker {
        let first = config.ownerName.split(separator: " ").first.map(String.init)
        return Masker(
            entities: await deps.knownEntities(), session: mask,
            options: MaskerOptions(ownerFirstName: first, doNotMask: config.doNotMask, useNameTagger: config.useNameTagger))
    }

    /// Entity IDs of known people/things the owner mentioned (via the masker's known-entity detector).
    private func mentionedEntities(_ text: String, masker: Masker) -> [String] {
        let masked = masker.mask(text, dataClass: .c2, sensitiveAllowed: true).text
        var ids: [String] = []
        var i = masked.startIndex
        while let open = masked[i...].firstIndex(of: MaskToken.open), let close = masked[open...].firstIndex(of: MaskToken.close) {
            if let id = mask.value(for: String(masked[open...close]))?.entityID, !ids.contains(id) { ids.append(id) }
            i = masked.index(after: close)
        }
        return ids
    }

    /// An open loop linked to a mentioned entity or due within 24 h, not nudged in the last day (Step 14.9).
    private func nudgeCandidate(mentioned: [String]) async -> OpenLoop? {
        guard !nudged, !config.quietMode, let store = deps.services.memory, let loops = try? await store.openLoops() else {
            return nil
        }
        let now = clock.now
        return loops.first { loop in
            if let last = loop.nudgedAt, now.timeIntervalSince(last) < 86_400 { return false }
            if let c = loop.counterpart, mentioned.contains(c) { return true }
            if let due = loop.dueAt, due.timeIntervalSince(now) < 86_400 { return true }
            return false
        }
    }

    private func coreNotebookText() async -> String {
        if let cached = notebookCache { return cached }
        var text = ""
        if let provider = deps.coreNotebook {
            text = await provider()
        } else if let store = deps.services.memory, let facts = try? await store.allActiveFacts() {
            text = CoreNotebook.render(CoreNotebook.select(facts, now: clock.now))
        }
        notebookCache = text
        return text
    }
}

/// A chat request started early by `AgentRuntime.prepareTurn` (C2). Its events are buffered until `commitTurn`
/// consumes them; nothing in it has been executed.
final class Speculation: Sendable {
    let id: Int
    let key: String
    let language: TurnLanguage
    let context: AgentRuntime.TurnContext
    let stream: AsyncThrowingStream<LLMEvent, any Error>
    let producer: Task<Void, Never>
    let started: Date

    init(
        id: Int, key: String, language: TurnLanguage, context: AgentRuntime.TurnContext,
        stream: AsyncThrowingStream<LLMEvent, any Error>, producer: Task<Void, Never>, started: Date
    ) {
        self.id = id
        self.key = key
        self.language = language
        self.context = context
        self.stream = stream
        self.producer = producer
        self.started = started
    }

    func cancel() { producer.cancel() }
}

/// Maps rules.yaml tool names/args onto registry tools.
enum RuleAdapter {
    static func map(_ m: RuleMatch, live: LiveContext = LiveContext(), text: String = "") -> (String, [String: String])? {
        switch m.tool {
        case "system.media" where playsVideo(live: live, text: text):
            // "pause the video" in Chrome means the page's video, not Spotify.
            let op = m.args["action"] ?? "playpause"
            if ["pause", "play", "playpause"].contains(op) { return ("chrome.media", ["op": op == "playpause" ? "toggle" : op]) }
            return ("spotify.control", ["op": op])
        case "system.set_volume":
            if let level = m.args["level"] { return ("system.set_volume", ["level": level]) }
            if let delta = m.args["delta"] { return ("system.change_volume", ["delta": delta]) }
            if let mute = m.args["mute"] { return ("system.mute", ["on": mute]) }
            return nil
        case "system.appearance":
            return ("system.dark_mode", ["on": m.args["dark"] == "off" ? "false" : "true"])
        case "system.screenshot":
            return ("system.screenshot", ["mode": m.args["area"] ?? "full"])
        case "system.media":
            let op = m.args["action"] ?? "playpause"
            return ("spotify.control", ["op": op])
        case "apps.switch":
            return ("apps.open", m.args)
        default:
            return (m.tool, m.args)
        }
    }

    static func playsVideo(live: LiveContext, text: String) -> Bool {
        let app = live.frontmostApp?.lowercased() ?? ""
        let browser = ["chrome", "arc", "brave", "edge", "safari"].contains { app.contains($0) }
        let lower = text.lowercased()
        let saysVideo = lower.contains("video") || lower.contains("youtube")
        let onVideoPage = (live.pageURL ?? "").contains("youtube.com") || (live.pageTitle ?? "").lowercased().contains("youtube")
        return saysVideo ? browser || onVideoPage : browser && onVideoPage
    }
}
