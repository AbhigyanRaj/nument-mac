import Foundation
import os
import Synchronization

/// A measured pipeline stage. `name` is what lands in `metric_daily.stage` and in signposts.
public enum PerfStage: Hashable, Sendable {
    case tapToPanel
    case wakeToPanel
    case earcon
    case endOfTurn
    case asrFinal
    case ruleCommand
    case recall
    case llmFirstToken
    case ttsFirstAudio
    case speechEndToFirstAudio
    case dictationInsert
    case dictationInsertPolished
    case entityResolution
    case bargeIn
    case launchToStatusItem
    case dbQuickCheck
    case turnTotal
    case toolCall(String)
    case custom(String)

    public var name: String {
        switch self {
        case .tapToPanel: return "tap_to_panel"
        case .wakeToPanel: return "wake_to_panel"
        case .earcon: return "earcon"
        case .endOfTurn: return "end_of_turn"
        case .asrFinal: return "asr_final"
        case .ruleCommand: return "rule_command"
        case .recall: return "recall"
        case .llmFirstToken: return "llm_first_token"
        case .ttsFirstAudio: return "tts_first_audio"
        case .speechEndToFirstAudio: return "speech_end_to_first_audio"
        case .dictationInsert: return "dictation_insert"
        case .dictationInsertPolished: return "dictation_insert_polished"
        case .entityResolution: return "entity_resolution"
        case .bargeIn: return "barge_in"
        case .launchToStatusItem: return "launch_to_status_item"
        case .dbQuickCheck: return "db_quick_check"
        case .turnTotal: return "turn_total"
        case .toolCall(let tool): return "tool_call.\(tool)"
        case .custom(let name): return name
        }
    }

    /// The Appendix I budget for this stage, if one exists.
    public var budget: LatencyBudget? { Budgets.budget(for: self) }
}

/// One finished span, delivered to the in-app observer (and from there to a `MetricsRecorder`).
public struct PerfMeasurement: Sendable, Equatable {
    public let stage: PerfStage
    public let duration: Duration
    public let extra: [String: Int]
    public let endedAt: Date

    public init(stage: PerfStage, duration: Duration, extra: [String: Int] = [:], endedAt: Date = Date()) {
        self.stage = stage
        self.duration = duration
        self.extra = extra
        self.endedAt = endedAt
    }

    /// True when the duration exceeds the stage's p95 hard limit.
    public var isOverBudget: Bool {
        guard let budget = stage.budget else { return false }
        return duration > budget.p95
    }
}

/// `OSSignposter` wrapper: every stage is visible as a signpost interval and is also timed in-app.
///
/// ```swift
/// let span = Perf.begin(.asrFinal)
/// defer { span.end(extra: ["chars": n]) }
/// ```
public enum Perf {
    public static let signposter = OSSignposter(subsystem: OmiIdentifiers.logSubsystem, category: LogCategory.perf.rawValue)

    public typealias Observer = @Sendable (PerfMeasurement) -> Void

    private static let observer = Mutex<Observer?>(nil)

    /// Sets the in-app duration callback (typically forwards to a `MetricsRecorder`). Pass nil to remove.
    public static func setObserver(_ handler: Observer?) {
        observer.withLock { $0 = handler }
    }

    public static func begin(_ stage: PerfStage) -> PerfSpan {
        let id = signposter.makeSignpostID()
        let state = signposter.beginInterval("stage", id: id, "\(stage.name, privacy: .public)")
        return PerfSpan(stage: stage, state: state, start: ContinuousClock.now)
    }

    /// Times an async closure as one span.
    public static func measure<T>(_ stage: PerfStage, _ body: () async throws -> T) async rethrows -> T {
        let span = begin(stage)
        defer { span.end() }
        return try await body()
    }

    /// Records a duration measured elsewhere (e.g. from timestamps) without a signpost interval.
    public static func record(_ stage: PerfStage, duration: Duration, extra: [String: Int] = [:]) {
        deliver(PerfMeasurement(stage: stage, duration: duration, extra: extra))
    }

    static func deliver(_ measurement: PerfMeasurement) {
        if measurement.isOverBudget {
            Log.perf.notice(
                "over budget stage=\(measurement.stage.name, privacy: .public) ms=\(measurement.duration.milliseconds, privacy: .public)"
            )
        }
        let handler = observer.withLock { $0 }
        handler?(measurement)
    }
}

