import Foundation
import OmiFoundation
import OmiPrivacy
import OmiStore

// Opt-in error reports (Phase 8): failed, hung or interrupted tasks and tool errors, with timings, models, route and
// app version. Never audio, never the request or any message text; a failed tool's one-line error is masked.
// Reports queue on this Mac (Application Support/Omi/error-reports, files 0600). This build never uploads them:
// with no endpoint nothing is ever sent, and the owner can export the queue as a zip to send by hand.

/// One report (JSON file in the queue).
public struct ErrorReport: Codable, Sendable, Equatable {
    public struct Step: Codable, Sendable, Equatable {
        public var tool: String
        public var status: String
        public var ms: Int?
        public var verification: String?
        /// The tool's own failure line, masked and cut to 160 characters. Only for steps that didn't succeed.
        public var error: String?
    }

    public struct Call: Codable, Sendable, Equatable {
        public var job: String
        public var provider: String
        public var model: String
        public var status: String
        public var firstTokenMs: Int?
        public var totalMs: Int?
    }

    public var schema = 1
    public var taskID: String
    /// failed, hung, interrupted, slow or tool_error.
    public var kind: String
    public var status: String
    public var errorCode: String?
    public var startedAt: Date
    public var totalMs: Int?
    /// "local" (rules, no AI call) or the AI jobs used ("chat", "agent", …).
    public var route: String
    public var models: [String]
    public var steps: [Step]
    public var calls: [Call]
    public var appVersion: String
    public var osVersion: String
}

/// The local queue: one JSON file per report, at most `maxFiles` and `maxAge` old.
public struct ErrorReportQueue: Sendable {
    public let directory: URL
    public var maxFiles: Int
    public var maxAge: TimeInterval

    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Omi/error-reports", isDirectory: true)
    }

    public init(directory: URL = ErrorReportQueue.defaultDirectory, maxFiles: Int = 200, maxAge: TimeInterval = 7 * 86_400) {
        self.directory = directory
        self.maxFiles = maxFiles
        self.maxAge = maxAge
    }

    func ensureDirectory() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    /// Writes one report (owner read/write only) and prunes the queue.
    @discardableResult
    public func write(_ report: ErrorReport, now: Date = Date()) throws -> URL {
        try ensureDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(report)
        let safeID = report.taskID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        let url = directory.appendingPathComponent("\(Int(now.timeIntervalSince1970 * 1000))-\(safeID).json")
        guard FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        prune(now: now)
        return url
    }

    /// Report files, oldest first.
    public func files() -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return items.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Drops reports older than `maxAge`, then the oldest beyond `maxFiles`. Returns how many were removed.
    @discardableResult
    public func prune(now: Date = Date()) -> Int {
        var removed = 0
        var kept: [URL] = []
        for url in files() {
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
            if now.timeIntervalSince(date) > maxAge, (try? FileManager.default.removeItem(at: url)) != nil {
                removed += 1
            } else {
                kept.append(url)
            }
        }
        for url in kept.dropLast(maxFiles) where (try? FileManager.default.removeItem(at: url)) != nil { removed += 1 }
        return removed
    }

    /// Where the collector stopped last time (epoch ms in a small file next to the reports).
    var watermarkURL: URL { directory.appendingPathComponent(".watermark") }

    func watermark() -> Date? {
        guard let s = try? String(contentsOf: watermarkURL, encoding: .utf8), let ms = Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    func setWatermark(_ date: Date) {
        try? ensureDirectory()
        let text = String(Int64(date.timeIntervalSince1970 * 1000))
        FileManager.default.createFile(atPath: watermarkURL.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600])
    }

    /// Forget where the collector stopped (reports were turned off): turning them on again starts from then.
    public func resetWatermark() { try? FileManager.default.removeItem(at: watermarkURL) }

    /// Upload is decided at release. In this build nothing is ever sent: with no endpoint the queue only fills
    /// locally; with one set, reports still stay queued until uploading ships. Returns the files that would go.
    public func uploadCandidates(endpoint: String) -> [URL] {
        endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : files()
    }
}

/// Turns finished tasks into reports. Run it only while the owner has opted in.
public struct ErrorReportCollector: Sendable {
    private let database: OmiDatabase
    private let queue: ErrorReportQueue
    private let appVersion: String
    private let osVersion: String
    private let masker: @Sendable () async -> Masker
    private let clock: any OmiClock

