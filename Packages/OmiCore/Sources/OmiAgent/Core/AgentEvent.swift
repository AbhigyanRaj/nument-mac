import Foundation
import OmiLLM

/// One tool step as the panel shows it.
public struct AgentStep: Sendable, Equatable, Identifiable {
    public enum Status: String, Sendable, Equatable {
        case running, done, failed, cancelled, refused, skipped
    }

    public let id: String
    public let tool: String
    public var risk: OmiLLM.RiskLevel
    public var status: Status
    /// Short result line ("Sent.", "Moved 3 files.").
    public var summary: String?
    /// "verified", "unverified: …", "failed: …".
    public var verification: String?
    public var confirmedBy: ApprovalMethod?

    public init(
        id: String, tool: String, risk: OmiLLM.RiskLevel, status: Status, summary: String? = nil, verification: String? = nil,
        confirmedBy: ApprovalMethod? = nil
    ) {
        self.id = id
        self.tool = tool
        self.risk = risk
        self.status = status
        self.summary = summary
        self.verification = verification
        self.confirmedBy = confirmedBy
    }
}

/// How a turn ended.
public struct TurnOutcome: Sendable, Equatable {
    public enum Status: String, Sendable, Equatable {
        /// Answered with text (no tools or after tools).
        case answered
        /// Tier-0 rule executed locally.
        case ruleExecuted
        case cancelled
        case failed
        /// Waiting for the owner (ask_user, loop detector, limits).
        case needsInput
        case unsupported
        case limitReached
    }

    public var status: Status
    /// Everything spoken (unmasked).
    public var spoken: String
    /// Panel-only details (unmasked).
    public var display: String
    public var taskID: String?
    public var usedLLM: Bool
    public var steps: [AgentStep]

    public init(
        status: Status, spoken: String = "", display: String = "", taskID: String? = nil, usedLLM: Bool = false,
        steps: [AgentStep] = []
    ) {
        self.status = status
        self.spoken = spoken
        self.display = display
        self.taskID = taskID
        self.usedLLM = usedLLM
        self.steps = steps
    }
}

/// What the UI consumes (panel, TTS, earcons). Text is already unmasked.
public enum AgentEvent: Sendable, Equatable {
    /// The request went to the model (glow shimmer after 1.2 s is the UI's call).
    case thinking
    /// Omi is waiting for a spoken/keyed decision (confirmation window open).
    case listening
    /// Text for TTS, streamed (before ⁂).
    case spokenDelta(String)
    /// Panel-only text, streamed (after ⁂).
    case displayDelta(String)
    case stepStarted(AgentStep)
    case stepProgress(stepID: String, line: String)
    case stepFinished(AgentStep)
    case confirmationNeeded(ActionPreview)
    case confirmationResolved(id: String, decision: ConfirmationDecision)
    /// `ask_user`: show choices; the owner's next utterance answers.
    case askUser(question: String, options: [String])
    /// `report_unsupported` → UnsupportedView.
    case unsupported(feature: String, closest: String?, message: String)
    /// The owner asked for something their plan doesn't include (feature key from the catalog): show the plan card.
    case premiumLocked(feature: String)
    /// One gentle open-loop line, at most once per session (Step 14.9).
    case nudge(String)
    /// The task passed 5 s: say "On it." once.
    case onIt
    /// The task passed the interactive budget (60 s) and continues in the background.
    case movedToBackground
    case quietMode(Bool)
    /// User-facing error (Appendix F): code + message.
    case error(code: String, message: String)
    case done(TurnOutcome)
}

/// Where the request came from.
public enum InputSource: String, Sendable, Equatable {
    case voice, typed
}

/// One request for the agent.
public struct AgentInput: Sendable, Equatable {
    public var text: String
    /// Language tag from ASR; detected when nil.
    public var language: TurnLanguage?
    public var source: InputSource
    public var live: LiveContext

    public init(_ text: String, language: TurnLanguage? = nil, source: InputSource = .voice, live: LiveContext = LiveContext()) {
        self.text = text
        self.language = language
        self.source = source
        self.live = live
    }
}
