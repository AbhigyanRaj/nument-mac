import Foundation
import Synchronization

/// One replayable step: what to do to which element, named by role + label + question (never by id or position).
public struct SkillStep: Sendable, Equatable, Codable {
    public var op: ComputerAction.Op
    public var target: TargetDescriptor?
    public var text: String?
    public var option: String?
    public var checked: Bool?
    public var keys: String?
    public var enter: Bool?
    public var url: String?
    public var name: String?
    public var direction: String?

    public init(_ a: ComputerAction, target: UIElement?) {
        op = a.op
        self.target = target?.descriptor
        text = a.text
        option = a.option
        checked = a.checked
        keys = a.keys
        enter = a.enter
        url = a.url
        name = a.name
        direction = a.direction
    }

    /// The action for a concrete element of a new observation.
    public func action(id: String?) -> ComputerAction {
        ComputerAction(op: op, id: id, text: text, option: option, checked: checked, direction: direction, keys: keys, enter: enter,
                       name: name, url: url)
    }

    /// Steps that only make sense with a position (vision / CUA) can't be replayed.
    public var replayable: Bool { op != .clickPoint }
}

/// A compact trace of a task that worked.
public struct Skill: Sendable, Equatable, Codable {
    public var app: String
    public var host: String?
    public var task: String
    public var intent: [String]
    public var steps: [SkillStep]
    public var successes: Int
    public var failures: Int
    public var lastUsed: Date

    public init(app: String, host: String?, task: String, steps: [SkillStep], successes: Int = 1, failures: Int = 0, lastUsed: Date = Date()) {
        self.app = app
        self.host = host
        self.task = task
        self.intent = SkillCache.intentTokens(task)
        self.steps = steps
        self.successes = successes
        self.failures = failures
        self.lastUsed = lastUsed
    }
}

/// Skills memory (Step 5): after a successful task, its trace is stored by app/host + task intent; next time the same
/// intent replays it with verification before any LLM call. JSON file, small (≤ 200 skills).
public final class SkillCache: Sendable {
    let url: URL?
    private let state: Mutex<[Skill]>

    /// `url` nil → memory only (tests).
    public init(url: URL?) {
        self.url = url
        var loaded: [Skill] = []
        if let url, let data = try? Data(contentsOf: url) { loaded = (try? JSONDecoder.iso.decode([Skill].self, from: data)) ?? [] }
        state = Mutex(loaded)
    }

    static let stopwords: Set<String> = ["the", "a", "an", "my", "me", "for", "to", "on", "in", "of", "and", "please", "this", "that",
                                         "it", "with", "from", "kar", "do", "karo", "de", "yeh", "ye", "is", "can", "you", "using"]

    public static func intentTokens(_ task: String) -> [String] {
        let words = task.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        return Array(Set(words.filter { !stopwords.contains($0) && $0.count > 1 })).sorted()
    }

    static func similarity(_ a: [String], _ b: [String]) -> Double {
        let sa = Set(a), sb = Set(b)
        guard !sa.isEmpty || !sb.isEmpty else { return 0 }
        return Double(sa.intersection(sb).count) / Double(sa.union(sb).count)
    }

    /// Best stored skill for this app/host and task. Typed text that came from the old task's own words is only
    /// reused when the intent is identical (so "message Priya: hi" never replays "hello" from an older task).
    public func lookup(app: String, host: String?, task: String, threshold: Double = 0.85) -> Skill? {
        let intent = Self.intentTokens(task)
        let skills = state.withLock { $0 }
        var best: (Skill, Double)?
        for s in skills where s.app.lowercased() == app.lowercased() && s.host == host && s.failures < 3 {
            let sim = Self.similarity(s.intent, intent)
            guard sim >= threshold, sim == 1 || !Self.usesTaskWords(s) else { continue }
            if best == nil || sim > best!.1 { best = (s, sim) }
        }
        return best?.0
    }

    /// True when some typed text is lifted from the task sentence (task-specific content).
    static func usesTaskWords(_ s: Skill) -> Bool {
        let task = s.task.lowercased()
        return s.steps.contains { step in
            guard let t = step.text?.lowercased(), t.count >= 3 else { return false }
            return task.contains(t)
        }
    }

    public func record(_ skill: Skill) {
        guard skill.steps.contains(where: \.replayable), skill.steps.allSatisfy(\.replayable) else { return }
        state.withLock { skills in
            if let i = skills.firstIndex(where: { $0.app == skill.app && $0.host == skill.host && $0.intent == skill.intent }) {
                var s = skill
                s.successes = skills[i].successes + 1
                skills[i] = s
            } else {
                skills.append(skill)
            }
            if skills.count > 200 { skills.sort { $0.lastUsed > $1.lastUsed }; skills.removeLast(skills.count - 200) }
        }
        save()
    }

    public func markFailure(_ skill: Skill) {
        state.withLock { skills in
            if let i = skills.firstIndex(where: { $0.app == skill.app && $0.host == skill.host && $0.intent == skill.intent }) {
                skills[i].failures += 1
            }
        }
        save()
    }

    public var all: [Skill] { state.withLock { $0 } }

    func save() {
        guard let url else { return }
        let data = state.withLock { try? JSONEncoder.iso.encode($0) }
        guard let data else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

/// Audit log (Step 4): one JSON line per perceived target + action + result, under Application Support/Omi.
public final class ComputerAuditLog: Sendable {
    let url: URL?
    private let lock = Mutex(())

    public init(url: URL?) { self.url = url }

    public struct Entry: Codable, Sendable {
        public var at: Date
        public var run: String
        public var layer: String
        public var app: String
        public var url: String?
        public var target: String?
        public var action: String
        public var risk: String
        public var ok: Bool
        public var detail: String
        public var ms: Int
    }

    public func append(_ e: Entry) {
        guard let url else { return }
        guard var line = try? JSONEncoder.iso.encode(e) else { return }
        line.append(0x0A)
        lock.withLock { _ in
            let fm = FileManager.default
            if !fm.fileExists(atPath: url.path) {
                try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            guard let h = try? FileHandle(forWritingTo: url) else { return }
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: line)
        }
    }
}

extension JSONEncoder {
    static var iso: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }
}

extension JSONDecoder {
    static var iso: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
