import Foundation
import OmiFoundation

/// `MetricsRecorder` that aggregates spans in memory and writes per-day p50/p95/max per stage to `metric_daily`
/// on `flush()` (call it periodically and at quit). No raw content is stored.
public actor StoreMetricsRecorder: MetricsRecorder {
    private let repository: MetricDailyRepository
    private let clock: any OmiClock
    private var accumulator = MetricsAccumulator()

    public init(_ database: OmiDatabase, clock: any OmiClock = SystemClock()) {
        repository = MetricDailyRepository(database)
        self.clock = clock
    }

    public func record(_ measurement: PerfMeasurement) {
        accumulator.add(
            stage: measurement.stage.name, milliseconds: Int(measurement.duration.milliseconds),
            day: DayKey.string(for: clock.now))
    }

    /// Writes current summaries (replacing today's rows) and forgets finished days.
    public func flush() async throws {
        let rows = accumulator.summaries().map {
            MetricDailyRecord(day: $0.day, stage: $0.stage, count: $0.count, p50Ms: $0.p50Ms, p95Ms: $0.p95Ms, maxMs: $0.maxMs)
        }
        try await repository.upsert(rows)
        accumulator.removeDays(before: DayKey.string(for: clock.now))
    }
}
