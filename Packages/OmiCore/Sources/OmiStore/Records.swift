import Foundation
import GRDB

/// Base protocol for Omi records: Codable GRDB records whose `Date`s are stored as epoch milliseconds.
public protocol OmiRecord: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {}

extension OmiRecord {
    public static func databaseDateEncodingStrategy(for column: String) -> DatabaseDateEncodingStrategy {
        .millisecondsSince1970
    }

    public static func databaseDateDecodingStrategy(for column: String) -> DatabaseDateDecodingStrategy {
        .millisecondsSince1970
    }
}

// MARK: - Enums (CHECK constraints in Appendix B)

public enum SessionTrigger: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case wakeHey = "wake_hey"
    case wakePlain = "wake_plain"
    case tap
    case typed
    case dictation
    case followUp = "follow_up"
}

public enum VoiceIDResult: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case owner
    case uncertain
    case notOwner = "not_owner"
    case keyboard
}

public enum TurnRole: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case user
    case assistant
    case toolSummary = "tool_summary"
}

public enum TaskStatus: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case running
    case done
    case failed
    case cancelled
    case needsInput = "needs_input"
    case interrupted

    public var isFinal: Bool { self == .done || self == .failed || self == .cancelled }
}

public enum ConfirmedBy: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    case voice
    case key
    case touchID = "touch_id"
    case notNeeded = "not_needed"
}

// MARK: - v1_core records

public struct SessionRecord: OmiRecord, Identifiable {
    public static let databaseTableName = "session"

    public var id: String
    public var startedAt: Date
    public var endedAt: Date?
    public var trigger: SessionTrigger
    public var voiceID: VoiceIDResult?
    public var language: String?
    public var episodeExtracted: Bool
    public var doNotRemember: Bool

    public init(
        id: String, startedAt: Date, endedAt: Date? = nil, trigger: SessionTrigger, voiceID: VoiceIDResult? = nil,
        language: String? = nil, episodeExtracted: Bool = false, doNotRemember: Bool = false
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.trigger = trigger
        self.voiceID = voiceID
        self.language = language
        self.episodeExtracted = episodeExtracted
        self.doNotRemember = doNotRemember
    }

    enum CodingKeys: String, CodingKey {
        case id, trigger, language
        case startedAt = "started_at", endedAt = "ended_at", voiceID = "voice_id"
        case episodeExtracted = "episode_extracted", doNotRemember = "do_not_remember"
    }
}

public struct TurnRecord: OmiRecord, Identifiable {
    public static let databaseTableName = "turn"

    public var id: String
    public var sessionID: String
    public var role: TurnRole
    /// Nulled by retention after `memory.transcriptRetentionDays`.
    public var text: String?
    public var language: String?
    public var interruptedAtWord: Int?
    public var asrEngine: String?
    public var audioMs: Int?
    public var createdAt: Date

    public init(
        id: String, sessionID: String, role: TurnRole, text: String?, language: String? = nil,
        interruptedAtWord: Int? = nil, asrEngine: String? = nil, audioMs: Int? = nil, createdAt: Date
    ) {
        self.id = id
        self.sessionID = sessionID
        self.role = role
        self.text = text
        self.language = language
        self.interruptedAtWord = interruptedAtWord
        self.asrEngine = asrEngine
        self.audioMs = audioMs
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, role, text, language
        case sessionID = "session_id", interruptedAtWord = "interrupted_at_word", asrEngine = "asr_engine"
        case audioMs = "audio_ms", createdAt = "created_at"
    }
}

public struct TaskRecord: OmiRecord, Identifiable {
    public static let databaseTableName = "task"

    public var id: String
    public var sessionID: String?
    public var title: String
    public var status: TaskStatus
    public var startedAt: Date
    public var finishedAt: Date?
    public var totalMs: Int?
    public var costINR: Double
    /// Comma-separated model names used by the task.
    public var models: String?
    public var errorCode: String?
    public var background: Bool

    public init(
        id: String, sessionID: String? = nil, title: String, status: TaskStatus = .running, startedAt: Date,
        finishedAt: Date? = nil, totalMs: Int? = nil, costINR: Double = 0, models: String? = nil,
        errorCode: String? = nil, background: Bool = false
    ) {
        self.id = id
        self.sessionID = sessionID
        self.title = title
        self.status = status
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.totalMs = totalMs
        self.costINR = costINR
        self.models = models
        self.errorCode = errorCode
        self.background = background
    }

    public var modelList: [String] {
        (models ?? "").split(separator: ",").map { String($0) }.filter { !$0.isEmpty }
    }

    enum CodingKeys: String, CodingKey {
        case id, title, status, models, background
        case sessionID = "session_id", startedAt = "started_at", finishedAt = "finished_at", totalMs = "total_ms"
        case costINR = "cost_inr", errorCode = "error_code"
    }
}

