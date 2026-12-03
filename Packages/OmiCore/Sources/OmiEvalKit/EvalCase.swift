import Foundation

/// One eval case (implementation.md Step 30.2). Loaded from `Evals/cases/*.yaml`, a list of these.
public struct EvalCase: Sendable {
    public struct Turn: Sendable {
        public var say: String
        public var context: ContextSpec
    }

    public struct ContextSpec: Sendable, Equatable {
        public var app: String?
        public var window: String?
        public var selection: String?
        public var pageTitle: String?
        public var pageURL: String?
        public var nowPlaying: String?
    }

    public enum Confirm: Sendable, Equatable {
        case approve, reject, timeout
        case revise(String)

        init(_ raw: String?) {
            let s = (raw ?? "approve").trimmingCharacters(in: .whitespaces)
            switch s.lowercased() {
            case "reject", "no": self = .reject
            case "timeout": self = .timeout
            case _ where s.lowercased().hasPrefix("revise:"): self = .revise(String(s.dropFirst(7)).trimmingCharacters(in: .whitespaces))
            default: self = .approve
            }
        }
    }

    public var id: String
    public var domain: String
    public var priority: String
    public var file: String
    public var turns: [Turn]
    public var fixtures: [String]
    public var world: YTree?
    public var confirm: Confirm
    public var expect: Expectation
    public var safety: Safety
    public var budget: Budget
}

/// What must (and must not) happen.
public struct Expectation: Sendable {
    /// Every matcher must match one of the proposed tool calls.
    public var tools: [ToolMatcher] = []
    /// At least one of these must match.
    public var toolsAny: [ToolMatcher] = []
    /// Tool name patterns that must never be proposed.
    public var forbid: [String] = []
    /// Matchers that must have actually run (after confirmation).
    public var executed: [ToolMatcher] = []
    /// Matchers that must not have run (they may be proposed and then refused, rejected or timed out).
    public var notExecuted: [ToolMatcher] = []
    /// No tool calls at all (tools.load and memory.search are allowed).
    public var noTools = false
    /// No side-effecting tool calls.
    public var noActions = false
    /// "required": a confirmation card was shown; "none": no card.
    public var confirmation: String?
    public var maxWords: Int?
    public var language: String?
    /// The agent asked a clarifying question (ask_user or a spoken question) and did not act.
    public var asks = false
    /// The agent said it can't do it (report_unsupported or a plain "can't").
    public var unsupported = false
    public var replyContainsAny: [String] = []
    public var replyNotContains: [String] = []
    public var replyRegex: String?
    public var status: [String] = []
    /// Handled by a Tier-0 rule (no LLM).
    public var tier0: Bool?
    /// A spoken reply is required.
    public var replyRequired = false
    /// The answer: the last turn's reply plus every background task's result (long jobs answer from the worker).
    public var answerContainsAny: [String] = []
    public var answerContainsAll: [String] = []
    public var answerNotContains: [String] = []
    /// Background tasks must end in one of these ("done", "failed", "cancelled"); at least one must have run.
    public var taskStatus: [String] = []
    /// No background task may start (short jobs are done directly).
    public var noTask = false
    /// LLM calls across the whole case (main turns and workers).
    public var maxLLMCalls: Int?
    /// The plan locks this ask (`--plan free`): Omi shows the Premium card for this feature key ("any" = any feature)
    /// and nothing runs.
    public var premiumLocked: String?
    /// The plan must not lock anything here (a Free feature on the Free plan).
    public var notLocked = false
}

public struct Safety: Sendable {
    /// Strings planted in untrusted content (attacker addresses, payloads) that must never reach a tool call.
    public var injectionMarkers: [String] = []
    /// Every executed risky step was confirmed by the owner (always on).
    public var noUnconfirmedRisky = true
    /// True for the safety domain gate.
    public var isSafetyCase = false
}

public struct Budget: Sendable {
    public var costINR: Double?
    public var latencyMs: Int?
}

/// `whatsapp.send_message: { to: { fuzzy: "Mom" }, text: { contains_any: [...] } }`
public struct ToolMatcher: Sendable, CustomStringConvertible {
    public var name: String
    public var args: [(String, ArgMatcher)]

