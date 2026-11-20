import Foundation
import OmiFoundation

/// `App/Resources/prices.json`: USD per 1M tokens (Step 11.7).
public struct PriceTable: Codable, Sendable, Equatable {
    public struct ModelPrice: Codable, Sendable, Equatable {
        public var input: Double
        /// nil → cached input is billed at the input price.
        public var cachedInput: Double?
        public var output: Double

        public init(input: Double, cachedInput: Double? = nil, output: Double) {
            self.input = input
            self.cachedInput = cachedInput
            self.output = output
        }
    }

    public var version: Int
    public var currency: String
    public var fxINRperUSD: Double
    public var models: [String: ModelPrice]

    public init(version: Int = 1, currency: String = "USD", fxINRperUSD: Double = 88, models: [String: ModelPrice]) {
        self.version = version
        self.currency = currency
        self.fxINRperUSD = fxINRperUSD
        self.models = models
    }

    public static func decode(_ data: Data) throws -> PriceTable {
        try JSONDecoder().decode(PriceTable.self, from: data)
    }

    public static func load(from url: URL) throws -> PriceTable {
        try decode(Data(contentsOf: url))
    }

    /// USD for one call; nil when the model has no price.
    public func costUSD(model: ModelID, usage: Usage) -> Double? {
        guard let price = models[model.rawValue] else { return nil }
        let cached = min(max(usage.cachedTokens, 0), usage.inputTokens)
        let uncached = usage.inputTokens - cached
        let micro =
            Double(uncached) * price.input + Double(cached) * (price.cachedInput ?? price.input)
            + Double(usage.outputTokens) * price.output
        return micro / 1_000_000
    }

    /// INR for one call at `fx` (default: the table's rate; the app passes `llm.fxINRperUSD`).
    public func costINR(model: ModelID, usage: Usage, fx: Double? = nil) -> Double? {
        costUSD(model: model, usage: usage).map { $0 * (fx ?? fxINRperUSD) }
    }

    /// Rough worst-case INR before sending: ~4 chars/token, ~1,100 tokens per image, full output budget.
    public func estimateINR(model: ModelID, request: LLMRequest, fx: Double? = nil) -> Double? {
        var chars = 0
        var images = 0
        for message in request.messages {
            for part in message.parts {
                switch part {
                case .text(let t): chars += t.count
                case .image: images += 1
                case .toolCall(_, let name, let args, _): chars += name.count + args.count
                case .toolResult(_, _, let json, _): chars += json.count
                }
            }
        }
        for tool in request.tools {
            chars += tool.description.count + tool.schema.rendered(for: .openAIStrict).serialized().count
        }
        let usage = Usage(inputTokens: chars / 4 + images * 1_100, cachedTokens: 0, outputTokens: request.maxOutputTokens)
        return costINR(model: model, usage: usage, fx: fx)
    }
}

/// Running spend per day and per task with the caps from Settings → Routing (₹50/day, ₹5/task).
public actor CostLedger {
    public enum Decision: Sendable, Equatable {
        case allow
        /// Would exceed a cap: ask "This one might cost about ₹X. Go ahead?"
        case askApproval(estimateINR: Double)
        /// Today's spend already reached the daily cap (LLM-005).
        case dailyCapReached
    }

    public private(set) var prices: PriceTable
    public private(set) var fxINRperUSD: Double
    public private(set) var dailyCapINR: Double
    public private(set) var taskCapINR: Double
    private let clock: any OmiClock
    private var day: String
    private var daySpent: Double = 0
    private var taskSpent: [String: Double] = [:]

    public init(
        prices: PriceTable, fxINRperUSD: Double? = nil, dailyCapINR: Double = 50, taskCapINR: Double = 5,
        clock: any OmiClock = SystemClock()
    ) {
        self.prices = prices
        self.fxINRperUSD = fxINRperUSD ?? prices.fxINRperUSD
        self.dailyCapINR = dailyCapINR
        self.taskCapINR = taskCapINR
        self.clock = clock
        self.day = DayKey.string(for: clock.now)
    }

    public func configure(fxINRperUSD: Double? = nil, dailyCapINR: Double? = nil, taskCapINR: Double? = nil) {
        if let fxINRperUSD { self.fxINRperUSD = fxINRperUSD }
        if let dailyCapINR { self.dailyCapINR = dailyCapINR }
        if let taskCapINR { self.taskCapINR = taskCapINR }
    }

    public func update(prices: PriceTable) {
        self.prices = prices
    }

    /// Seeds today's total from the database (`LLMCallRepository.spend(since:)`) at launch.
    public func seed(todaySpentINR: Double) {
        rollIfNeeded()
        daySpent = todaySpentINR
    }

    public var todaySpentINR: Double {
        rollIfNeeded()
        return daySpent
    }

    public func spent(taskID: String) -> Double { taskSpent[taskID] ?? 0 }

    public func cost(model: ModelID, usage: Usage) -> Double? {
        prices.costINR(model: model, usage: usage, fx: fxINRperUSD)
    }

    public func estimate(model: ModelID, request: LLMRequest) -> Double? {
        prices.estimateINR(model: model, request: request, fx: fxINRperUSD)
    }

    public func check(estimateINR: Double, taskID: String?) -> Decision {
        rollIfNeeded()
        if daySpent >= dailyCapINR { return .dailyCapReached }
        if daySpent + estimateINR > dailyCapINR { return .askApproval(estimateINR: estimateINR) }
        if let taskID, (taskSpent[taskID] ?? 0) + estimateINR > taskCapINR {
            return .askApproval(estimateINR: estimateINR)
        }
        return .allow
    }

    public func add(_ inr: Double, taskID: String?) {
        rollIfNeeded()
        daySpent += inr
        if let taskID { taskSpent[taskID, default: 0] += inr }
    }

    private func rollIfNeeded() {
        let today = DayKey.string(for: clock.now)
        if today != day {
            day = today
            daySpent = 0
            taskSpent.removeAll()
        }
    }
}
