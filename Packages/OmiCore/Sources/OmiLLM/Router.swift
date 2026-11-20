import Foundation
import OmiFoundation

/// `App/Resources/models-llm.json`: model capabilities and job routes (Step 11.4). Model IDs live only here.
public struct RoutingTable: Codable, Sendable, Equatable {
    public struct ModelConfig: Codable, Sendable, Equatable {
        public var provider: ProviderID
        /// Reasoning efforts the model accepts (requests are clamped to these). Empty = send none.
        public var efforts: [ReasoningEffort]
        public var firstTokenTimeoutMs: Int
        public var vision: Bool
        /// Free-text remark (availability, quirks).
        public var note: String?

        public init(provider: ProviderID, efforts: [ReasoningEffort], firstTokenTimeoutMs: Int, vision: Bool = false) {
            self.provider = provider
            self.efforts = efforts
            self.firstTokenTimeoutMs = firstTokenTimeoutMs
            self.vision = vision
        }
    }

    public struct Choice: Codable, Sendable, Equatable {
        public var model: String
        public var effort: ReasoningEffort?

        public init(model: String, effort: ReasoningEffort? = nil) {
            self.model = model
            self.effort = effort
        }
    }

    public struct JobRoute: Codable, Sendable, Equatable {
        public var primary: Choice
        public var fallback: Choice?
        public var maxOutputTokens: Int?
        public var note: String?

        public init(primary: Choice, fallback: Choice? = nil, maxOutputTokens: Int? = nil, note: String? = nil) {
            self.primary = primary
            self.fallback = fallback
            self.maxOutputTokens = maxOutputTokens
            self.note = note
        }
    }

    public var version: Int
    public var models: [String: ModelConfig]
    public var jobs: [String: JobRoute]
    /// Job escalation (`agent` → `hard`) when the owner says "think harder", plans grow, or tools keep failing.
    public var escalation: [String: String]

    public init(version: Int = 1, models: [String: ModelConfig], jobs: [String: JobRoute], escalation: [String: String] = [:]) {
        self.version = version
        self.models = models
        self.jobs = jobs
        self.escalation = escalation
    }

    public static func decode(_ data: Data) throws -> RoutingTable {
        let table = try JSONDecoder().decode(RoutingTable.self, from: data)
        try table.validate()
        return table
    }

    public static func load(from url: URL) throws -> RoutingTable {
        try decode(Data(contentsOf: url))
    }

    public func route(for job: Job) -> JobRoute? { jobs[job.rawValue] }

    public func escalated(_ job: Job) -> Job? { escalation[job.rawValue].flatMap(Job.init(rawValue:)) }

    /// Every job routes to known models with accepted efforts.
    public func validate() throws {
        for (name, route) in jobs {
            guard Job(rawValue: name) != nil else { throw RoutingError.unknownJob(name) }
            for choice in [route.primary] + (route.fallback.map { [$0] } ?? []) {
                guard let model = models[choice.model] else { throw RoutingError.unknownModel(choice.model) }
                if let effort = choice.effort, !model.efforts.isEmpty, !model.efforts.contains(effort) {
                    throw RoutingError.unsupportedEffort(model: choice.model, effort: effort.rawValue)
                }
            }
        }
    }

    public enum RoutingError: Error, Equatable {
        case unknownJob(String)
        case unknownModel(String)
        case unsupportedEffort(model: String, effort: String)
    }
}

/// One concrete place to send a request.
public struct RouteTarget: Sendable, Equatable {
    public let provider: ProviderID
    public let model: ModelID
    public let effort: ReasoningEffort?
    public let supportedEfforts: [ReasoningEffort]
    public let firstTokenTimeout: Duration
    public let maxOutputTokens: Int?
    public let isFallback: Bool
}

/// Per-provider circuit breaker (Step 11.4): ≥ `threshold` failures within `window` opens it for `cooldown`;
/// afterwards one trial request is let through (half-open) — success closes it, failure re-opens it.
public struct CircuitBreaker: Sendable, Equatable {
    public struct Config: Sendable, Equatable {
        public var threshold: Int
        public var window: Duration
        public var cooldown: Duration

        public init(threshold: Int = 3, window: Duration = .seconds(60), cooldown: Duration = .seconds(120)) {
            self.threshold = threshold
            self.window = window
            self.cooldown = cooldown
        }

        public static let standard = Config()
    }

    public enum State: Sendable, Equatable {
        case closed
        case open(until: Date)
        case halfOpen
    }

    public let config: Config
    public private(set) var failures: [Date] = []
    private var openUntil: Date?
    private var trialInFlight = false

    public init(config: Config = .standard) {
        self.config = config
    }

    public func state(at now: Date) -> State {
        guard let openUntil else { return .closed }
        return now < openUntil ? .open(until: openUntil) : .halfOpen
    }

    /// Whether a request may go out now. In half-open state only one trial is admitted.
    public mutating func allowRequest(at now: Date) -> Bool {
        switch state(at: now) {
        case .closed: return true
        case .open: return false
        case .halfOpen:
            if trialInFlight { return false }
            trialInFlight = true
            return true
        }
    }

