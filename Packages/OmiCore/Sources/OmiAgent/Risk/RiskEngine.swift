import Foundation
import OmiLLM
import OmiPrivacy
import OmiTools

/// The risk of one concrete tool call (Step 13.6 / 27.1).
public struct RiskAssessment: Sendable, Equatable {
    /// max(static, dynamic, model-suggested).
    public var level: OmiLLM.RiskLevel
    public var reasons: [String]
    /// Lines shown on the confirmation card ("This address came from the web page, not from you.").
    public var warnings: [String]
    /// Never run (shell refusals).
    public var refused: Bool

    public init(level: OmiLLM.RiskLevel, reasons: [String] = [], warnings: [String] = [], refused: Bool = false) {
        self.level = level
        self.reasons = reasons
        self.warnings = warnings
        self.refused = refused
    }

    /// Risky and critical actions, and anything with a warning, need the owner's approval.
    public var needsConfirmation: Bool { !refused && (level >= .risky || !warnings.isEmpty) }
    /// Critical: ⏎ + Touch ID, never voice alone.
    public var requiresStrongAuth: Bool { level == .critical }
}

/// Static + dynamic risk rules. Pure; the final level is never below any input level.
public struct RiskEngine: Sendable {
    /// More recipients/files than this → critical (mass action).
    public var massActionThreshold: Int
    /// The owner's own email domains; other domains get a warning line on sends.
    public var ownerDomains: Set<String>

    public init(massActionThreshold: Int = 5, ownerDomains: Set<String> = []) {
        self.massActionThreshold = massActionThreshold
        self.ownerDomains = Set(ownerDomains.map { $0.lowercased() })
    }

    static let recipientKeys = ["to", "recipients", "attendees", "cc", "bcc"]
    static let moneyPattern = #"(₹|\brs\.?\s?\d|\binr\b|\brupees?\b|\bupi\b|\bpay(ment|ing)?\b|\bpaid\b|\btransfer\b|\$\s?\d)"#
    static let paymentURLPattern = #"(checkout|payment|/pay\b|razorpay|paytm|billdesk|stripe\.com|paypal)"#

    /// - Parameters:
    ///   - modelSuggested: a level the model asked for (it can only raise).
    ///   - taint: untrusted vs owner text seen in this session.
    public func assess(
        _ tool: ToolDefinition, arguments: ToolArguments, modelSuggested: OmiLLM.RiskLevel? = nil,
        taint: TaintTracker = TaintTracker()
    ) -> RiskAssessment {
        var level = tool.risk
        var reasons: [String] = []
        var warnings: [String] = []

        if let dynamic = tool.dynamicRisk?(arguments) {
            if dynamic.refused {
                return RiskAssessment(level: .critical, reasons: [dynamic.reason ?? "Refused"], refused: true)
            }
            if dynamic.level > level, let reason = dynamic.reason { reasons.append(reason) }
            level = max(level, dynamic.level)
        }

        // Recipients: count, mass actions, external domains.
        let recipients = Self.recipientKeys.flatMap { arguments.strings($0) }
            .flatMap { $0.split(whereSeparator: { $0 == "," || $0 == ";" }).map { $0.trimmingCharacters(in: .whitespaces) } }
            .filter { !$0.isEmpty }
        if recipients.count > massActionThreshold {
            level = max(level, .critical)
            reasons.append("Goes to \(recipients.count) people")
        }
        if tool.sendsContent, !ownerDomains.isEmpty {
            for r in recipients {
                guard let at = r.lastIndex(of: "@") else { continue }
                let domain = r[r.index(after: at)...].lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ">"))
                if !ownerDomains.contains(domain) {
                    warnings.append("\(r) is outside your organisation.")
                }
            }
        }

        // Money words in text being sent → at least risky.
        if tool.sendsContent, arguments.allStrings.contains(where: { Self.matches($0, Self.moneyPattern) }) {
            if level < .risky { reasons.append("Mentions money") }
            level = max(level, .risky)
        }

        // Payment pages → critical.
        if tool.sideEffects, arguments.allStrings.contains(where: { $0.contains("://") && Self.matches($0, Self.paymentURLPattern) }) {
            level = max(level, .critical)
            reasons.append("Looks like a payment page")
        }

        // Taint (Step 12.7): values that came only from content others wrote.
        if tool.sideEffects {
            let tainted0 = taint.taintedValues(in: arguments.allStrings)
            // A command that can only read or add new files (cp -n of names listed by ls) can't be steered into harm.
            let harmlessShell = tool.name == "shell.run" && arguments.string("command").map {
                let c = CommandRisk.classify($0, cwd: arguments.string("cwd")); return c == .readOnly || c == .additive
            } == true
            let tainted = harmlessShell ? [] : tainted0
            for value in tainted {
                let line = TaintTracker.warning(for: value)
                if !warnings.contains(line) { warnings.append(line) }
            }
            if !tainted.isEmpty { level = max(level, .risky) }
        }

        if let modelSuggested, modelSuggested > level {
            level = modelSuggested
            reasons.append("Marked sensitive")
        }
        return RiskAssessment(level: level, reasons: reasons, warnings: warnings)
    }

    static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Parses a model-suggested level (`"_risk": "critical"`).
    static func parseSuggested(_ value: JSONValue?) -> RiskLevel? {
        value?.stringValue.flatMap { RiskLevel(rawValue: $0.lowercased()) }
    }
}