/// An open span. `end` is idempotent; only the first call is recorded.
public final class PerfSpan: @unchecked Sendable {
    // @unchecked: `OSSignpostIntervalState` is immutable after creation; mutable `ended` is behind a Mutex.
    public let stage: PerfStage
    private let state: OSSignpostIntervalState
    private let start: ContinuousClock.Instant
    private let ended = Mutex(false)

    init(stage: PerfStage, state: OSSignpostIntervalState, start: ContinuousClock.Instant) {
        self.stage = stage
        self.state = state
        self.start = start
    }

    /// Ends the span, reports it to the observer and returns the elapsed time.
    @discardableResult
    public func end(extra: [String: Int] = [:]) -> Duration {
        let elapsed = ContinuousClock.now - start
        let first = ended.withLock { done -> Bool in
            if done { return false }
            done = true
            return true
        }
        guard first else { return elapsed }
        let rendered = extra.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        Perf.signposter.endInterval("stage", state, "\(rendered, privacy: .public)")
        Perf.deliver(PerfMeasurement(stage: stage, duration: elapsed, extra: extra))
        return elapsed
    }
}

/// Aggregates span durations (no raw content). The store-backed implementation writes `metric_daily`.
public protocol MetricsRecorder: Sendable {
    func record(_ measurement: PerfMeasurement) async
}

/// Per-day, per-stage summary row (mirrors `metric_daily`).
public struct DailyStageStats: Sendable, Equatable, Hashable {
    public let day: String
    public let stage: String
    public let count: Int
    public let p50Ms: Int
    public let p95Ms: Int
    public let maxMs: Int

    public init(day: String, stage: String, count: Int, p50Ms: Int, p95Ms: Int, maxMs: Int) {
        self.day = day
        self.stage = stage
        self.count = count
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.maxMs = maxMs
    }
}

/// Pure accumulator for percentile summaries. Keeps at most `sampleCap` samples per (day, stage);
/// `count` and `max` stay exact beyond the cap.
public struct MetricsAccumulator: Sendable {
    private struct Key: Hashable, Sendable {
        let day: String
        let stage: String
    }

    private struct Bucket: Sendable {
        var samples: [Int] = []
        var count = 0
        var max = 0
    }

    public let sampleCap: Int
    private var buckets: [Key: Bucket] = [:]

    public init(sampleCap: Int = 10_000) {
        self.sampleCap = sampleCap
    }

    public var isEmpty: Bool { buckets.isEmpty }

    public mutating func add(stage: String, milliseconds: Int, day: String) {
        let key = Key(day: day, stage: stage)
        var bucket = buckets[key] ?? Bucket()
        bucket.count += 1
        bucket.max = Swift.max(bucket.max, milliseconds)
        if bucket.samples.count < sampleCap {
            bucket.samples.append(milliseconds)
        } else {
            // Deterministic thinning: overwrite a slot so late-day samples still count.
            bucket.samples[bucket.count % sampleCap] = milliseconds
        }
        buckets[key] = bucket
    }

    public func summaries() -> [DailyStageStats] {
        buckets.map { key, bucket in
            let sorted = bucket.samples.sorted()
            return DailyStageStats(
                day: key.day, stage: key.stage, count: bucket.count,
                p50Ms: Self.percentile(sorted, 0.50), p95Ms: Self.percentile(sorted, 0.95), maxMs: bucket.max)
        }.sorted { ($0.day, $0.stage) < ($1.day, $1.stage) }
    }

    /// Drops buckets for days before `day` (they have been flushed for the last time).
    public mutating func removeDays(before day: String) {
        buckets = buckets.filter { $0.key.day >= day }
    }

    /// Nearest-rank percentile of an ascending array (0 for empty).
    public static func percentile(_ sorted: [Int], _ p: Double) -> Int {
        guard !sorted.isEmpty else { return 0 }
        let rank = Int((p * Double(sorted.count)).rounded(.up))
        return sorted[Swift.min(Swift.max(rank, 1), sorted.count) - 1]
    }
}

/// In-memory recorder (tests, `omi-eval`). Days come from the injected clock.
public actor InMemoryMetricsRecorder: MetricsRecorder {
    private var accumulator = MetricsAccumulator()
    private let clock: any OmiClock

    public init(clock: any OmiClock = SystemClock()) {
        self.clock = clock
    }

    public func record(_ measurement: PerfMeasurement) {
        accumulator.add(
            stage: measurement.stage.name, milliseconds: Int(measurement.duration.milliseconds),
            day: DayKey.string(for: clock.now))
    }

    public func summaries() -> [DailyStageStats] { accumulator.summaries() }
}