    /// Non-mutating availability check (does not reserve the half-open trial).
    public func isAvailable(at now: Date) -> Bool {
        switch state(at: now) {
        case .closed: return true
        case .open: return false
        case .halfOpen: return !trialInFlight
        }
    }

    /// Gives back a half-open trial that ended without a verdict (cancelled, bad request).
    public mutating func releaseTrial() {
        trialInFlight = false
    }

    public mutating func recordSuccess(at now: Date) {
        failures.removeAll()
        openUntil = nil
        trialInFlight = false
    }

    public mutating func recordFailure(at now: Date) {
        if case .halfOpen = state(at: now) {
            trialInFlight = false
            openUntil = now.addingTimeInterval(config.cooldown.timeInterval)
            failures.removeAll()
            return
        }
        let cutoff = now.addingTimeInterval(-config.window.timeInterval)
        failures.removeAll { $0 <= cutoff }
        failures.append(now)
        if failures.count >= config.threshold {
            openUntil = now.addingTimeInterval(config.cooldown.timeInterval)
            failures.removeAll()
        }
    }
}

/// Picks models for jobs and tracks provider health.
public actor Router {
    public private(set) var table: RoutingTable
    private let clock: any OmiClock
    private let breakerConfig: CircuitBreaker.Config
    private var breakers: [ProviderID: CircuitBreaker] = [:]

    public init(table: RoutingTable, clock: any OmiClock = SystemClock(), breaker: CircuitBreaker.Config = .standard) {
        self.table = table
        self.clock = clock
        self.breakerConfig = breaker
    }

    public func update(table: RoutingTable) {
        self.table = table
    }

    /// Primary then fallback, skipping providers whose circuit is open. Throws when nothing is available.
    public func targets(for job: Job) throws -> [RouteTarget] {
        guard let route = table.route(for: job) else { throw LLMError.noProvider(ProviderID("route:\(job.rawValue)")) }
        let now = clock.now
        var out: [RouteTarget] = []
        for (choice, isFallback) in [(route.primary, false)] + (route.fallback.map { [($0, true)] } ?? []) {
            guard let model = table.models[choice.model] else { continue }
            guard (breakers[model.provider] ?? CircuitBreaker(config: breakerConfig)).isAvailable(at: now) else {
                continue
            }
            out.append(
                RouteTarget(
                    provider: model.provider, model: ModelID(choice.model), effort: choice.effort,
                    supportedEfforts: model.efforts, firstTokenTimeout: .milliseconds(model.firstTokenTimeoutMs),
                    maxOutputTokens: route.maxOutputTokens, isFallback: isFallback))
        }
        guard !out.isEmpty else { throw LLMError.allProvidersUnavailable }
        return out
    }

    /// Reserves an attempt on `provider` (in half-open state only one trial is admitted). Call right before sending.
    public func acquire(_ provider: ProviderID) -> Bool {
        var breaker = breakers[provider] ?? CircuitBreaker(config: breakerConfig)
        let allowed = breaker.allowRequest(at: clock.now)
        breakers[provider] = breaker
        return allowed
    }

    public func isAvailable(_ provider: ProviderID) -> Bool {
        (breakers[provider] ?? CircuitBreaker(config: breakerConfig)).isAvailable(at: clock.now)
    }

    public func state(of provider: ProviderID) -> CircuitBreaker.State {
        (breakers[provider] ?? CircuitBreaker(config: breakerConfig)).state(at: clock.now)
    }

    /// Ends an attempt that says nothing about provider health.
    public func release(_ provider: ProviderID) {
        breakers[provider]?.releaseTrial()
    }

    public func reportSuccess(_ provider: ProviderID) {
        var breaker = breakers[provider] ?? CircuitBreaker(config: breakerConfig)
        breaker.recordSuccess(at: clock.now)
        breakers[provider] = breaker
    }

    public func reportFailure(_ provider: ProviderID) {
        var breaker = breakers[provider] ?? CircuitBreaker(config: breakerConfig)
        let wasOpen: Bool
        if case .open = breaker.state(at: clock.now) { wasOpen = true } else { wasOpen = false }
        breaker.recordFailure(at: clock.now)
        breakers[provider] = breaker
        if !wasOpen, case .open = breaker.state(at: clock.now) {
            Log.event(.llm, "circuit_open", ["provider": .identifier(provider.rawValue)], level: .notice)
        }
    }
}

/// When to escalate `.agent` → `.hard` (Step 11.4).
public enum Escalation {
    static let phrases = [
        "think harder", "think properly", "think carefully", "think it through", "properly soch", "soch ke",
        "sochke", "dhyan se soch", "dimag laga",
    ]

    public static func shouldEscalate(userText: String, plannedSteps: Int = 0, consecutiveToolFailures: Int = 0)
        -> Bool
    {
        if plannedSteps > 6 || consecutiveToolFailures >= 2 { return true }
        let text = userText.lowercased()
        return phrases.contains { text.contains($0) }
    }
}