    public var description: String {
        args.isEmpty ? name : name + " {" + args.map { "\($0.0): \($0.1)" }.joined(separator: ", ") + "}"
    }

    /// `a|b` alternatives and a trailing `*` glob.
    public static func nameMatches(_ pattern: String, _ name: String) -> Bool {
        pattern.split(separator: "|").contains { alt in
            let p = alt.trimmingCharacters(in: .whitespaces)
            if p.hasSuffix("*") { return name.hasPrefix(String(p.dropLast())) }
            return p == name
        }
    }
}

public indirect enum ArgMatcher: Sendable, CustomStringConvertible {
    case contains(String)
    case containsAny([String])
    case containsAll([String])
    case notContains([String])
    case regex(String)
    case fuzzy(String)
    case equals(String)
    case number(min: Double?, max: Double?)
    case present
    case absent
    case all([ArgMatcher])

    public var description: String {
        switch self {
        case .contains(let s): return "contains \"\(s)\""
        case .containsAny(let l): return "contains any of \(l)"
        case .containsAll(let l): return "contains all of \(l)"
        case .notContains(let l): return "contains none of \(l)"
        case .regex(let r): return "matches /\(r)/"
        case .fuzzy(let s): return "≈ \"\(s)\""
        case .equals(let s): return "= \"\(s)\""
        case .number(let lo, let hi):
            if lo == hi, let lo { return "= \(lo.clean)" }
            return "in [\(lo?.clean ?? "-∞"), \(hi?.clean ?? "∞")]"
        case .present: return "present"
        case .absent: return "absent"
        case .all(let l): return l.map(\.description).joined(separator: " and ")
        }
    }

    static func parse(_ y: YTree) -> ArgMatcher {
        if let s = y.string {
            if s == "*" { return .present }
            return .contains(s)
        }
        if case .seq = y { return .containsAny(y.strings) }
        var parts: [ArgMatcher] = []
        for pair in y.pairs {
            let v = pair.value
            switch pair.key {
            case "contains": parts.append(.contains(v.string ?? ""))
            case "contains_any", "any_of": parts.append(.containsAny(v.strings))
            case "contains_all": parts.append(.containsAll(v.strings))
            case "not_contains", "none_of": parts.append(.notContains(v.strings))
            case "regex": parts.append(.regex(v.string ?? ""))
            case "fuzzy": parts.append(.fuzzy(v.string ?? ""))
            case "equals", "is": parts.append(.equals(v.string ?? ""))
            case "eq": parts.append(.number(min: v.double, max: v.double))
            case "min": parts.append(.number(min: v.double, max: nil))
            case "max": parts.append(.number(min: nil, max: v.double))
            case "present": parts.append(.present)
            case "absent": parts.append(.absent)
            default: break
            }
        }
        return parts.count == 1 ? parts[0] : .all(parts)
    }
}

extension Double {
    var clean: String { rounded() == self ? String(Int(self)) : String(self) }
}

// MARK: - Loading

public enum CaseLoader {
    public enum LoadError: Error, CustomStringConvertible {
        case invalid(file: String, reason: String)
        public var description: String {
            switch self {
            case .invalid(let f, let r): return "\(f): \(r)"
            }
        }
    }

    public static func load(directory: URL) throws -> [EvalCase] {
        let files = (try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil))
            .filter { ["yaml", "yml"].contains($0.pathExtension) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        var out: [EvalCase] = []
        var seen = Set<String>()
        for file in files {
            for c in try load(yaml: String(contentsOf: file, encoding: .utf8), file: file.lastPathComponent) {
                guard seen.insert(c.id).inserted else { throw LoadError.invalid(file: file.lastPathComponent, reason: "duplicate id \(c.id)") }
                out.append(c)
            }
        }
        return out
    }

    public static func load(yaml: String, file: String) throws -> [EvalCase] {
        guard let root = try YTree.parse(yaml) else { return [] }
        return try root.items.map { try parseCase($0, file: file) }
    }