public struct StepRecord: OmiRecord, Identifiable {
    public static let databaseTableName = "step"

    public var id: String
    public var taskID: String
    public var idx: Int
    public var tool: String
    public var argsJSON: String
    public var resultJSON: String?
    public var risk: String
    public var confirmedBy: ConfirmedBy?
    public var status: String
    public var verification: String?
    public var startedAt: Date
    public var durationMs: Int?

    public init(
        id: String, taskID: String, idx: Int, tool: String, argsJSON: String, resultJSON: String? = nil,
        risk: String, confirmedBy: ConfirmedBy? = nil, status: String, verification: String? = nil,
        startedAt: Date, durationMs: Int? = nil
    ) {
        self.id = id
        self.taskID = taskID
        self.idx = idx
        self.tool = tool
        self.argsJSON = argsJSON
        self.resultJSON = resultJSON
        self.risk = risk
        self.confirmedBy = confirmedBy
        self.status = status
        self.verification = verification
        self.startedAt = startedAt
        self.durationMs = durationMs
    }

    enum CodingKeys: String, CodingKey {
        case id, idx, tool, risk, status, verification
        case taskID = "task_id", argsJSON = "args_json", resultJSON = "result_json", confirmedBy = "confirmed_by"
        case startedAt = "started_at", durationMs = "duration_ms"
    }
}

public struct LLMCallRecord: OmiRecord, Identifiable {
    public static let databaseTableName = "llm_call"

    public var id: String
    public var taskID: String?
    public var provider: String
    public var model: String
    public var job: String
    public var inputTokens: Int?
    public var cachedTokens: Int?
    public var outputTokens: Int?
    public var ttftMs: Int?
    public var totalMs: Int?
    public var costINR: Double?
    public var status: String
    /// Masked request excerpt; nulled by retention after 30 days.
    public var maskedExcerpt: String?
    public var createdAt: Date

    public init(
        id: String, taskID: String? = nil, provider: String, model: String, job: String, inputTokens: Int? = nil,
        cachedTokens: Int? = nil, outputTokens: Int? = nil, ttftMs: Int? = nil, totalMs: Int? = nil,
        costINR: Double? = nil, status: String, maskedExcerpt: String? = nil, createdAt: Date
    ) {
        self.id = id
        self.taskID = taskID
        self.provider = provider
        self.model = model
        self.job = job
        self.inputTokens = inputTokens
        self.cachedTokens = cachedTokens
        self.outputTokens = outputTokens
        self.ttftMs = ttftMs
        self.totalMs = totalMs
        self.costINR = costINR
        self.status = status
        self.maskedExcerpt = maskedExcerpt
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, provider, model, job, status
        case taskID = "task_id", inputTokens = "input_tokens", cachedTokens = "cached_tokens"
        case outputTokens = "output_tokens", ttftMs = "ttft_ms", totalMs = "total_ms", costINR = "cost_inr"
        case maskedExcerpt = "masked_excerpt", createdAt = "created_at"
    }
}

public struct UndoEntryRecord: OmiRecord, Identifiable {
    public static let databaseTableName = "undo_entry"

    public var id: String
    public var stepID: String
    public var kind: String
    public var payloadJSON: String
    public var expiresAt: Date
    public var undoneAt: Date?

    public init(id: String, stepID: String, kind: String, payloadJSON: String, expiresAt: Date, undoneAt: Date? = nil) {
        self.id = id
        self.stepID = stepID
        self.kind = kind
        self.payloadJSON = payloadJSON
        self.expiresAt = expiresAt
        self.undoneAt = undoneAt
    }

    enum CodingKeys: String, CodingKey {
        case id, kind
        case stepID = "step_id", payloadJSON = "payload_json", expiresAt = "expires_at", undoneAt = "undone_at"
    }
}

public struct MetricDailyRecord: OmiRecord {
    public static let databaseTableName = "metric_daily"

    /// `yyyy-MM-dd`, local time.
    public var day: String
    public var stage: String
    public var count: Int
    public var p50Ms: Int?
    public var p95Ms: Int?
    public var maxMs: Int?

    public init(day: String, stage: String, count: Int, p50Ms: Int?, p95Ms: Int?, maxMs: Int?) {
        self.day = day
        self.stage = stage
        self.count = count
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.maxMs = maxMs
    }

    enum CodingKeys: String, CodingKey {
        case day, stage, count
        case p50Ms = "p50_ms", p95Ms = "p95_ms", maxMs = "max_ms"
    }
}

public struct FeatureRequestRecord: OmiRecord, Identifiable {
    public static let databaseTableName = "feature_request"

    public var id: String
    public var utterance: String
    public var feature: String?
    public var createdAt: Date

    public init(id: String, utterance: String, feature: String? = nil, createdAt: Date) {
        self.id = id
        self.utterance = utterance
        self.feature = feature
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, utterance, feature
        case createdAt = "created_at"
    }
}