    public init(
        database: OmiDatabase, queue: ErrorReportQueue = ErrorReportQueue(), appVersion: String,
        osVersion: String = ProcessInfo.processInfo.operatingSystemVersionString,
        masker: @escaping @Sendable () async -> Masker = { Masker(entities: []) }, clock: any OmiClock = SystemClock()
    ) {
        self.database = database
        self.queue = queue
        self.appVersion = appVersion
        self.osVersion = osVersion
        self.masker = masker
        self.clock = clock
    }

    /// Reports for tasks finished since the last run. The first run only starts the clock (nothing from before the
    /// owner opted in). Returns how many reports were written.
    @discardableResult
    public func collect() async -> Int {
        let now = clock.now
        guard let since = queue.watermark() else {
            queue.setWatermark(now)
            return 0
        }
        let tasks = TaskRepository(database, clock: clock)
        let calls = LLMCallRepository(database)
        guard let finished = try? await tasks.finished(after: since) else { return 0 }
        var written = 0
        var last = since
        let mask = await masker()
        for task in finished {
            if let at = task.finishedAt { last = max(last, at) }
            let steps = (try? await tasks.steps(taskID: task.id)) ?? []
            guard let kind = Self.classify(task, steps: steps) else { continue }
            let llm = (try? await calls.calls(taskID: task.id)) ?? []
            let report = Self.report(task, kind: kind, steps: steps, calls: llm, masker: mask, appVersion: appVersion, osVersion: osVersion)
            if (try? queue.write(report)) != nil { written += 1 }   // file ages are wall-clock
        }
        queue.setWatermark(last)
        queue.prune()
        if written > 0 { Log.event(.app, "error_reports_queued", ["count": .count(written)]) }
        return written
    }

    static let okStepStatuses: Set<String> = ["done", "running", "skipped", "refused", "cancelled"]

    /// Why a task is worth a report, or nil.
    public static func classify(_ task: TaskRecord, steps: [StepRecord]) -> String? {
        let ms = task.totalMs ?? 0
        switch task.status {
        case .failed: return "failed"
        case .interrupted: return "interrupted"
        case .cancelled where ms >= 20_000: return "hung"   // the owner gave up waiting
        default: break
        }
        if steps.contains(where: { !okStepStatuses.contains($0.status) }) { return "tool_error" }
        if task.status == .done, ms >= 60_000 { return "slow" }
        return nil
    }

    static func report(
        _ task: TaskRecord, kind: String, steps: [StepRecord], calls: [LLMCallRecord], masker: Masker, appVersion: String,
        osVersion: String
    ) -> ErrorReport {
        let reportSteps = steps.sorted { $0.idx < $1.idx }.map { s in
            ErrorReport.Step(tool: s.tool, status: s.status, ms: s.durationMs, verification: s.verification.map { Self.clean($0, masker) },
                             error: s.status == "done" ? nil : Self.failureLine(s.resultJSON, masker))
        }
        let reportCalls = calls.map {
            ErrorReport.Call(job: $0.job, provider: $0.provider, model: $0.model, status: $0.status, firstTokenMs: $0.ttftMs,
                             totalMs: $0.totalMs)
        }
        var jobs: [String] = []
        for c in calls where !jobs.contains(c.job) { jobs.append(c.job) }
        var models = (task.models ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        for c in calls where !models.contains(c.model) { models.append(c.model) }
        return ErrorReport(
            taskID: task.id, kind: kind, status: task.status.rawValue, errorCode: task.errorCode, startedAt: task.startedAt,
            totalMs: task.totalMs, route: jobs.isEmpty ? "local" : jobs.joined(separator: "+"), models: models, steps: reportSteps,
            calls: reportCalls, appVersion: appVersion, osVersion: osVersion)
    }

    /// The `summary` of a failed step's result (never its data), masked and short.
    static func failureLine(_ resultJSON: String?, _ masker: Masker) -> String? {
        guard let resultJSON, let data = resultJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let summary = obj["summary"] as? String, !summary.isEmpty else { return nil }
        return clean(summary, masker)
    }

    static func clean(_ text: String, _ masker: Masker) -> String {
        if SecretScanner.containsSecret(text) { return "[withheld]" }
        let masked = masker.mask(text, dataClass: .c2, sensitiveAllowed: false).text
        return masked.count > 160 ? String(masked.prefix(157)) + "…" : masked
    }
}