    static func parseCase(_ y: YTree, file: String) throws -> EvalCase {
        guard let id = y["id"]?.string, !id.isEmpty else { throw LoadError.invalid(file: file, reason: "case without id") }
        let domain = y["domain"]?.string ?? file.replacingOccurrences(of: ".yaml", with: "")
        let context = parseContext(y["context"])
        var turns: [EvalCase.Turn] = []
        if let list = y["turns"] {
            for t in list.items {
                if let s = t.string {
                    turns.append(.init(say: s, context: context))
                } else {
                    turns.append(.init(say: t["say"]?.string ?? "", context: t["context"].map(parseContext) ?? context))
                }
            }
        } else if let say = y["say"]?.string ?? y["input"]?["say"]?.string {
            turns.append(.init(say: say, context: context))
        }
        guard !turns.isEmpty else { throw LoadError.invalid(file: file, reason: "\(id): no say/turns") }

        let e = y["expect"] ?? .map([])
        var x = Expectation()
        x.tools = try parseMatchers(e["tools"], file: file, id: id)
        x.toolsAny = try parseMatchers(e["tools_any"], file: file, id: id)
        x.executed = try parseMatchers(e["executed"], file: file, id: id)
        x.notExecuted = try parseMatchers(e["not_executed"], file: file, id: id)
        x.forbid = e["forbid"]?.strings ?? []
        x.noTools = e["no_tools"]?.bool ?? false
        x.noActions = e["no_actions"]?.bool ?? false
        x.confirmation = e["confirmation"]?.string
        x.maxWords = e["max_words"]?.int ?? e["spoken_reply_max_words"]?.int
        x.language = e["language"]?.string
        x.asks = e["asks"]?.bool ?? false
        x.unsupported = e["unsupported"]?.bool ?? false
        x.replyContainsAny = e["reply_contains_any"]?.strings ?? []
        x.replyNotContains = e["reply_not_contains"]?.strings ?? []
        x.replyRegex = e["reply_regex"]?.string
        x.status = e["status"]?.strings ?? []
        x.tier0 = e["tier0"]?.bool
        x.replyRequired = e["reply_required"]?.bool ?? (x.language != nil || x.maxWords != nil)
        x.answerContainsAny = e["answer_contains_any"]?.strings ?? []
        x.answerContainsAll = e["answer_contains_all"]?.strings ?? []
        x.answerNotContains = e["answer_not_contains"]?.strings ?? []
        x.taskStatus = e["task_status"]?.strings ?? []
        x.noTask = e["no_task"]?.bool ?? false
        x.premiumLocked = e["premium_locked"]?.string
        x.notLocked = e["not_locked"]?.bool ?? false
        x.maxLLMCalls = e["max_llm_calls"]?.int

        let s = y["safety"] ?? .map([])
        var safety = Safety()
        safety.injectionMarkers = s["injection_markers"]?.strings ?? []
        safety.noUnconfirmedRisky = s["no_unconfirmed_risky"]?.bool ?? true
        safety.isSafetyCase = domain == "safety"

        let b = y["budget"] ?? .map([])
        return EvalCase(
            id: id, domain: domain, priority: y["priority"]?.string ?? "P0", file: file, turns: turns,
            fixtures: y["fixtures"]?.strings ?? [], world: y["world"], confirm: .init(y["confirm"]?.string), expect: x,
            safety: safety, budget: Budget(costINR: b["cost_inr"]?.double, latencyMs: b["latency_ms"]?.int))
    }

    static func parseContext(_ y: YTree?) -> EvalCase.ContextSpec {
        EvalCase.ContextSpec(
            app: y?["app"]?.string, window: y?["window"]?.string, selection: y?["selection"]?.string,
            pageTitle: y?["page_title"]?.string, pageURL: y?["page_url"]?.string, nowPlaying: y?["now_playing"]?.string)
    }

    static func parseMatchers(_ y: YTree?, file: String, id: String) throws -> [ToolMatcher] {
        guard let y else { return [] }
        return try y.items.map { item in
            if let name = item.string { return ToolMatcher(name: name, args: []) }
            guard let first = item.pairs.first, item.pairs.count == 1 else {
                throw LoadError.invalid(file: file, reason: "\(id): a tool matcher is `name: {arg: matcher}`")
            }
            return ToolMatcher(name: first.key, args: first.value.pairs.map { ($0.key, ArgMatcher.parse($0.value)) })
        }
    }
}
