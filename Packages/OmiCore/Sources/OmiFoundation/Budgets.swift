import Foundation

/// A latency budget: p50 target and p95 hard limit.
public struct LatencyBudget: Sendable, Hashable {
    public let name: String
    public let p50: Duration
    public let p95: Duration

    public init(_ name: String, p50: Duration, p95: Duration) {
        self.name = name
        self.p50 = p50
        self.p95 = p95
    }

    /// Evaluates observed percentiles against this budget.
    public func status(p50 observedP50: Duration, p95 observedP95: Duration) -> BudgetStatus {
        if observedP95 > p95 { return .overLimit }
        if observedP50 > p50 { return .overTarget }
        return .ok
    }
}

/// A resource budget (RAM in MB or CPU in percent): target and hard limit.
public struct ResourceBudget: Sendable, Hashable {
    public enum Unit: String, Sendable { case megabytes, percentCPU }

    public let name: String
    public let target: Double
    public let limit: Double
    public let unit: Unit

    public init(_ name: String, target: Double, limit: Double, unit: Unit) {
        self.name = name
        self.target = target
        self.limit = limit
        self.unit = unit
    }

    public func status(observed: Double) -> BudgetStatus {
        if observed > limit { return .overLimit }
        if observed > target { return .overTarget }
        return .ok
    }
}

public enum BudgetStatus: String, Sendable {
    case ok, overTarget, overLimit
}

/// Appendix I — the single source of truth for performance numbers. Tests and the Speed page read these.
public enum Budgets {
    private static func ms(_ v: Int) -> Duration { .milliseconds(v) }

    /// Tap release → ting (with double-tap window).
    public static let tapToTing = LatencyBudget("tap_to_ting", p50: ms(250), p95: ms(350))
    /// Tap release → ting (faster single-tap mode).
    public static let tapToTingFast = LatencyBudget("tap_to_ting_fast", p50: ms(60), p95: ms(120))
    /// Wake phrase end → ting + panel.
    public static let wakeToPanel = LatencyBudget("wake_to_panel", p50: ms(150), p95: ms(300))
    /// Earcon trigger → sound.
    public static let earcon = LatencyBudget("earcon", p50: ms(30), p95: ms(60))
    /// Speech end → end-of-turn.
    public static let endOfTurn = LatencyBudget("end_of_turn", p50: ms(250), p95: ms(500))
    /// End-of-turn → final transcript (≤ 8 s audio).
    public static let asrFinal = LatencyBudget("asr_final", p50: ms(400), p95: ms(800))
    /// Rule command: speech end → done.
    public static let ruleCommand = LatencyBudget("rule_command", p50: ms(600), p95: ms(1_000))
    /// Memory recall.
    public static let recall = LatencyBudget("recall", p50: ms(80), p95: ms(150))
    /// LLM time to first token (Luna, warm, cached).
    public static let llmFirstToken = LatencyBudget("llm_first_token", p50: ms(700), p95: ms(1_500))
    /// First sentence → first audio.
    public static let ttsFirstAudio = LatencyBudget("tts_first_audio", p50: ms(200), p95: ms(400))
    /// Conversational: speech end → first audio.
    public static let speechEndToFirstAudio = LatencyBudget("speech_end_to_first_audio", p50: ms(1_200), p95: ms(2_000))
    /// Dictation insert without polish.
    public static let dictationInsert = LatencyBudget("dictation_insert", p50: ms(600), p95: ms(1_000))
    /// Dictation insert with polish.
    public static let dictationInsertPolished = LatencyBudget("dictation_insert_polished", p50: ms(1_300), p95: ms(2_000))
    /// Entity resolution.
    public static let entityResolution = LatencyBudget("entity_resolution", p50: ms(15), p95: ms(40))
    /// Barge-in detect → silence.
    public static let bargeIn = LatencyBudget("barge_in", p50: ms(100), p95: ms(200))
    /// Status item visible after launch.
    public static let statusItemVisible = LatencyBudget("launch_to_status_item", p50: ms(300), p95: ms(600))
    /// Launch `PRAGMA quick_check` (Step 3.9: ≤ 50 ms).
    public static let dbQuickCheck = LatencyBudget("db_quick_check", p50: ms(50), p95: ms(50))

    public static let idleRAM = ResourceBudget("idle_ram", target: 120, limit: 150, unit: .megabytes)
    public static let activeRAM = ResourceBudget("active_ram", target: 1_200, limit: 1_400, unit: .megabytes)
    public static let idleCPU = ResourceBudget("idle_cpu", target: 2, limit: 3, unit: .percentCPU)
    public static let glowCPU = ResourceBudget("glow_cpu", target: 3, limit: 5, unit: .percentCPU)

    public static let allLatency: [LatencyBudget] = [
        tapToTing, tapToTingFast, wakeToPanel, earcon, endOfTurn, asrFinal, ruleCommand, recall, llmFirstToken,
        ttsFirstAudio, speechEndToFirstAudio, dictationInsert, dictationInsertPolished, entityResolution, bargeIn,
        statusItemVisible, dbQuickCheck,
    ]

    public static let allResources: [ResourceBudget] = [idleRAM, activeRAM, idleCPU, glowCPU]

    /// Budget for a stage. `tapToPanel` uses the double-tap-window budget; pass `fasterSingleTap` for the fast mode.
    public static func budget(for stage: PerfStage, fasterSingleTap: Bool = false) -> LatencyBudget? {
        switch stage {
        case .tapToPanel: return fasterSingleTap ? tapToTingFast : tapToTing
        case .wakeToPanel: return wakeToPanel
        case .earcon: return earcon
        case .endOfTurn: return endOfTurn
        case .asrFinal: return asrFinal
        case .ruleCommand: return ruleCommand
        case .recall: return recall
        case .llmFirstToken: return llmFirstToken
        case .ttsFirstAudio: return ttsFirstAudio
        case .speechEndToFirstAudio: return speechEndToFirstAudio
        case .dictationInsert: return dictationInsert
        case .dictationInsertPolished: return dictationInsertPolished
        case .entityResolution: return entityResolution
        case .bargeIn: return bargeIn
        case .launchToStatusItem: return statusItemVisible
        case .dbQuickCheck: return dbQuickCheck
        case .turnTotal, .toolCall, .custom: return nil
        }
    }
}
