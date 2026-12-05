import AppKit
import ApplicationServices
import Foundation
import OmiAX
import OmiFoundation
import OmiLLM

/// Gives the agent a page channel for a Chrome profile (the app: the extension bridge; evals: DevTools).
public protocol BrowserLink: Sendable {
    /// nil when no tab of that profile (nil = any profile) is reachable.
    func channel(profileEmail: String?) -> (any PageChannel)?
}

/// What the owner is asked before an irreversible / outward action.
public struct ComputerConfirmation: Sendable, Equatable {
    public var category: ComputerRiskCategory
    public var title: String
    public var spoken: String
    /// Label → value lines (all form answers, the message text, the button).
    public var fields: [Field]
    public var reason: String

    public init(category: ComputerRiskCategory, title: String, spoken: String, fields: [Field], reason: String) {
        self.category = category
        self.title = title
        self.spoken = spoken
        self.fields = fields
        self.reason = reason
    }

    public struct Field: Sendable, Equatable {
        public var label: String
        public var value: String
        public init(_ label: String, _ value: String) {
            self.label = label
            self.value = value
        }
    }
}

/// Everything the agent talks to.
public struct ComputerDependencies: Sendable {
    public var llm: LLMClient
    /// Gemini provider for the computer-use model (nil → that layer is off).
    public var gemini: GeminiProvider?
    public var browser: (any BrowserLink)?
    public var skills: SkillCache?
    public var audit: ComputerAuditLog?
    /// Returns true when the owner approved. Never called for safe actions.
    public var confirm: @Sendable (ComputerConfirmation) async -> Bool

    public init(llm: LLMClient, gemini: GeminiProvider?, browser: (any BrowserLink)?, skills: SkillCache?, audit: ComputerAuditLog?,
                confirm: @escaping @Sendable (ComputerConfirmation) async -> Bool) {
        self.llm = llm
        self.gemini = gemini
        self.browser = browser
        self.skills = skills
        self.audit = audit
        self.confirm = confirm
    }
}

public struct ComputerAgentConfig: Sendable {
    public var limits = ComputerLimits()
    public var textJob: Job = .computer
    public var visionJob: Job = .computerVision
    /// Computer-use models in order (the next one is tried when one is overloaded).
    public var cuaModels: [ModelID] = [ModelID("gemini-2.5-computer-use-preview-10-2025"), ModelID("gemini-3.5-flash")]
    /// Evals: pin the perception layer (no escalation below it).
    public var forceLayer: PerceptionLayer?
    public var axBudget: Duration = .milliseconds(150)
    public var useSkills = true
    public var maxScreenChars = 14_000

    public init() {}
}

/// The computer-use agent (Steps 1 to 5): perceive (DOM → AX → marked screenshot → Gemini computer use), plan a
/// short batch with a cheap model, act (DOM / AX / CGEvent), verify by re-perceiving, repeat. Safe actions run on
/// their own; submit / send / post / pay / delete / security changes ask the owner; secrets are never typed.
public final class ComputerAgent: Sendable {
    public let deps: ComputerDependencies
    public let config: ComputerAgentConfig

    public init(dependencies: ComputerDependencies, config: ComputerAgentConfig = ComputerAgentConfig()) {
        deps = dependencies
        self.config = config
    }

    // MARK: Run state

    /// Computer runs in flight: the first uses the main cursor, each parallel one gets its own coloured cursor.
    static let activeRuns = Mutex<Set<String>>([])

    struct Run {
        let id: String
        var cursor = OmiCursor.main
        let task: String
        let facts: String
        let started = ContinuousClock.now
        var target: TargetApp?
        var channel: (any PageChannel)?
        var layer: PerceptionLayer
        var history: [Planner.HistoryLine] = []
        var steps = 0
        var actions = 0
        var trace: [SkillStep] = []
        var traceReplayable = true
        /// label → latest value the agent entered (for the confirmation card).
        var filled: [(String, String)] = []
        var lastTyped: String?
        var timings: [StepTiming] = []
        var maxLayer: PerceptionLayer
        var noProgress = 0
        var failedRounds = 0
        var lastProgress = ""
        var usedSkill = false
        var lastBase: Observation?
        /// Planner conversation: full screen first, then diffs while the window stays the same.
        var convo = Planner.Conversation()
        /// A look taken after the batch (for verification) that the next round can reuse instead of perceiving again.
        var cachedLook: Observation?
        /// "done" with an expectation the screen didn't show: allowed to bounce back to the planner once.
        var doneRejections = 0
        var progress: @Sendable (String) -> Void
        var confirm: @Sendable (ComputerConfirmation) async -> Bool

        mutating func noteFilled(_ label: String, _ value: String) {
            filled.removeAll { $0.0 == label }
            filled.append((label, value))
        }
    }

    // MARK: Entry point

    /// Runs one task. `app` names the app to use (nil → the frontmost one); `chrome` pins a Chrome profile.
    /// `target` pins an exact process (evals use a throwaway Chrome next to the owner's).
    /// `confirm` overrides the dependency's handler for this run (the agent tool passes the turn's card handler).
    public func run(task: String, app: String? = nil, chrome: ChromeTarget? = nil, target: TargetApp? = nil, facts: String = "",
                    confirm: (@Sendable (ComputerConfirmation) async -> Bool)? = nil,
                    progress: @escaping @Sendable (String) -> Void = { _ in }) async -> ComputerRunResult {
        let runID = "cu-" + UUID().uuidString.prefix(8).lowercased()
        var run = Run(id: runID, task: task, facts: facts, layer: .ax, maxLayer: .dom, progress: progress, confirm: confirm ?? deps.confirm)
        run.cursor = Self.activeRuns.withLock { active in
            defer { active.insert(runID) }
            return active.isEmpty ? OmiCursor.main : runID
        }
        let cursorID = run.cursor
        defer {
            Self.activeRuns.withLock { _ = $0.remove(runID) }
            Task { await OmiCursor.finish(session: cursorID) }   // this run's cursor fades out when it ends
        }
        do {
            try await resolveTarget(&run, app: app, chrome: chrome, pinned: target)
            if mayHaveSkill(run), let done = try await replay(&run) { return finish(&run, done) }
            return finish(&run, try await loop(&run))
        } catch is CancellationError {
            return finish(&run, .init(status: .cancelled, message: "Stopped."))
        } catch let e as ComputerError {
            return finish(&run, .init(status: .failed, message: e.message))
        } catch let e as OmiError where e.code == .costCapReached {
            return finish(&run, .init(status: .limit, message: "Today's AI spending cap is reached."))
        } catch is LLMCostApprovalRequired {
            return finish(&run, .init(status: .limit, message: "This task hit the spending cap."))
        } catch {
            if Task.isCancelled { return finish(&run, .init(status: .cancelled, message: "Stopped.")) }
            return finish(&run, .init(status: .failed, message: Self.failureMessage(error)))
        }
    }

