import Foundation
import GRDB
import OmiFoundation

/// What the owner's next words said about the last task, as a reward (I4).
public enum FeedbackSignal: String, Codable, Sendable, CaseIterable, DatabaseValueConvertible {
    /// "no, the other one", "galat", "that's not what I said"
    case correction
    /// "try again"
    case retry
    /// "undo that"
    case undo
    /// "thanks", "perfect"
    case thanks
    /// The owner said no to a confirmation.
    case declined

    public var reward: Double {
        switch self {
        case .thanks: return 1
        case .correction, .undo: return -1
        case .retry: return -0.5
        case .declined: return -0.3
        }
    }
}

public struct TaskFeedbackRecord: OmiRecord, Identifiable {
    public static let databaseTableName = "task_feedback"

    public var id: String
    public var taskID: String
    public var signal: FeedbackSignal
    public var reward: Double
    public var createdAt: Date

    public init(id: String, taskID: String, signal: FeedbackSignal, reward: Double, createdAt: Date) {
        self.id = id
        self.taskID = taskID
        self.signal = signal
        self.reward = reward
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, signal, reward
        case taskID = "task_id", createdAt = "created_at"
    }
}

/// A multi-step run that worked: the request's keywords and its tool chain ("github.repos(owner)",
/// "github.commits(repo, count)"). Argument values are never stored.
public struct WorkflowRecord: OmiRecord, Identifiable {
    public static let databaseTableName = "workflow"

    public var id: String
    /// keywords + steps: the same request solved the same way is one row.
    public var signature: String
    /// The latest request it served, as said (stays on this Mac).
    public var intent: String
    /// Space-separated, sorted.
    public var keywords: String
    /// JSON array of step templates.
    public var stepsJSON: String
    public var successes: Int
    public var failures: Int
    public var createdAt: Date
    public var lastUsedAt: Date

    public init(
        id: String, signature: String, intent: String, keywords: String, stepsJSON: String, successes: Int = 1,
        failures: Int = 0, createdAt: Date, lastUsedAt: Date
    ) {
        self.id = id
        self.signature = signature
        self.intent = intent
        self.keywords = keywords
        self.stepsJSON = stepsJSON
        self.successes = successes
        self.failures = failures
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
    }

    public var keywordList: [String] { keywords.split(separator: " ").map(String.init) }
    public var steps: [String] { (try? JSONDecoder().decode([String].self, from: Data(stepsJSON.utf8))) ?? [] }
    /// Laplace-smoothed success rate.
    public var reliability: Double { Double(successes + 1) / Double(successes + failures + 2) }

    enum CodingKeys: String, CodingKey {
        case id, signature, intent, keywords, successes, failures
        case stepsJSON = "steps_json", createdAt = "created_at", lastUsedAt = "last_used_at"
    }
}

/// Feedback rewards and workflow memory, all local.
public struct LearningRepository: Sendable {
    private let writer: any DatabaseWriter
    private let clock: any OmiClock

    public init(_ database: OmiDatabase, clock: any OmiClock = SystemClock()) {
        writer = database.writer
        self.clock = clock
    }

    @discardableResult
    public func addFeedback(taskID: String, signal: FeedbackSignal) async throws -> TaskFeedbackRecord {
        let now = clock.now
        let record = TaskFeedbackRecord(id: OmiID.make(at: now), taskID: taskID, signal: signal, reward: signal.reward, createdAt: now)
        try await writer.write { db in try record.insert(db) }
        return record
    }

    public func feedback(taskID: String) async throws -> [TaskFeedbackRecord] {
        try await writer.read { db in
            try TaskFeedbackRecord.fetchAll(db, sql: "SELECT * FROM task_feedback WHERE task_id = ? ORDER BY created_at", arguments: [taskID])
        }
    }

