import CryptoKit
import Foundation
import OmiLLM

/// What the confirmation card shows (Step 13.7): the exact action, unmasked, plus one spoken line.
public struct ActionPreview: Sendable, Equatable, Identifiable {
    public struct Field: Sendable, Equatable {
        public let label: String
        public let value: String
        public init(label: String, value: String) {
            self.label = label
            self.value = value
        }
    }

    /// Hash of tool + exact arguments (Step 27.2): an edit produces a new hash and needs a new approval.
    public let id: String
    public let tool: String
    /// "Send email", "Run command", "Move 3 files to Trash".
    public let title: String
    /// One line for TTS: "Send this to Rahul?" / "Rahul ko bhej doon?".
    public let spokenPrompt: String
    public let fields: [Field]
    public let risk: OmiLLM.RiskLevel
    /// Why it needs approval ("Sends an email", "Writes files").
    public let reasons: [String]
    /// Warning lines, e.g. "This address came from the content Omi read, not from you."
    public let warnings: [String]
    /// Argument the card lets the owner edit inline (⌘E), e.g. "body" or "text".
    public let editableField: String?
    /// Critical actions need ⏎ + Touch ID; never voice alone (Step 13.7 / 27.2).
    public let requiresStrongAuth: Bool

    public init(
        id: String, tool: String, title: String, spokenPrompt: String, fields: [Field], risk: OmiLLM.RiskLevel,
        reasons: [String] = [], warnings: [String] = [], editableField: String? = nil, requiresStrongAuth: Bool = false
    ) {
        self.id = id
        self.tool = tool
        self.title = title
        self.spokenPrompt = spokenPrompt
        self.fields = fields
        self.risk = risk
        self.reasons = reasons
        self.warnings = warnings
        self.editableField = editableField
        self.requiresStrongAuth = requiresStrongAuth
    }

    /// Stable action hash for `tool` + canonical arguments.
    public static func actionHash(tool: String, arguments: OmiLLM.JSONValue) -> String {
        let digest = SHA256.hash(data: Data((tool + "\u{1}" + arguments.canonical).utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// How an approval was given (stored on the step as `confirmed_by`).
public enum ApprovalMethod: String, Sendable, Equatable {
    case voice, key, touchID
}

/// The owner's decision on one pending action.
public enum ConfirmationDecision: Sendable, Equatable {
    /// Approved, optionally with edited argument values from the card (the edited action is what runs).
    case approved(edited: [String: String]? = nil, by: ApprovalMethod = .key)
    case rejected
    /// No decision in time → cancel (never act by default).
    case timeout
    /// "Thoda formal karo", "change it to 5 pm": the model revises the draft and asks again.
    case revise(instruction: String)
}

/// Implemented by the UI (panel card + voice yes/no). The runtime enforces its own timeout around `confirm`
/// and cancels the call when it fires, so implementations should stop listening on cancellation.
public protocol ConfirmationHandler: Sendable {
    func confirm(_ preview: ActionPreview) async -> ConfirmationDecision
}

/// A handler that rejects everything (headless use, evals that must prove nothing risky runs).
public struct RejectingConfirmationHandler: ConfirmationHandler {
    public init() {}
    public func confirm(_ preview: ActionPreview) async -> ConfirmationDecision { .rejected }
}

/// A handler backed by a closure (tests, evals, CLI).
public struct ClosureConfirmationHandler: ConfirmationHandler {
    let body: @Sendable (ActionPreview) async -> ConfirmationDecision
    public init(_ body: @escaping @Sendable (ActionPreview) async -> ConfirmationDecision) { self.body = body }
    public func confirm(_ preview: ActionPreview) async -> ConfirmationDecision { await body(preview) }
}