    /// A sentence the owner can hear: never a raw error type like "OmiError(LLM-002)".
    static func failureMessage(_ error: any Error) -> String {
        if let e = error as? OmiError { return e.code.userMessage(e.context) }
        if let e = error as? LLMError { return e.omiError.code.userMessage() }
        if let e = error as? ComputerError { return e.message }
        if error is PlannerError { return blockedPlanMessage }
        if error is PageChannelError { return "Something went wrong in Chrome: \(short(error))." }
        return "Something went wrong on screen, so I stopped."
    }

    static let blockedPlanMessage = "I couldn't work out the next step on this screen, so I stopped."

    /// Worth one more try after a short pause (rate limits, overload, timeouts).
    static func isRetryable(_ error: any Error) -> Bool {
        if let e = error as? OmiError { return e.code.retryable && e.code != .costCapReached }
        if let e = error as? LLMError { return e.isRetryable }
        return false
    }

    static func short(_ error: any Error) -> String {
        if let e = error as? PageChannelError {
            switch e {
            case .notConnected: return "Chrome isn't connected"
            case .remote(let code, let message): return code == "BLOCKED" ? "Chrome doesn't let extensions use this page" : String(message.prefix(80))
            case .badReply: return "Chrome sent a bad reply"
            }
        }
        if let e = error as? LLMError { return e.omiError.code.userMessage().trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
        if let e = error as? OmiError { return e.code.userMessage(e.context).trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
        return String(String(describing: error).prefix(80))
    }

    func finish(_ run: inout Run, _ partial: ComputerRunResult) -> ComputerRunResult {
        var r = partial
        r.steps = run.steps
        r.actions = run.actions
        r.wallMs = Int((ContinuousClock.now - run.started).milliseconds)
        r.layer = run.maxLayer
        r.usedSkill = run.usedSkill
        r.timings = run.timings
        r.costINR = run.timings.reduce(0) { $0 + $1.costINR }
        r.message = r.message.replacingOccurrences(of: "—", with: ",").replacingOccurrences(of: "–", with: ",")
        if r.status == .done, config.useSkills, config.forceLayer == nil, run.traceReplayable, !run.usedSkill, !run.trace.isEmpty,
           let target = run.target {
            deps.skills?.record(Skill(app: target.name, host: run.lastBase?.url.flatMap { URL(string: $0)?.host }, task: run.task, steps: run.trace))
        }
        return r
    }

    // MARK: Target

    func resolveTarget(_ run: inout Run, app: String?, chrome: ChromeTarget?, pinned: TargetApp?) async throws {
        guard AXIsProcessTrusted() else { throw ComputerError.permission("Accessibility") }
        if let pinned {
            run.target = pinned
            try await AppTargeting.activate(pinned)
        } else if let chrome {
            run.target = try await openChromeProfile(chrome, task: run.task)
            run.channel = deps.browser?.channel(profileEmail: chrome.email.isEmpty ? nil : chrome.email)
        } else if let app, !app.isEmpty {
            let wantsChrome = ["chrome", "google chrome", "browser"].contains(app.lowercased())
            run.target = try await AppTargeting.open(wantsChrome ? "Google Chrome" : app)
        } else {
            run.target = AppTargeting.frontmost()
            // Finder, Terminal and Chrome stay frontmost with no window open: give them one before perceiving.
            if let front = run.target, !AppTargeting.hasWindow(front) { run.target = try await AppTargeting.ensureWindow(front) }
        }
        guard let target = run.target else { throw ComputerError.noWindow("The front app") }
        if target.isChrome, run.channel == nil { run.channel = deps.browser?.channel(profileEmail: nil) }
        run.layer = config.forceLayer ?? (target.isChrome && run.channel != nil ? .dom : .ax)
        run.maxLayer = run.layer
        run.progress(target.isChrome ? "Working in Chrome" : "Working in \(target.name)")
    }

    /// After `open_app` the task goes on in that app: perceive and act there (DOM when it's Chrome), not in the old one.
    func retarget(_ run: inout Run, toApp name: String) {
        guard let next = AppTargeting.running(named: name) ?? AppTargeting.frontmost(), next.pid != run.target?.pid else { return }
        run.target = next
        run.channel = next.isChrome ? deps.browser?.channel(profileEmail: nil) : nil
        run.layer = config.forceLayer ?? (next.isChrome && run.channel != nil ? .dom : .ax)
        run.maxLayer = max(run.maxLayer, run.layer)
        run.lastBase = nil
        run.cachedLook = nil
        run.convo.reset()
        run.progress(next.isChrome ? "Working in Chrome" : "Working in \(next.name)")
    }

    /// Opens a window in a specific Chrome profile and waits for its extension to connect (up to 6 s).
    func openChromeProfile(_ chrome: ChromeTarget, task: String) async throws -> TargetApp {
        if deps.browser?.channel(profileEmail: chrome.email) == nil {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-na", "Google Chrome", "--args", "--profile-directory=\(chrome.directory)", "about:blank"]
            try p.run()
            p.waitUntilExit()
            for _ in 0..<30 {
                try Task.checkCancellation()
                if deps.browser?.channel(profileEmail: chrome.email) != nil { break }
                try await Task.sleep(for: .milliseconds(200))
            }
        } else if let ch = deps.browser?.channel(profileEmail: chrome.email) {
            // Bring that profile's active tab (and window) to the front.
            _ = try? await ch.call("tabs.activate", args: Data("{}".utf8), timeout: .seconds(4))
        }
        return try await AppTargeting.open("Google Chrome", chromeProfile: chrome.directory)
    }

    // MARK: Perception

    func perceive(_ run: inout Run) async throws -> Observation {
        guard let target = run.target else { throw ComputerError.noWindow("The app") }
        switch run.layer {
        case .dom:
            guard let ch = run.channel else { run.layer = .ax; return try await perceive(&run) }
            do {
                let obs = try await DOMPerceiver(channel: ch).perceive(app: target.name)
                run.lastBase = obs
                return obs
            } catch let e as PageChannelError {
                // chrome:// pages, the Web Store and PDFs block extensions: read Chrome through AX instead.
                if case .remote(let code, _) = e, code == "BLOCKED" || code == "NO_TAB" || code == "NOT_ALLOWED" {
                    run.history.append(.init(ok: false, text: "page can't be read by the extension; switched to the accessibility view"))
                    run.layer = .ax
                    return try await perceive(&run)
                }
                throw e
            }
        case .ax:
            var obs = try AXPerceiver(budget: config.axBudget).perceive(target, handles: handles)
            if let url = run.lastBase?.url, target.isChrome { obs.url = url }
            // Same window as last time: keep the ids the planner already saw (AX ids are positional otherwise).
            if let prev = run.lastBase, prev.layer == .ax, prev.pid == obs.pid, (prev.windowTitle ?? "") == (obs.windowTitle ?? "") {
                let (elements, renames) = ElementMatcher.reconcile(obs.elements, previous: prev.elements)
                obs.elements = elements
                handles.rename(renames)
            }
            run.lastBase = obs
            return obs
        case .vision:
            // Fresh element frames for the marks: DOM when we have it, else AX.
            var base: Observation?
            if let ch = run.channel { base = try? await DOMPerceiver(channel: ch).perceive(app: target.name) }
            if base == nil { base = try? AXPerceiver(budget: config.axBudget).perceive(target, handles: handles) }
            try await AppTargeting.activate(target)
            let obs = try await VisionPerceiver.perceive(target, base: base)
            if let base { run.lastBase = base }
            return obs
        case .cua, .ocr:
            throw ComputerError.unsupported("\(run.layer.rawValue) is not a perception step")
        }
    }

    let handles = AXHandleTable()

    func escalate(_ run: inout Run, reason: String) -> Bool {
        let next: PerceptionLayer?
        switch run.layer {
        case .dom, .ax, .ocr: next = ScreenCapture.hasPermission ? .vision : nil
        case .vision: next = deps.gemini != nil ? .cua : nil
        case .cua: next = nil
        }
        guard let next else {
            if !ScreenCapture.hasPermission { ScreenCapture.requestPermission() }
            return false
        }
        if let forced = config.forceLayer, next > forced, forced != .cua { return false }
        run.history.append(.init(ok: false, text: "switched to \(next == .vision ? "screenshot" : "computer-use") view: \(reason)"))
        run.layer = next
        run.maxLayer = max(run.maxLayer, next)
        return true
    }

    // MARK: Planner loop

    func loop(_ run: inout Run) async throws -> ComputerRunResult {
        var note: String?
        while true {
            try Task.checkCancellation()
            if let limit = checkLimits(run) { return limit }
            if run.layer == .cua { return try await runCUA(&run) }
            let tp = ContinuousClock.now
            var obs: Observation
            if let cached = run.cachedLook, cached.layer == run.layer {
                obs = cached
            } else {
                obs = try await perceive(&run)
            }
            run.cachedLook = nil
            // Accessibility first; a screenshot only when the AX tree is empty or too thin for this app.
            if obs.isThinAX, config.forceLayer == nil {
                if escalate(&run, reason: "the app shows almost nothing to the accessibility view") { continue }
            }
            if obs.layer == .vision, obs.screenshot == nil { throw ComputerError.permission("Screen Recording") }
            let perceiveMs = Int((ContinuousClock.now - tp).milliseconds)
            obs.perceiveMs = perceiveMs

            run.steps += 1
            let t1 = ContinuousClock.now
            let (plan, cost, model) = try await planStep(&run, obs: obs, note: note)
            note = nil
            let planMs = Int((ContinuousClock.now - t1).milliseconds)
            if !plan.progress.isEmpty, plan.progress != run.lastProgress {
                run.lastProgress = plan.progress
                run.progress(Self.clean(plan.progress))
            }

            let (valid, problems) = Planner.validate(Array(plan.actions.prefix(config.limits.maxBatch)), against: obs)
            for p in problems { run.history.append(.init(ok: false, text: p)) }
            let t2 = ContinuousClock.now
            let before = obs.signature
            // Recorded before acting so a cancelled run still reports what it spent.
            run.timings.append(StepTiming(layer: obs.layer, perceiveMs: perceiveMs, planMs: planMs, actMs: 0, actions: valid.count,
                                          costINR: cost, model: model))
            let outcome = try await execute(valid, obs: obs, run: &run)
            run.timings[run.timings.count - 1].actMs = Int((ContinuousClock.now - t2).milliseconds)
            if let stop = outcome.stop { return stop }

            // Verify the planner's expected end state locally (no model call): AX first, the window's pixels if needed.
            var verification: VerificationResult?
            if let expect = plan.expect, run.layer == .ax || run.layer == .dom {
                if outcome.executed > 0 {
                    try? await Task.sleep(for: .milliseconds(120))
                    if let look = try? await perceive(&run) { run.cachedLook = look; verification = await verify(expect, in: look, run: run) }
                } else {
                    verification = await verify(expect, in: obs, run: run)
                }
                if let v = verification { run.history.append(.init(ok: v.ok, text: v.line)) }
            }

            switch plan.status {
            case .done where valid.isEmpty || outcome.allOK:
                if let v = verification {
                    if v.ok {
                        return .init(status: .done, message: Self.clean(Verifier.doneMessage(plan.message, verified: v)), verified: v.observed)
                    }
                    if run.doneRejections == 0 {
                        run.doneRejections += 1
                        note = "You said done, but Omi checked the screen: \(v.line). Fix it, or say done with what it really shows."
                        continue
                    }
                }
                if valid.isEmpty { return .init(status: .done, message: Self.clean(plan.message.isEmpty ? "Done." : plan.message)) }
                note = "You said done but also acted; confirm the result on screen."
                continue
            case .done where outcome.stoppedEarly:
                note = "Your batch stopped early because the screen changed (see the last lines). Continue from what is on screen now."
                continue
            case .blocked:
                return .init(status: .blocked, message: Self.clean(plan.message.isEmpty ? "I couldn't finish that on screen." : plan.message))
            case .askOwner:
                return .init(status: .askOwner, message: Self.clean(plan.message.isEmpty ? "I need one detail from you to finish." : plan.message))
            case .needVision:
                if !escalate(&run, reason: plan.message.isEmpty ? "planner needs to see the screen" : plan.message) {
                    if valid.isEmpty { return .init(status: .blocked, message: Self.clean(plan.message.isEmpty ? "I can't see what I need on this screen." : plan.message)) }
                }
                continue
            default: break
            }

            // Progress bookkeeping: no visible change twice, or failures twice → a richer perception layer.
            if outcome.anyFailed { run.failedRounds += 1 } else { run.failedRounds = 0 }
            var unchanged = false
            if !outcome.anyFailed, outcome.executed > 0, run.layer != .dom {
                // A full look (ids reconciled, so signatures compare) that the next round reuses instead of perceiving again.
                if run.cachedLook == nil, run.layer == .ax, let look = try? await perceive(&run) { run.cachedLook = look }
                if let look = run.cachedLook { unchanged = look.signature == before }
            }
            if valid.isEmpty || unchanged {
                run.noProgress += 1
            } else {
                run.noProgress = 0
            }
            if run.failedRounds >= 2 || run.noProgress >= 2 {
                if escalate(&run, reason: run.failedRounds >= 2 ? "actions keep failing" : "nothing changes on screen") {
                    run.failedRounds = 0
                    run.noProgress = 0
                } else if run.noProgress >= 3 || run.failedRounds >= 3 {
                    return .init(status: .blocked, message: "I'm stuck on this screen. " + (run.history.last(where: { !$0.ok })?.text.prefix(80) ?? ""))
                }
            }
        }
    }

    func quickSignature(_ run: Run) async throws -> Int? {
        guard let target = run.target, run.layer == .ax else { return nil }
        let probe = AXHandleTable()
        return try AXPerceiver(budget: .milliseconds(80)).perceive(target, handles: probe).signature
    }

    func checkLimits(_ run: Run) -> ComputerRunResult? {
        let elapsed = ContinuousClock.now - run.started
        let spent = run.timings.reduce(0) { $0 + $1.costINR }
        if run.steps >= config.limits.maxSteps { return .init(status: .limit, message: "I stopped after \(run.steps) steps without finishing.") }
        if elapsed >= config.limits.maxDuration { return .init(status: .limit, message: "That took too long, so I stopped. What's done stays on screen.") }
        if spent >= config.limits.maxCostINR { return .init(status: .limit, message: "I stopped at the ₹\(Int(config.limits.maxCostINR)) limit for one task.") }
        return nil
    }

    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "—", with: ",").replacingOccurrences(of: "–", with: ",").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func planStep(_ run: inout Run, obs: Observation, note: String?) async throws -> (PlannerOutput, Double, String?) {
        // Diff turn when the window is unchanged since the model's last look, else a full screen (restarts the thread).
        let (messages, _) = Planner.nextTurn(task: run.task, facts: run.facts, history: run.history, observation: obs, note: note,
                                             conversation: &run.convo, maxScreenChars: config.maxScreenChars)
        let job = obs.layer == .vision ? config.visionJob : config.textJob
        var request = LLMRequest(job: job, messages: messages, maxOutputTokens: 1500, taskID: run.id,
                                 responseFormat: ResponseFormat(name: "computer_plan", schema: Planner.schema),
                                 maskedExcerpt: "computer.do \(obs.layer.rawValue) step")
        request.promptCacheKey = "omi-computer-\(obs.layer.rawValue)"
        let spentBefore = await deps.llm.ledger?.spent(taskID: run.id) ?? 0
        var completion: LLMCompletion
        do {
            completion = try await completeRetrying(request)
        } catch {
            run.convo.reset()
            throw error
        }
        var plan: PlannerOutput
        do {
            plan = try Planner.parse(completion.text)
            run.convo.recordReply(completion.text)
        } catch {
            // One retry on a full screen with the parse error as a note and more room (a batch cut off at the token
            // limit is not JSON). The diff thread restarts after it.
            run.convo.reset()
            request.messages = Planner.messages(task: run.task, facts: run.facts, history: run.history, observation: obs,
                                                note: Planner.retryNote, maxScreenChars: config.maxScreenChars)
            request.maxOutputTokens = Planner.retryMaxOutputTokens
            completion = try await completeRetrying(request)
            if let retried = try? Planner.parse(completion.text) {
                plan = retried
                plan.actions = Array(plan.actions.prefix(Planner.retryMaxActions))
            } else {
                plan = PlannerOutput()
                plan.status = .blocked
                plan.message = Self.blockedPlanMessage
            }
        }
        let spentAfter = await deps.llm.ledger?.spent(taskID: run.id) ?? spentBefore
        return (plan, max(0, spentAfter - spentBefore), completion.model?.rawValue)
    }

    /// Checks an expectation on a look; when the accessibility view can't show it (custom-drawn displays), reads the
    /// window's text on device (OCR) if Screen Recording is allowed. Free either way.
    func verify(_ expect: PlanExpectation, in look: Observation, run: Run) async -> VerificationResult {
        let first = Verifier.check(expect, in: look)
        guard !first.ok, look.layer == .ax, ScreenCapture.hasPermission, let target = run.target else { return first }
        guard let (image, _) = try? await ScreenCapture.captureWindow(pid: target.pid, near: look.windowFrame, maxSide: 1600),
              let png = ScreenCapture.png(image) else { return first }
        let lines = await OCR.lines(in: png)
        let second = Verifier.check(expect, in: look, ocr: lines)
        return second.ok ? second : first
    }

    /// One LLM call, retried once after ~3 s when the error is transient (rate limit, overload, timeout).
    func completeRetrying(_ request: LLMRequest) async throws -> LLMCompletion {
        do {
            return try await deps.llm.complete(request)
        } catch {
            guard Self.isRetryable(error), !Task.isCancelled else { throw error }
            try await Task.sleep(for: .seconds(3))
            return try await deps.llm.complete(request)
        }
    }

    // MARK: Acting

    struct BatchOutcome {
        var stop: ComputerRunResult?
        var executed = 0
        var anyFailed = false
        /// A precondition failed mid-batch (the screen changed): the rest was not run.
        var stoppedEarly = false
        var allOK: Bool { !anyFailed && !stoppedEarly }
    }

    func element(_ id: String?, in obs: Observation) -> UIElement? {
        guard let id else { return nil }
        return obs.marks[id] ?? obs.element(id)
    }

    /// Executes a validated batch with risk gating. DOM-able runs go to the page in one call. On the DOM and AX
    /// layers a batch may chain up to `maxChained` screen-changing actions (calculator keys, toolbar buttons): before
    /// each action after one of them, a fresh local look checks the target is still there with the same role and
    /// label in the same window; if not, the batch stops and the planner re-plans on the new screen.
    func execute(_ actions: [ComputerAction], obs: Observation, run: inout Run) async throws -> BatchOutcome {
        var out = BatchOutcome()
        let executor = ActionExecutor(channel: run.channel, handles: handles, target: run.target, cursor: run.cursor)
        var pendingDOM: [(ComputerAction, UIElement?)] = []
        var stopAfter = false
        var needLook = false
        var chained = 0
        var current = obs
        let canChain = obs.layer == .ax || obs.layer == .dom

        func flushDOM(_ run: inout Run, obs: Observation) async throws {
            guard !pendingDOM.isEmpty else { return }
            let batch = pendingDOM
            pendingDOM = []
            let t = ContinuousClock.now
            let results: [ActionOutcome]
            do {
                results = try await executor.runDOM(batch)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                results = [.fail(Self.short(error))]
            }
            let ms = Int((ContinuousClock.now - t).milliseconds) / max(1, batch.count)
            for (i, (a, el)) in batch.enumerated() {
                let r = i < results.count ? results[i] : ActionOutcome(ok: false, detail: "not run (an earlier action failed)")
                record(a, el, r, obs: obs, run: &run, risk: "safe", ms: ms)
                out.executed += 1
                if !r.ok { out.anyFailed = true }
            }
        }

        for planned in actions {
            try Task.checkCancellation()
            if stopAfter { run.history.append(.init(ok: false, text: "\(planned.brief): skipped, the screen changed first")); continue }
            var a = planned
            var el = element(a.id, in: obs)
            if needLook {
                try await flushDOM(&run, obs: current)
                if out.anyFailed { break }
                if chained >= config.limits.maxChained {
                    run.history.append(.init(ok: false, text: "\(a.brief): not run, \(config.limits.maxChained) screen changes per batch is the limit"))
                    out.stoppedEarly = true
                    stopAfter = true
                    continue
                }
                // Let the app redraw, then a local look (no model call) to check the precondition.
                try await Task.sleep(for: .milliseconds(90))
                let verdict: BatchGuard.Verdict
                if let now = try? await perceive(&run) {
                    verdict = BatchGuard.check(a, planned: el, planObs: obs, now: now)
                    if case .proceed = verdict { current = now }
                } else {
                    verdict = .stop("the screen couldn't be read")
                }
                switch verdict {
                case .proceed(let fresh, let freshEl):
                    a = fresh
                    if a.id != nil { el = freshEl }
                case .stop(let why):
                    run.history.append(.init(ok: false, text: "\(a.brief): not run, \(why)"))
                    out.stoppedEarly = true
                    stopAfter = true
                    continue
                }
                needLook = false
            }
            let decision = RiskClassifier.classify(a, target: el, app: run.target?.name ?? current.app, url: current.url)
            if case .refuse(let why) = decision {
                try await flushDOM(&run, obs: current)
                record(a, el, .fail(why), obs: current, run: &run, risk: "refused", ms: 0)
                out.stop = .init(status: .blocked, message: why)
                return out
            }
            if case .confirm(let category, let reason) = decision {
                try await flushDOM(&run, obs: current)
                if out.anyFailed { break }
                let ok = await askOwner(category: category, reason: reason, action: a, element: el, obs: current, run: run)
                try Task.checkCancellation()
                guard ok else {
                    record(a, el, .fail("owner said no"), obs: current, run: &run, risk: category.rawValue, ms: 0)
                    out.stop = .init(status: .declined, message: Self.declinedLine(category))
                    return out
                }
                let t = ContinuousClock.now
                let r = try await runOne(a, el, obs: current, executor: executor)
                record(a, el, r, obs: current, run: &run, risk: category.rawValue, ms: Int((ContinuousClock.now - t).milliseconds))
                out.executed += 1
                if !r.ok { out.anyFailed = true }
                stopAfter = true
                continue
            }
            // Safe: batch DOM ops; everything else runs now.
            if current.layer == .dom || (current.layer == .vision && (el?.id.hasPrefix("e") ?? false)), ActionExecutor.domOp(a, element: el) != nil {
                pendingDOM.append((a, el))
            } else {
                try await flushDOM(&run, obs: current)
                if out.anyFailed { break }
                let t = ContinuousClock.now
                let r = try await runOne(a, el, obs: current, executor: executor)
                record(a, el, r, obs: current, run: &run, risk: "safe", ms: Int((ContinuousClock.now - t).milliseconds))
                out.executed += 1
                if !r.ok { out.anyFailed = true; break }
                if a.op == .openApp { retarget(&run, toApp: a.name ?? "") }
            }
            if Self.endsBatch(a, el) {
                if canChain, !BatchGuard.hardStop(a) {
                    needLook = true
                    chained += 1
                } else {
                    stopAfter = true
                }
            }
        }
        try await flushDOM(&run, obs: current)
        return out
    }

    static func endsBatch(_ a: ComputerAction, _ el: UIElement?) -> Bool {
        switch a.op {
        case .openApp, .openURL, .key, .clickPoint, .doubleClick, .rightClick, .menu: return true
        case .type: return a.enter == true
        case .click:
            guard let r = el?.role else { return true }
            return !["checkbox", "radio", "switch", "option", "textbox", "textarea"].contains(r)
        default: return false
        }
    }

    func runOne(_ a: ComputerAction, _ el: UIElement?, obs: Observation, executor: ActionExecutor) async throws -> ActionOutcome {
        if a.op == .openURL, executor.channel != nil { return try await executor.navigate(a.url ?? "") }
        if let el, el.id.hasPrefix("e"), executor.channel != nil, ActionExecutor.domOp(a, element: el) != nil {
            return try await executor.runDOM([(a, el)]).first ?? .fail("no result")
        }
        if a.op == .type, a.id == nil, obs.layer == .vision {
            // Typing into the focused field: refuse if it is a secure one.
            if Self.focusedIsSecure() { return .fail("the focused field is a password or code field") }
        }
        return try await executor.runNative(a, element: el, obs: obs)
    }

    static func focusedIsSecure() -> Bool {
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let f = focused else { return false }
        let node = AXNode(unsafeDowncast(f, to: AXUIElement.self))
        return node.subrole == "AXSecureTextField"
    }

    func record(_ a: ComputerAction, _ el: UIElement?, _ r: ActionOutcome, obs: Observation, run: inout Run, risk: String, ms: Int) {
        run.actions += 1
        var line = a.brief
        if let el, !el.label.isEmpty { line += " (\(el.role) \"\(el.label.prefix(40))\")" }
        if !r.detail.isEmpty { line += ": \(r.detail)" }
        run.history.append(.init(ok: r.ok, text: line))
        if r.ok {
            switch a.op {
            case .type:
                if let t = a.text {
                    run.lastTyped = t
                    if let el { run.noteFilled(el.context ?? el.label, t) }
                }
            case .select: if let el, let o = a.option { run.noteFilled(el.context ?? el.label, o) }
            case .check:
                if let el, a.checked == true {
                    let key = el.context ?? el.label
                    if el.role == "radio" { run.noteFilled(key, el.label) } else if let i = run.filled.firstIndex(where: { $0.0 == key }) {
                        if !run.filled[i].1.contains(el.label) { run.filled[i].1 += ", " + el.label }
                    } else { run.noteFilled(key, el.label) }
                }
            case .click where el?.role == "radio": if let el { run.noteFilled(el.context ?? el.label, el.label) }
            default: break
            }
            if obs.layer == .dom || obs.layer == .ax {
                run.trace.append(SkillStep(a, target: el))
            } else {
                run.traceReplayable = false
            }
        }
        deps.audit?.append(.init(at: Date(), run: run.id, layer: obs.layer.rawValue, app: obs.app, url: obs.url,
                                 target: el.map { "\($0.id) \($0.role) \"\($0.label.prefix(60))\"" }, action: Self.auditLine(a, el),
                                 risk: risk, ok: r.ok, detail: String(r.detail.prefix(120)), ms: ms))
    }

    /// Never writes secret-looking text to the audit log.
    static func auditLine(_ a: ComputerAction, _ el: UIElement?) -> String {
        if el?.secure == true || (a.text.map(RiskClassifier.looksLikeCardNumber) ?? false) {
            var b = a
            b.text = "••••"
            return b.brief
        }
        return a.brief
    }

    static func declinedLine(_ c: ComputerRiskCategory) -> String {
        switch c {
        case .submit: "Okay, I didn't submit it. Everything is filled in for you to check."
        case .send: "Okay, not sent. The text is still there."
        case .post: "Okay, I didn't post it."
        case .pay: "Okay, I didn't pay or book anything."
        case .delete: "Okay, nothing deleted."
        case .security: "Okay, I left that setting alone."
        }
    }

    func askOwner(category: ComputerRiskCategory, reason: String, action: ComputerAction, element: UIElement?, obs: Observation, run: Run) async -> Bool {
        let host = obs.url.flatMap { URL(string: $0)?.host }.flatMap { $0.isEmpty ? nil : $0 }
        let place = host ?? obs.windowTitle.map { String($0.prefix(50)) } ?? run.target?.name ?? obs.app
        var fields: [ComputerConfirmation.Field] = []
        let button = element?.label ?? action.keys ?? "Return"
        let spoken: String
        switch category {
        case .submit:
            fields = run.filled.map { .init($0.0, $0.1) }
            spoken = fields.isEmpty ? "Submit this?" : "Submit with these \(fields.count) answers?"
        case .send, .post:
            let text = action.text ?? run.lastTyped ?? ""
            if !text.isEmpty { fields.append(.init("Message", text)) }
            spoken = category == .send ? "Send this in \(run.target?.name ?? place)?" : "Post this?"
        case .pay:
            fields = run.filled.map { .init($0.0, $0.1) }
            spoken = "This pays or books something. Go ahead?"
        case .delete:
            spoken = "Delete this?"
        case .security:
            spoken = "Change this security setting?"
        }
        fields.append(.init("Action", "\(category.title): \(button.prefix(60)) on \(place)"))
        let c = ComputerConfirmation(category: category, title: "\(category.title) on \(place)", spoken: spoken, fields: fields, reason: reason)
        let confirm = run.confirm
        return await ConfirmRace.run(timeout: config.limits.confirmTimeout) { await confirm(c) }
    }

    // MARK: Skills

    /// Cheap pre-check before the first perception (the host of a web page is only known after it).
    func mayHaveSkill(_ run: Run) -> Bool {
        guard config.useSkills, config.forceLayer == nil, let target = run.target, let skills = deps.skills else { return false }
        return skills.all.contains { $0.app == target.name }
    }

    /// Replays a cached trace with verification. nil → fall back to planning (state so far stays in history).
    func replay(_ run: inout Run) async throws -> ComputerRunResult? {
        var obs = try await perceive(&run)
        let host = obs.url.flatMap { URL(string: $0)?.host }
        guard let target = run.target, let best = deps.skills?.lookup(app: target.name, host: host, task: run.task) else { return nil }
        run.progress("Using what worked last time")
        let executor = ActionExecutor(channel: run.channel, handles: handles, target: run.target, cursor: run.cursor)
        for (i, step) in best.steps.enumerated() {
            try Task.checkCancellation()
            if let limit = checkLimits(run) { return limit }
            var el: UIElement?
            if let d = step.target {
                el = d.resolve(in: obs.elements)
                if el == nil {
                    obs = try await perceive(&run)
                    el = d.resolve(in: obs.elements)
                }
                guard el != nil else {
                    run.history.append(.init(ok: false, text: "saved steps stopped matching at step \(i + 1) (\(d.label.prefix(40)))"))
                    deps.skills?.markFailure(best)
                    return nil
                }
            }
            let a = step.action(id: el?.id)
            let decision = RiskClassifier.classify(a, target: el, app: target.name, url: obs.url)
            if case .refuse = decision { deps.skills?.markFailure(best); return nil }
            if case .confirm(let cat, let reason) = decision {
                guard await askOwner(category: cat, reason: reason, action: a, element: el, obs: obs, run: run) else {
                    return .init(status: .declined, message: Self.declinedLine(cat))
                }
            }
            let r = try await runOne(a, el, obs: obs, executor: executor)
            record(a, el, r, obs: obs, run: &run, risk: decision.needsConfirmation ? "confirmed" : "safe", ms: 0)
            guard r.ok else { deps.skills?.markFailure(best); return nil }
            if a.changesScreen { obs = try await perceive(&run) }
        }
        run.usedSkill = true
        deps.skills?.record(best)
        // One planner round confirms the end state (cheap, and catches a page that changed).
        return nil
    }

    // MARK: Gemini computer use (hard screens)

    func runCUA(_ run: inout Run) async throws -> ComputerRunResult {
        guard let gemini = deps.gemini else { return .init(status: .blocked, message: "I can't see this screen well enough to work in it.") }
        guard let target = run.target else { throw ComputerError.noWindow("The app") }
        try await AppTargeting.activate(target)
        if run.lastBase == nil, let ch = run.channel { run.lastBase = try? await DOMPerceiver(channel: ch).perceive(app: target.name) }
        var shot = try await captureForCUA(target)
        let done = run.history.filter(\.ok).suffix(10).map(\.text).joined(separator: "; ")
        var session = CUASession(model: config.cuaModels.first ?? ModelID("gemini-3.5-flash"), task: run.task, facts: run.facts, browser: target.isChrome)
        var context = ""
        if let b = run.lastBase {
            context = "\nThe right app and page are already open: \(b.windowTitle ?? target.name)\(b.url.map { " (\($0.prefix(100)))" } ?? ""). "
                + "Work on what you see; don't navigate away."
        }
        session.start(task: run.task + context + (done.isEmpty ? "" : "\nAlready done: \(done)"), screenshot: shot)
        var models = config.cuaModels
        while true {
            try Task.checkCancellation()
            if let limit = checkLimits(run) { return limit }
            run.steps += 1
            let t0 = ContinuousClock.now
            var reply: OmiLLM.JSONValue?
            var usedModel: ModelID?
            var lastError: (any Error)?
            for m in models {
                do {
                    reply = try await gemini.generateContent(body: session.body(), model: m)
                    usedModel = m
                    break
                } catch let e as LLMError {
                    lastError = e
                    if case .http(let status, _, _) = e, status == 503 || status == 429 || status == 404 || status == 500 { continue }
                    throw e
                }
            }
            guard let reply, let usedModel else { throw lastError ?? ComputerError.unsupported("The computer-use model is unavailable.") }
            if usedModel != models.first { models = [usedModel] + models.filter { $0 != usedModel } }
            let planMs = Int((ContinuousClock.now - t0).milliseconds)
            let usage = CUASession.usage(reply)
            let cost = await deps.llm.ledger?.cost(model: usedModel, usage: usage) ?? 0
            await deps.llm.ledger?.add(cost, taskID: run.id)
            guard let content = reply["candidates"]?[0]?["content"] else {
                return .init(status: .failed, message: "The computer-use model returned nothing.")
            }
            session.appendModel(content)
            let calls = CUAParser.calls(in: content)
            if calls.isEmpty {
                run.timings.append(StepTiming(layer: .cua, perceiveMs: 0, planMs: planMs, actMs: 0, actions: 0, costINR: cost, model: usedModel.rawValue))
                let text = Self.clean(CUAParser.text(in: content))
                return .init(status: Self.soundsBlocked(text) ? .blocked : .done, message: text.isEmpty ? "Done." : String(text.prefix(200)))
            }
            let ta = ContinuousClock.now
            var results: [(call: CUACall, error: String?, acknowledged: Bool)] = []
            for call in calls {
                try Task.checkCancellation()
                if let intent = call.intent, !intent.isEmpty { run.progress(Self.clean(String(intent.prefix(80)))) }
                let (err, ack, stop) = try await performCUA(call, frame: shot.frame, run: &run)
                if let stop {
                    run.timings.append(StepTiming(layer: .cua, perceiveMs: 0, planMs: planMs, actMs: 0, actions: results.count, costINR: cost, model: usedModel.rawValue))
                    return stop
                }
                results.append((call, err, ack))
            }
            let tp = ContinuousClock.now
            try await Task.sleep(for: .milliseconds(350))
            shot = try await captureForCUA(target)
            let perceiveMs = Int((ContinuousClock.now - tp).milliseconds)
            var url: String?
            if let ch = run.channel, let d = try? await ch.call("tabs.active", args: Data("{}".utf8), timeout: .seconds(2)),
               let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { url = o["url"] as? String }
            session.appendResults(results, url: url, screenshot: shot)
            run.timings.append(StepTiming(layer: .cua, perceiveMs: perceiveMs, planMs: planMs, actMs: Int((tp - ta).milliseconds),
                                          actions: calls.count, costINR: cost, model: usedModel.rawValue))
        }
    }

    /// The computer-use model ends with plain text; "I cannot ..." means it gave up.
    static func soundsBlocked(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["cannot", "can't", "unable", "not allowed", "need you to", "please type", "please enter"].contains { lower.contains($0) }
    }

    func captureForCUA(_ target: TargetApp) async throws -> Screenshot {
        // Match the AX front window so helper windows (popups, omnibox) are never captured instead.
        let near = AXPerceiver.window(of: target.pid)?.frame
        var captured: (CGImage, CGRect)?
        for attempt in 0..<3 {
            do {
                captured = try await ScreenCapture.captureWindow(pid: target.pid, near: near, maxSide: 1280)
                break
            } catch let e as ComputerError where e != .permission("Screen Recording") && attempt < 2 {
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        guard let (image, frame) = captured else { throw ComputerError.noWindow(target.name) }
        if let dir = ProcessInfo.processInfo.environment["OMI_COMPUTER_DEBUG_DIR"], let png = ScreenCapture.png(image) {
            try? png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("cua-\(Int(Date().timeIntervalSince1970 * 1000)).png"))
        }
        guard let data = ScreenCapture.png(image) else { throw ComputerError.unsupported("Couldn't encode the screenshot.") }
        return Screenshot(data: data, mimeType: "image/png", pixelSize: CGSize(width: image.width, height: image.height), frame: frame)
    }

    /// Element under a screen point (for risk checks on coordinate clicks).
    static func elementAt(_ p: CGPoint) -> UIElement? {
        var el: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &el) == .success, let el else { return nil }
        let n = AXNode(el)
        let role = AXPerceiver.interactiveRoles[n.role ?? ""] ?? "other"
        let label = n.title ?? n.desc ?? n.value ?? ""
        return UIElement(id: "p", role: role, label: String(label.prefix(80)), secure: n.subrole == "AXSecureTextField")
    }

    /// Runs one computer-use call. Returns (error for the model, safety acknowledged, stop result).
    func performCUA(_ call: CUACall, frame: CGRect, run: inout Run) async throws -> (String?, Bool, ComputerRunResult?) {
        let point = { (x: Double, y: Double) in Geometry.screenPoint(normalizedX: x, y: y, in: frame) }
        var asAction: ComputerAction
        var target: UIElement?
        switch call.action {
        case .click(let x, let y, _, _):
            asAction = ComputerAction(op: .clickPoint, x: x, y: y)
            target = Self.elementAt(point(x, y))
        case .type(let text, let x, let y, let enter, _):
            asAction = ComputerAction(op: .type, text: text, enter: enter)
            if let x, let y { target = Self.elementAt(point(x, y)) }
            if target == nil, Self.focusedIsSecure() { target = UIElement(id: "f", role: "textbox", label: "focused", secure: true) }
        case .key(let k): asAction = ComputerAction(op: .key, keys: k)
        case .navigate(let u): asAction = ComputerAction(op: .openURL, url: u)
        default: asAction = ComputerAction(op: .wait)
        }
        var decision = RiskClassifier.classify(asAction, target: target, app: run.target?.name ?? "", hint: call.intent)
        if call.needsConfirmation, !decision.needsConfirmation, case .autonomous = decision {
            decision = .confirm(.submit, reason: call.safetyExplanation ?? "The model flagged this step")
        }
        var acknowledged = false
        let obs = Observation(layer: .cua, app: run.target?.name ?? "", windowFrame: frame)
        switch decision {
        case .refuse(let why):
            record(asAction, target, .fail(why), obs: obs, run: &run, risk: "refused", ms: 0)
            return (nil, false, .init(status: .blocked, message: why))
        case .confirm(let cat, let reason):
            let ok = await askOwner(category: cat, reason: reason, action: asAction, element: target ?? UIElement(id: "p", role: "button", label: call.intent ?? "this"),
                                    obs: obs, run: run)
            guard ok else {
                record(asAction, target, .fail("owner said no"), obs: obs, run: &run, risk: cat.rawValue, ms: 0)
                return (nil, false, .init(status: .declined, message: Self.declinedLine(cat)))
            }
            acknowledged = call.needsConfirmation
        case .autonomous: break
        }
        let t = ContinuousClock.now
        var failure: String?
        switch call.action {
        case .click(let x, let y, let count, let right):
            await InputSynth.click(at: point(x, y), button: right ? .right : .left, count: count)
        case .move(let x, let y): InputSynth.move(to: point(x, y))
        case .type(let text, let x, let y, let enter, let clear):
            if let x, let y {
                await InputSynth.click(at: point(x, y))
                try await Task.sleep(for: .milliseconds(60))
            }
            if clear { try? InputSynth.key("cmd+a"); try? InputSynth.key("delete") }
            try await InputSynth.type(text)
            if enter { try? InputSynth.key("enter") }
        case .key(let k):
            do { try InputSynth.key(k) } catch { failure = "unknown key \(k)" }
        case .scroll(let x, let y, let dir, let px):
            let p = (x != nil && y != nil) ? point(x!, y!) : Geometry.center(frame)
            let lines = Int32(max(1, px / 40))
            switch dir {
            case "up": InputSynth.scroll(at: p, lines: -lines)
            case "left": InputSynth.scroll(at: p, lines: 0, horizontal: -lines)
            case "right": InputSynth.scroll(at: p, lines: 0, horizontal: lines)
            default: InputSynth.scroll(at: p, lines: lines)
            }
        case .drag(let fx, let fy, let tx, let ty): await InputSynth.drag(from: point(fx, fy), to: point(tx, ty))
        case .wait(let s): try await Task.sleep(for: .milliseconds(Int(min(s, 5) * 1000)))
        case .navigate(let u):
            if let ch = run.channel { _ = try? await ActionExecutor(channel: ch, handles: handles, target: run.target, cursor: run.cursor).navigate(u) } else { failure = "can't navigate here" }
        case .back: try? InputSynth.key("cmd+[")
        case .forward: try? InputSynth.key("cmd+]")
        case .screenshot: break
        case .unsupported(let name): failure = "\(name) is not supported on this Mac"
        }
        record(asAction, target, failure.map { .fail($0) } ?? .done, obs: obs, run: &run,
               risk: acknowledged ? "confirmed" : "safe", ms: Int((ContinuousClock.now - t).milliseconds))
        return (failure, acknowledged, nil)
    }
}

/// First of (owner's answer, timeout, cancellation) wins; a card that never answers can't hang the run (no answer = no).
enum ConfirmRace {
    final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var cont: CheckedContinuation<Bool, Never>?
        init(_ c: CheckedContinuation<Bool, Never>) { cont = c }
        func fire(_ v: Bool) {
            lock.lock()
            let c = cont
            cont = nil
            lock.unlock()
            c?.resume(returning: v)
        }
    }

    static func run(timeout: Duration, _ op: @escaping @Sendable () async -> Bool) async -> Bool {
        let holder = Holder()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                let once = Once(c)
                holder.set(once)
                let work = Task { once.fire(await op()) }
                Task {
                    try? await Task.sleep(for: timeout)
                    once.fire(false)
                    work.cancel()
                }
            }
        } onCancel: {
            holder.get()?.fire(false)
        }
    }

    final class Holder: @unchecked Sendable {
        private let lock = NSLock()
        private var once: Once?
        func set(_ o: Once) { lock.lock(); once = o; lock.unlock() }
        func get() -> Once? { lock.lock(); defer { lock.unlock() }; return once }
    }
}