    /// Records a success: a new workflow, or one more success (and the latest wording) for the same chain.
    @discardableResult
    public func saveWorkflow(intent: String, keywords: [String], steps: [String]) async throws -> WorkflowRecord {
        let now = clock.now
        let kw = Array(Set(keywords)).sorted().joined(separator: " ")
        let signature = kw + " | " + steps.joined(separator: " > ")
        let stepsJSON = String(decoding: try JSONEncoder().encode(steps), as: UTF8.self)
        let id = OmiID.make(at: now)
        return try await writer.write { db in
            if var existing = try WorkflowRecord.fetchOne(db, sql: "SELECT * FROM workflow WHERE signature = ?", arguments: [signature]) {
                existing.successes += 1
                existing.intent = intent
                existing.lastUsedAt = now
                try existing.update(db)
                return existing
            }
            let record = WorkflowRecord(
                id: id, signature: signature, intent: intent, keywords: kw, stepsJSON: stepsJSON, createdAt: now, lastUsedAt: now)
            try record.insert(db)
            return record
        }
    }

    public func markFailure(workflowID: String) async throws {
        try await writer.write { db in
            try db.execute(sql: "UPDATE workflow SET failures = failures + 1 WHERE id = ?", arguments: [workflowID])
        }
    }

    /// Most recently used first.
    public func workflows(limit: Int = 300) async throws -> [WorkflowRecord] {
        try await writer.read { db in
            try WorkflowRecord.fetchAll(db, sql: "SELECT * FROM workflow ORDER BY last_used_at DESC LIMIT ?", arguments: [limit])
        }
    }

    public func deleteWorkflow(_ id: String) async throws {
        try await writer.write { db in try db.execute(sql: "DELETE FROM workflow WHERE id = ?", arguments: [id]) }
    }

    /// Finished tasks as JSON lines for a later planner: {state, actions, outcome, reward}. Requests are kept as
    /// said (the file stays on this Mac); actions carry tool and argument names only, never values or results.
    public func exportTraces(limit: Int = 5_000) async throws -> String {
        try await writer.read { db in
            let tasks = try Row.fetchAll(db, sql: """
                SELECT t.id, t.title, t.status, t.started_at, t.total_ms, COALESCE(SUM(f.reward), 0) AS reward,
                       GROUP_CONCAT(f.signal) AS signals
                FROM task t LEFT JOIN task_feedback f ON f.task_id = t.id
                WHERE t.status != 'running'
                GROUP BY t.id ORDER BY t.started_at DESC LIMIT ?
                """, arguments: [limit])
            var lines: [String] = []
            for t in tasks {
                let id: String = t["id"]
                let steps = try Row.fetchAll(db, sql: "SELECT tool, args_json, status FROM step WHERE task_id = ? ORDER BY idx", arguments: [id])
                let actions: [[String: Any]] = steps.map { s in
                    let args: String = s["args_json"] ?? "{}"
                    let keys = ((try? JSONSerialization.jsonObject(with: Data(args.utf8))) as? [String: Any]).map { Array($0.keys).sorted() } ?? []
                    return ["tool": s["tool"] as String, "args": keys, "status": s["status"] as String]
                }
                let status: String = t["status"]
                let explicit: Double = t["reward"]
                let outcome: Double = status == "done" ? 0.5 : status == "failed" ? -0.5 : 0
                var line: [String: Any] = [
                    "task": id, "state": (t["title"] as String?) ?? "", "actions": actions, "outcome": status,
                    "reward": explicit + outcome, "at": (t["started_at"] as Int64?) ?? 0,
                ]
                if let signals: String = t["signals"] { line["feedback"] = signals.split(separator: ",").map(String.init) }
                if let ms: Int = t["total_ms"] { line["ms"] = ms }
                let data = try JSONSerialization.data(withJSONObject: line, options: [.sortedKeys])
                lines.append(String(decoding: data, as: UTF8.self))
            }
            return lines.joined(separator: "\n")
        }
    }
}
