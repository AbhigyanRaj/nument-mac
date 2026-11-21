import Foundation
import Synchronization
import Testing
@testable import OmiFoundation

/// Polls `condition` with yields (for work that hops between tasks/actors).
func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<2_000 {
        if await condition() { return true }
        await Task.yield()
    }
    return await condition()
}

@Suite struct ManualClockTests {
    @Test func sleeperWakesOnlyAfterDeadline() async throws {
        let clock = ManualClock()
        let woke = Mutex(false)
        let task = Task {
            try await clock.sleep(for: .seconds(10))
            woke.withLock { $0 = true }
        }
        #expect(await eventually { clock.sleeperCount == 1 })
        clock.advance(by: .seconds(9))
        await Task.yield()
        #expect(woke.withLock { $0 } == false)
        clock.advance(by: .seconds(1))
        try await task.value
        #expect(woke.withLock { $0 })
    }

    @Test func cancellationThrows() async {
        let clock = ManualClock()
        let task = Task { try await clock.sleep(for: .seconds(60)) }
        #expect(await eventually { clock.sleeperCount == 1 })
        task.cancel()
        let result = await task.result
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(clock.sleeperCount == 0)
    }

    @Test func durationHelpers() {
        #expect(Duration.milliseconds(1_500).milliseconds == 1_500)
        #expect(Duration.seconds(2).timeInterval == 2)
        let date = Date(epochMilliseconds: 1_800_000_000_123)
        #expect(date.epochMilliseconds == 1_800_000_000_123)
    }
}

@Suite struct IDTests {
    @Test func uuidV7Format() {
        let id = OmiID.make(at: Date(epochMilliseconds: 1_800_000_000_000))
        #expect(id.wholeMatch(of: /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/) != nil)
        #expect(UUID(uuidString: id) != nil)
    }

    @Test func idsSortByTimeAndAreUnique() {
        let a = OmiID.make(at: Date(epochMilliseconds: 1_800_000_000_000))
        let b = OmiID.make(at: Date(epochMilliseconds: 1_800_000_000_001))
        #expect(a < b)
        let many = (0..<1_000).map { _ in OmiID.make() }
        #expect(Set(many).count == 1_000)
    }

    @Test func dayKey() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Kolkata") ?? .current
        let date = Date(timeIntervalSince1970: 1_767_225_600)  // 2026-01-01 00:00 UTC
        #expect(DayKey.string(for: date, calendar: calendar) == "2026-01-01")
    }
}

@Suite(.serialized) struct PerfTests {
    @Test func spanReportsToObserverOnce() async {
        let seen = Mutex<[PerfMeasurement]>([])
        Perf.setObserver { m in
            if case .custom("perf-test") = m.stage { seen.withLock { $0.append(m) } }
        }
        defer { Perf.setObserver(nil) }
        let span = Perf.begin(.custom("perf-test"))
        let first = span.end(extra: ["chars": 12])
        span.end()
        #expect(first >= .zero)
        let got = seen.withLock { $0 }
        #expect(got.count == 1)
        #expect(got.first?.extra == ["chars": 12])
    }

    @Test func measureAndRecord() async {
        let seen = Mutex<[String]>([])
        Perf.setObserver { m in
            if m.stage.name.hasPrefix("perf-measure") { seen.withLock { $0.append(m.stage.name) } }
        }
        defer { Perf.setObserver(nil) }
        let value = await Perf.measure(.custom("perf-measure-a")) { 42 }
        Perf.record(.custom("perf-measure-b"), duration: .milliseconds(5))
        #expect(value == 42)
        #expect(seen.withLock { $0 } == ["perf-measure-a", "perf-measure-b"])
    }

    @Test func overBudget() {
        #expect(PerfMeasurement(stage: .recall, duration: .milliseconds(151)).isOverBudget)
        #expect(!PerfMeasurement(stage: .recall, duration: .milliseconds(150)).isOverBudget)
        #expect(!PerfMeasurement(stage: .turnTotal, duration: .seconds(100)).isOverBudget)
    }
}

