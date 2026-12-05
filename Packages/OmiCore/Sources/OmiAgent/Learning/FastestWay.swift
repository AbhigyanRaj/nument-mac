import Foundation

/// Fastest Way (feature 4): a training-free bandit over *how* each kind of request gets done. A kind of request is
/// its sorted intent keywords; a method is the route plus the ordered tools of the turn ("agent:shell.run",
/// "agent:apps.open>computer.do", "rule:apps.open", "replay"). Each run scores
/// `success − 0.5·correction − min(ms/10000, 1)`; the method with the best UCB1 score (small exploration bonus) is
/// shown to the model as a one-line hint once it is proven (≥3 runs). Once a week the stats are read into short
/// plain-English lessons for the system context. Pure heuristics: no model call, no training.
public struct FastestWayStats: Sendable, Codable, Equatable {
    public var runs: Int = 0
    public var successes: Int = 0
    public var totalMs: Int = 0
    public var corrections: Int = 0
    public var lastUsed: Date

    public init(lastUsed: Date) { self.lastUsed = lastUsed }

    public var successRate: Double { runs == 0 ? 0 : Double(successes) / Double(runs) }
    public var correctionRate: Double { runs == 0 ? 0 : Double(min(corrections, runs)) / Double(runs) }
    public var averageMs: Double { runs == 0 ? 0 : Double(totalMs) / Double(runs) }
    /// Mean reward per run, in −1.5…1.
    public var reward: Double { successRate - 0.5 * correctionRate - min(averageMs / 10_000, 1) }
}

public struct FastestWayState: Sendable, Codable, Equatable {
    /// intent key → method → stats.
    public var intents: [String: [String: FastestWayStats]] = [:]
    public var lessons: [String] = []
    public var lessonsAt: Date?
}

