import Foundation
import IOKit.pwr_mgt
import OmiFoundation
import OmiLLM

/// Long, multi-step work ("open my GitHub, open nument-mac, tell me the 7th commit", "find the invoice and WhatsApp
/// it to Rahul") runs here, in the background, on the thinking model with a long budget, while the owner keeps
/// talking to Omi. Each task gets its own worker runtime (fresh working memory, same tools and confirmations).
public actor BackgroundTasks {
    public enum Status: String, Sendable, Equatable { case running, done, failed, cancelled }

    public struct Info: Sendable, Equatable, Identifiable {
        public let id: String
        public let goal: String
        public var status: Status
        /// The latest step ("Reading commits of nument-mac").
        public var progress: String
        /// What Omi says when it finishes (the answer itself).
        public var result: String?
        public let started: Date
    }

    public enum Update: Sendable, Equatable {
        case started(Info)
        case progress(Info)
        case finished(Info)
    }

    /// Builds a worker runtime for one task (long budgets, the `hard` model, no `task.*` tools).
    public typealias WorkerFactory = @Sendable () -> AgentRuntime?

    private var factory: WorkerFactory?
    private var tasks: [String: (info: Info, job: Task<Void, Never>, runtime: AgentRuntime)] = [:]
    private var order: [String] = []
    public nonisolated let updates: AsyncStream<Update>
    private let sink: AsyncStream<Update>.Continuation
    /// At most this many tasks run at once.
    public let maxConcurrent: Int

    public init(maxConcurrent: Int = 3) {
        self.maxConcurrent = maxConcurrent
        (updates, sink) = AsyncStream.makeStream(of: Update.self, bufferingPolicy: .bufferingNewest(64))
    }

    public func setFactory(_ f: @escaping WorkerFactory) { factory = f }

    public var running: [Info] { order.compactMap { tasks[$0]?.info }.filter { $0.status == .running } }
    public var recent: [Info] { order.suffix(5).compactMap { tasks[$0]?.info } }

    /// Starts `goal`; nil with a reason when it can't start.
    public func start(goal: String, live: LiveContext) -> Result<Info, StartError> {
        guard let factory, let runtime = factory() else { return .failure(.unavailable) }
        guard running.count < maxConcurrent else { return .failure(.busy(running.map(\.goal))) }
        let id = "bg-" + UUID().uuidString.prefix(6).lowercased()
        let info = Info(id: id, goal: goal, status: .running, progress: "Starting", result: nil, started: Date())
        let input = AgentInput(Self.brief(goal), language: .english, source: .typed, live: live)
        let job = Task { [weak self] in
            var spoken = ""
            var display = ""
            var outcome: TurnOutcome?
            for await event in await runtime.handle(input) {
                switch event {
                case .spokenDelta(let t): spoken += t
                case .displayDelta(let t): display += t
                case .stepStarted(let s): await self?.progress(id, Self.label(s.tool))
                case .stepProgress(_, let line): await self?.progress(id, line)
                case .done(let o): outcome = o
                default: break
                }
            }
            await self?.finish(id, outcome: outcome, spoken: spoken, display: display)
        }
        tasks[id] = (info, job, runtime)
        order.append(id)
        updateAwake()
        sink.yield(.started(info))
        Log.event(.agent, "background_task_started")
        return .success(info)
    }

    public enum StartError: Error, Equatable {
        case unavailable
        case busy([String])
    }

    /// Cancels the given task, or the newest running one.
    @discardableResult
    public func cancel(id: String? = nil) async -> Info? {
        guard let key = id ?? running.last?.id, let entry = tasks[key], entry.info.status == .running else { return nil }
        entry.job.cancel()
        await entry.runtime.cancel()
        var info = entry.info
        info.status = .cancelled
        tasks[key]?.info = info
        sink.yield(.finished(info))
        updateAwake()
        return info
    }

    private func progress(_ id: String, _ line: String) {
        guard var info = tasks[id]?.info, info.status == .running else { return }
        info.progress = line
        tasks[id]?.info = info
        sink.yield(.progress(info))
    }

    private func finish(_ id: String, outcome: TurnOutcome?, spoken: String, display: String) {
        guard var info = tasks[id]?.info, info.status == .running else { return }
        let said = (outcome?.spoken.isEmpty == false ? outcome!.spoken : spoken).trimmingCharacters(in: .whitespacesAndNewlines)
        switch outcome?.status {
        case .answered?, .ruleExecuted?: info.status = .done
        case .cancelled?: info.status = .cancelled
        case .needsInput?: info.status = .done   // it asked something: the question is the result
        default: info.status = .failed
        }
        info.result = said.isEmpty ? (info.status == .done ? "Done." : "I couldn't finish that.") : said
        if !display.isEmpty, info.status == .done { info.progress = display }
        tasks[id]?.info = info
        sink.yield(.finished(info))
        Log.event(.agent, "background_task_finished", ["status": .identifier(info.status.rawValue)])
        updateAwake()
    }

    /// Keeps the Mac from idle-sleeping while any task runs (long and overnight jobs), released when none do.
    private var awake: IOPMAssertionID = 0
    private func updateAwake() {
        if !running.isEmpty, awake == 0 {
            var id: IOPMAssertionID = 0
            if IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                           "Nument is finishing a background task" as CFString, &id) == kIOReturnSuccess { awake = id }
        } else if running.isEmpty, awake != 0 {
            IOPMAssertionRelease(awake)
            awake = 0
        }
    }

    /// The worker's instructions around the owner's goal.
    static func brief(_ goal: String) -> String {
        // "In the background, …" was the owner's routing words; left in, the worker tried to background it again.
        let goal = goal.replacingOccurrences(of: #"(?i)^\s*(?:in the background|in background|background mein)[,:]?\s*"#, with: "",
                                             options: .regularExpression)
        return """
        Background task: \(goal)
        Work through every step yourself with your tools (terminal, scripts, GitHub, browser, apps) and check each \
        result before moving on. Don't ask unless you're truly stuck. Finish with the answer itself in one or two \
        spoken sentences.
        """
    }

    /// "github.commits" → "Github commits".
    static func label(_ tool: String) -> String {
        let words = tool.replacingOccurrences(of: ".", with: " ").replacingOccurrences(of: "_", with: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }
}
