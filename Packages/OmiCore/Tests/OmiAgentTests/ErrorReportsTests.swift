import Foundation
import OmiFoundation
import OmiPrivacy
import OmiStore
import Testing

@testable import OmiAgent

/// Phase 8: opt-in error reports stay local, are masked, carry no request text and are capped.
@Suite struct ErrorReportsTests {
    func tempQueue(maxFiles: Int = 200) -> ErrorReportQueue {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omi-er-\(UUID().uuidString)", isDirectory: true)
        return ErrorReportQueue(directory: dir, maxFiles: maxFiles)
    }

    func sample(_ id: String) -> ErrorReport {
        ErrorReport(taskID: id, kind: "failed", status: "failed", errorCode: "LLM-004", startedAt: Date(timeIntervalSince1970: 0),
                    totalMs: 900, route: "agent", models: ["m"], steps: [], calls: [], appVersion: "1.0 (1)", osVersion: "15")
    }

    @Test func filesAreOwnerOnlyAndCapped() throws {
        let q = tempQueue(maxFiles: 3)
        defer { try? FileManager.default.removeItem(at: q.directory) }
        let base = Date()
        for i in 0..<5 { try q.write(sample("t\(i)"), now: base.addingTimeInterval(Double(i))) }
        let files = q.files()
        #expect(files.count == 3)
        #expect(files.last?.lastPathComponent.hasSuffix("t4.json") == true)
        let perms = try FileManager.default.attributesOfItem(atPath: files[0].path)[.posixPermissions] as? Int
        #expect(perms == 0o600)
        let dirPerms = try FileManager.default.attributesOfItem(atPath: q.directory.path)[.posixPermissions] as? Int
        #expect(dirPerms == 0o700)
        // Older than 7 days: dropped.
        try FileManager.default.setAttributes([.modificationDate: base.addingTimeInterval(-8 * 86_400)], ofItemAtPath: files[0].path)
        #expect(q.prune(now: base) == 1)
        #expect(q.files().count == 2)
        // No endpoint: nothing would ever be sent.
        #expect(q.uploadCandidates(endpoint: "").isEmpty)
        #expect(q.uploadCandidates(endpoint: "   ").isEmpty)
    }

    @Test func collectorReportsFailuresMaskedWithoutRequestText() async throws {
        let clock = ManualClock(now: Date(timeIntervalSince1970: 1_800_000_000))
        let db = try OmiDatabase.inMemory()
        let q = tempQueue()
        defer { try? FileManager.default.removeItem(at: q.directory) }
        let collector = ErrorReportCollector(
            database: db, queue: q, appVersion: "1.2 (34)", osVersion: "macOS 15",
            masker: { Masker(entities: [AgentFixtures.rahul], options: MaskerOptions(useNameTagger: false)) }, clock: clock)
        #expect(await collector.collect() == 0)   // first run only starts the clock

        let tasks = TaskRepository(db, clock: clock)
        clock.advance(by: .seconds(5))
        let failed = try await tasks.start(title: "send Rahul Mehta the bank details 98765 43210")
        let step = try await tasks.appendStep(taskID: failed.id, tool: "whatsapp.send", argsJSON: #"{"to":"Rahul Mehta","text":"secret plan"}"#, risk: "risky")
        clock.advance(by: .seconds(2))
        try await tasks.finishStep(step.id, status: "failed",
                                   resultJSON: #"{"ok":false,"summary":"Couldn't find Rahul Mehta, +91 98765 43210","data":{"text":"secret plan"}}"#,
                                   verification: nil, confirmedBy: nil)
        try await tasks.finish(failed.id, status: .failed, errorCode: "TOOL-002", models: ["gpt-6-luna"])
        try await LLMCallRepository(db).insert(LLMCallRecord(
            id: "c1", taskID: failed.id, provider: "openai", model: "gpt-6-luna", job: "agent", ttftMs: 400, totalMs: 900,
            status: "ok", maskedExcerpt: "do not copy me", createdAt: clock.now))
        let fine = try await tasks.start(title: "what's the time")
        try await tasks.finish(fine.id, status: .done)

        #expect(await collector.collect() == 1)
        let file = try #require(q.files().first)
        let raw = try String(contentsOf: file, encoding: .utf8)
        for leak in ["Rahul", "Mehta", "98765", "secret plan", "bank details", "do not copy me"] { #expect(!raw.contains(leak)) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let report = try decoder.decode(ErrorReport.self, from: Data(raw.utf8))
        #expect(report.kind == "failed" && report.errorCode == "TOOL-002" && report.route == "agent")
        #expect(report.models == ["gpt-6-luna"] && report.appVersion == "1.2 (34)")
        #expect(report.steps.map(\.tool) == ["whatsapp.send"] && report.steps.first?.status == "failed")
        #expect(report.steps.first?.error?.hasPrefix("Couldn't find") == true)
        #expect(report.calls.first?.firstTokenMs == 400)
        #expect(await collector.collect() == 0)   // each task once
    }

    @Test func classification() {
        func task(_ status: TaskStatus, ms: Int) -> TaskRecord {
            TaskRecord(id: "t", title: "x", status: status, startedAt: Date(), totalMs: ms)
        }
        #expect(ErrorReportCollector.classify(task(.failed, ms: 100), steps: []) == "failed")
        #expect(ErrorReportCollector.classify(task(.interrupted, ms: 100), steps: []) == "interrupted")
        #expect(ErrorReportCollector.classify(task(.cancelled, ms: 25_000), steps: []) == "hung")
        #expect(ErrorReportCollector.classify(task(.cancelled, ms: 2_000), steps: []) == nil)
        #expect(ErrorReportCollector.classify(task(.done, ms: 70_000), steps: []) == "slow")
        #expect(ErrorReportCollector.classify(task(.done, ms: 1_000), steps: []) == nil)
        let bad = StepRecord(id: "s", taskID: "t", idx: 0, tool: "files.move", argsJSON: "{}", risk: "safe", status: "failed", startedAt: Date())
        #expect(ErrorReportCollector.classify(task(.done, ms: 1_000), steps: [bad]) == "tool_error")
    }
}