public actor FastestWay {
    private let url: URL?
    private var state: FastestWayState
    /// Chance a hint is held back so the model tries freely (exploration); clamped to 0…0.2.
    public nonisolated let exploreRate: Double
    /// UCB1 exploration weight. Small: a proven method is not displaced by a barely-tried one.
    public nonisolated let ucbWeight: Double
    private let random: @Sendable () -> Double
    /// The last recorded turn, for `penalizeLast` (not persisted).
    private var last: (key: String, method: String, at: Date)?

    static let maxIntents = 500
    static let maxMethodsPerIntent = 8
    /// Counts are halved past this many runs so the stats follow recent behaviour.
    static let halveAt = 60
    static let minEvidence = 3
    static let refreshInterval: TimeInterval = 7 * 24 * 3600
    static let correctionWindow: TimeInterval = 180
    /// Steps that say nothing about the method.
    static let ignoredTools: Set<String> = ["tools.load", "ask_user", "report_unsupported", "task.status", "task.cancel", "memory.search"]

    public init(url: URL?, exploreRate: Double = 0.05, ucbWeight: Double = 0.25,
                random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }) {
        self.url = url
        self.exploreRate = min(max(exploreRate, 0), 0.2)
        self.ucbWeight = max(ucbWeight, 0)
        self.random = random
        if let url, let data = try? Data(contentsOf: url), let s = try? JSONDecoder().decode(FastestWayState.self, from: data) {
            state = s
        } else { state = FastestWayState() }
    }

    // MARK: - Keys

    /// "Hey Omi, open my Downloads folder" → "downloads folder open". Empty when nothing is left.
    public static func key(_ text: String) -> String {
        IntentKeywords.of(text).sorted().joined(separator: " ")
    }

    /// "agent" + ["tools.load", "shell.run", "shell.run"] → "agent:shell.run"; replays are "replay"; no tools → the route.
    public static func method(route: String, tools: [String]) -> String {
        if route == "replay" { return "replay" }
        var chain: [String] = []
        for t in tools where !ignoredTools.contains(t) && chain.last != t { chain.append(t) }
        return chain.isEmpty ? route : route + ":" + chain.joined(separator: ">")
    }

    /// The tool chain of a method ("agent:apps.open>computer.do" → "apps.open>computer.do"); nil for replay or a bare route.
    static func chain(_ method: String) -> String? {
        guard let colon = method.firstIndex(of: ":") else { return nil }
        let c = method[method.index(after: colon)...]
        return c.isEmpty ? nil : String(c)
    }

    /// How a method reads in a hint or lesson.
    static func label(_ method: String) -> String {
        if method == "replay" { return "replaying the saved steps" }
        return (chain(method) ?? method).replacingOccurrences(of: ">", with: " then ")
    }

    static func seconds(_ ms: Double) -> String {
        let s = ms / 1000
        return s < 10 ? String(format: "%.1f s", s) : "\(Int(s.rounded())) s"
    }

    // MARK: - Recording

    /// One finished turn: `ok` when it ended answered with every step done; `ms` is the whole turn.
    public func record(text: String, method: String, ok: Bool, ms: Int, now: Date = Date()) {
        let k = Self.key(text)
        guard !k.isEmpty, !method.isEmpty else { return }
        var methods = state.intents[k] ?? [:]
        var s = methods[method] ?? FastestWayStats(lastUsed: now)
        s.runs += 1
        if ok { s.successes += 1 }
        s.totalMs += max(ms, 0)
        s.lastUsed = now
        if s.runs > Self.halveAt {
            s.runs /= 2; s.successes /= 2; s.totalMs /= 2; s.corrections /= 2
        }
        methods[method] = s
        if methods.count > Self.maxMethodsPerIntent {
            let drop = methods.sorted { ($0.value.runs, $0.value.lastUsed) < ($1.value.runs, $1.value.lastUsed) }
                .filter { $0.key != method }.prefix(methods.count - Self.maxMethodsPerIntent)
            for (m, _) in drop { methods[m] = nil }
        }
        state.intents[k] = methods
        last = (k, method, now)
        save()
    }

    /// The owner's next words corrected or undid the last turn. `text` (the original request), when given, must
    /// match the last recorded turn; nil takes the last turn as is. Only within 3 minutes, once per turn.
    @discardableResult
    public func penalizeLast(text: String? = nil, now: Date = Date()) -> Bool {
        guard let l = last, now.timeIntervalSince(l.at) < Self.correctionWindow else { return false }
        if let text, Self.key(text) != l.key { return false }
        last = nil
        guard var s = state.intents[l.key]?[l.method] else { return false }
        s.corrections = min(s.corrections + 1, s.runs)
        state.intents[l.key]?[l.method] = s
        save()
        return true
    }

    // MARK: - Choosing

    /// Stats for `text`'s kind of request: the exact key, else the closest one sharing most keywords.
    func methods(for text: String) -> [String: FastestWayStats] {
        let k = Self.key(text)
        guard !k.isEmpty else { return [:] }
        if let exact = state.intents[k] { return exact }
        let q = Set(k.split(separator: " "))
        guard q.count >= 2 else { return [:] }
        var best: (String, Double)?
        for other in state.intents.keys {
            let o = Set(other.split(separator: " "))
            let shared = q.intersection(o).count
            guard shared >= 2 else { continue }
            let j = Double(shared) / Double(q.union(o).count)
            if j >= 0.67, j > (best?.1 ?? 0) { best = (other, j) }
        }
        return best.flatMap { state.intents[$0.0] } ?? [:]
    }

    /// UCB1 score: mean reward plus a small bonus for methods tried less often.
    func ucb(_ s: FastestWayStats, total: Int) -> Double {
        guard s.runs > 0 else { return .infinity }
        return s.reward + ucbWeight * (2 * log(Double(max(total, 1))) / Double(s.runs)).squareRoot()
    }

    /// The method to prefer for `text` (UCB1 over the methods the model can follow), with no evidence floor.
    public func pick(for text: String) -> String? {
        let ms = methods(for: text).filter { Self.chain($0.key) != nil }
        let total = ms.values.reduce(0) { $0 + $1.runs }
        return ms.max { ucb($0.value, total: total) < ucb($1.value, total: total) }?.key
    }

    /// One line for the model's context, or nil: not enough evidence (the best proven method, by UCB1 among those
    /// with ≥3 runs, must work most of the time), or this turn explores (`exploreRate`).
    public func hint(for text: String) -> String? {
        let ms = methods(for: text).filter { Self.chain($0.key) != nil }
        guard !ms.isEmpty else { return nil }
        let total = ms.values.reduce(0) { $0 + $1.runs }
        // Only proven methods are hinted; a new, barely-tried way is left to exploration until it has the runs.
        guard let top = ms.filter({ $0.value.runs >= Self.minEvidence }).max(by: { ucb($0.value, total: total) < ucb($1.value, total: total) }),
              top.value.runs >= Self.minEvidence, top.value.successRate >= 0.6 else { return nil }
        let (bestMethod, best) = (top.key, top.value)
        if random() < exploreRate { return nil }
        let bestLabel = Self.label(bestMethod)
        var line = "Fastest proven way for requests like this: \(bestLabel) (\(Self.seconds(best.averageMs)), worked \(best.successes)/\(best.runs))."
        let worse = ms.filter { m, s in
            m != bestMethod && Self.label(m) != bestLabel && s.runs >= 2
                && (s.successRate < 0.6 || s.averageMs > max(2 * best.averageMs, best.averageMs + 1_500) || s.correctionRate >= 0.3)
        }
        if let w = worse.min(by: { $0.value.reward < $1.value.reward }) {
            let (m, s) = (w.key, w.value)
            let why: String
            if s.successRate < 0.6 {
                why = (s.averageMs > 2 * best.averageMs ? "slow, " : "") + "\(s.successes)/\(s.runs)"
            } else if s.correctionRate >= 0.3 {
                why = "often corrected, \(s.corrections)/\(s.runs)"
            } else {
                why = "slow, \(Self.seconds(s.averageMs))"
            }
            line += " Avoid \(Self.label(m)) here (\(why))."
        }
        return line
    }

    // MARK: - Weekly reflection

    /// Short lessons from all the stats, refreshed when older than 7 days (or empty and older than a day).
    public func weeklyLessons(now: Date = Date()) -> [String] {
        if let at = state.lessonsAt {
            let age = now.timeIntervalSince(at)
            if age < Self.refreshInterval, !(state.lessons.isEmpty && age > 24 * 3600) { return state.lessons }
        }
        state.lessons = Self.lessons(from: state.intents)
        state.lessonsAt = now
        save()
        return state.lessons
    }

    /// The system-context block: a header and at most 5 lessons (6 lines); "" when there are none.
    public func lessonsBlock(now: Date = Date()) -> String {
        let l = weeklyLessons(now: now)
        guard !l.isEmpty else { return "" }
        return "Lessons from your past runs (follow them):\n" + l.prefix(5).map { "- " + $0 }.joined(separator: "\n")
    }

    /// The heuristics: methods that keep failing, much faster alternatives, often-corrected methods. Weighted by
    /// how much evidence each has; at most 6.
    static func lessons(from intents: [String: [String: FastestWayStats]]) -> [String] {
        var found: [(weight: Int, text: String)] = []
        for (key, methods) in intents {
            let kind = "\"\(key)\""
            let proven = methods.filter { $0.value.runs >= minEvidence && $0.value.successRate >= 0.8 }
            let best = proven.max { $0.value.reward < $1.value.reward }
            for (m, s) in methods where s.runs >= minEvidence {
                if s.successRate < 0.5 {
                    var t = "For requests like \(kind), \(label(m)) keeps failing (\(s.successes)/\(s.runs))"
                    if let best, best.key != m { t += "; use \(label(best.key)) instead" }
                    found.append((s.runs * 2, t + "."))
                } else if s.corrections >= 2, s.correctionRate >= 0.3 {
                    found.append((s.runs, "For requests like \(kind), the owner often corrects \(label(m)) (\(s.corrections)/\(s.runs)); check what they meant first."))
                }
            }
            if let best {
                let slower = methods.filter { m, s in
                    m != best.key && label(m) != label(best.key) && s.runs >= 2 && s.successRate >= 0.5
                        && s.averageMs >= 2 * best.value.averageMs && s.averageMs - best.value.averageMs >= 1_000
                }
                if let w = slower.max(by: { $0.value.averageMs < $1.value.averageMs }) {
                    let (m, s) = (w.key, w.value)
                    found.append((best.value.runs + s.runs,
                                  "For requests like \(kind), \(label(best.key)) is much faster (\(seconds(best.value.averageMs)) vs \(seconds(s.averageMs)) with \(label(m)))."))
                }
            }
        }
        return found.sorted { ($0.weight, $1.text) > ($1.weight, $0.text) }.prefix(6).map(\.text)
    }

    // MARK: - Storage

    /// A copy of the stats (tests, debugging).
    public var snapshot: FastestWayState { state }

    private func save() {
        if state.intents.count > Self.maxIntents {
            let lastUsed = state.intents.mapValues { $0.values.map(\.lastUsed).max() ?? .distantPast }
            for (k, _) in lastUsed.sorted(by: { $0.value < $1.value }).prefix(state.intents.count - Self.maxIntents) {
                state.intents[k] = nil
            }
        }
        guard let url, let data = try? JSONEncoder().encode(state) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
