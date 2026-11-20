import Foundation

/// What one LLM call sent, for History → "What was sent" (Step 12.6). Stored in `outbound_audit` later.
public struct OutboundAuditSummary: Sendable, Codable, Hashable {
    public var taskID: String?
    /// Model display name ("gpt-6-luna").
    public var model: String
    public var date: Date
    /// Occurrences hidden, per kind.
    public var maskCounts: [MaskKind: Int]
    public var dataClasses: Set<DataClass>
    /// Short masked excerpt of what was sent.
    public var maskedExcerpt: String
    /// Number of tool outputs withheld entirely (never-send list, C3 without consent, C4).
    public var withheldCount: Int

    public static let excerptLimit = 400

    public init(taskID: String? = nil, model: String, date: Date = Date()) {
        self.taskID = taskID
        self.model = model
        self.date = date
        self.maskCounts = [:]
        self.dataClasses = []
        self.maskedExcerpt = ""
        self.withheldCount = 0
    }

    /// Adds one masked piece of the outbound payload.
    public mutating func add(_ result: MaskResult) {
        for (k, n) in result.counts { maskCounts[k, default: 0] += n }
        dataClasses.insert(result.dataClass)
        if result.withheld { withheldCount += 1 }
        if maskedExcerpt.count < Self.excerptLimit {
            let room = Self.excerptLimit - maskedExcerpt.count
            let piece = Minimizer.truncate(result.text, max: max(2, room))
            maskedExcerpt += (maskedExcerpt.isEmpty ? "" : "\n") + piece
        }
    }

    /// "Sent to gpt-6-luna: 3 names, 1 phone hidden" (Appendix K wording).
    public var line: String {
        let order: [MaskKind] = [.person, .phone, .email, .address, .amount, .link, .secret]
        let parts = order.compactMap { k -> String? in
            guard let n = maskCounts[k], n > 0 else { return nil }
            return "\(n) \(k.noun(n))"
        }
        if parts.isEmpty { return "Sent to \(model): nothing hidden" }
        return "Sent to \(model): \(parts.joined(separator: ", ")) hidden"
    }
}