@Suite struct MetricsTests {
    @Test func percentilesNearestRank() {
        let sorted = Array(1...100)
        #expect(MetricsAccumulator.percentile(sorted, 0.5) == 50)
        #expect(MetricsAccumulator.percentile(sorted, 0.95) == 95)
        #expect(MetricsAccumulator.percentile([7], 0.95) == 7)
        #expect(MetricsAccumulator.percentile([], 0.5) == 0)
    }

    @Test func accumulatorGroupsByDayAndStage() {
        var acc = MetricsAccumulator(sampleCap: 50)
        for ms in 1...100 { acc.add(stage: "asr_final", milliseconds: ms, day: "2026-11-20") }
        acc.add(stage: "recall", milliseconds: 30, day: "2026-11-21")
        let rows = acc.summaries()
        #expect(rows.count == 2)
        let asr = rows[0]
        #expect(asr.count == 100 && asr.maxMs == 100 && asr.stage == "asr_final")
        acc.removeDays(before: "2026-11-21")
        #expect(acc.summaries().map(\.stage) == ["recall"])
    }

    @Test func inMemoryRecorder() async {
        let clock = ManualClock()
        let recorder = InMemoryMetricsRecorder(clock: clock)
        for ms in [100, 200, 300] {
            await recorder.record(PerfMeasurement(stage: .asrFinal, duration: .milliseconds(ms)))
        }
        let rows = await recorder.summaries()
        #expect(rows == [DailyStageStats(day: DayKey.string(for: clock.now), stage: "asr_final", count: 3, p50Ms: 200, p95Ms: 300, maxMs: 300)])
    }
}

@Suite struct LogTests {
    @Test func categoriesMatchPlan() {
        #expect(LogCategory.allCases.map(\.rawValue) == [
            "app", "audio", "wake", "asr", "tts", "llm", "agent", "tools", "memory", "bridge", "store", "ui", "perf",
        ])
        #expect(Log.subsystem == "com.voicely.omi")
    }

    @Test func renderAndRedact() {
        #expect(Log.render(name: "final_ready", metadata: [("ms", 120), ("ok", true)]) == "final_ready ms=120 ok=true")
        #expect(Log.redacted("hello Rahul") == "<11 chars>")
    }

    @Test func fileSinkWritesAndRotatesBySize() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omi-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let sink = FileLogSink(directory: dir, maxBytes: 2_048, keep: 2, clock: ManualClock())
        sink.write(level: .info, category: .asr, message: "final_ready ms=120")
        let text = try String(contentsOf: sink.fileURL, encoding: .utf8)
        #expect(text.contains("[asr] final_ready ms=120"))
        let mode = try FileManager.default.attributesOfItem(atPath: sink.fileURL.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        for i in 0..<200 { sink.write(level: .error, category: .store, message: "error code=DB-001 n=\(i)") }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(files == ["omi.log", "omi.log.1"])
        for f in files {
            let size = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(f).path)[.size] as? Int ?? 0
            #expect(size <= 2_048)
        }
        #expect(try String(contentsOf: sink.fileURL, encoding: .utf8).contains("n=199"))
    }

    @Test func loggerMirrorsMaskedLinesToFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omi-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir); Log.installFileSink(nil) }
        let sink = FileLogSink(directory: dir)
        Log.installFileSink(sink)
        let secret = "Rahul's number"
        Log.tools.info("sent ms=\(42) to=\(secret) tool=\("whatsapp.send", privacy: .public) raw=\(secret, privacy: .private)")
        Log.event(.agent, "turn", ["ms": .count(10)])
        let text = try String(contentsOf: sink.fileURL, encoding: .utf8)
        #expect(text.contains("[tools] sent ms=42 to=<private> tool=whatsapp.send raw=<private>"))
        #expect(text.contains("[agent] turn ms=10"))
        #expect(!text.contains("Rahul"))
    }
}
