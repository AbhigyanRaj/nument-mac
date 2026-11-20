import Foundation
import OmiResolve
import Yams

/// A Tier-0 rule hit (Step 13.2): run `tool` with `args` locally, then say `reply` (empty = silent).
public struct RuleMatch: Sendable, Hashable {
    public let ruleID: String
    public let tool: String
    public let args: [String: String]
    /// Reply in the language the owner used ("Volume 30." / "वॉल्यूम 30 कर दिया।"). May be empty.
    public let reply: String
    public let language: ReplyLanguage
    public let slots: [String: SlotValue]
}

public enum RulesError: Error, Equatable, Sendable {
    case invalidYAML(String)
    case invalidPattern(rule: String, pattern: String, reason: String)
    case unknownSlotType(rule: String, type: String)
    case undefinedSlot(rule: String, slot: String)
    case duplicateRule(String)
}

/// Local, deterministic matcher for simple commands. Strict: the whole utterance must be consumed by one
/// pattern (fillers allowed), otherwise nil and the request goes to the LLM.
public struct RulesEngine: Sendable {
    public typealias AppLookup = @Sendable (String) -> RuleApp?

    struct Rule: Sendable {
        let id: String
        let tool: String
        let args: [String: String]
        let reply: [String: String]
        let patterns: [[Node]]
    }

    indirect enum Node: Sendable {
        case word(String)                 // folded literal
        case slot(name: String, type: SlotType)
        case choice([[Node]], optional: Bool)
    }

    private let rules: [Rule]
    private let appLookup: AppLookup

    /// Rule IDs in priority order.
    public var ruleIDs: [String] { rules.map(\.id) }

    private struct Spec: Decodable {
        let id: String
        let patterns: [String]
        let tool: String
        let args: [String: String]?
        let reply: [String: String]?
    }

    public init(yaml: String, appLookup: @escaping AppLookup) throws {
        let specs: [Spec]
        do {
            specs = try YAMLDecoder().decode([Spec].self, from: yaml)
        } catch {
            throw RulesError.invalidYAML(String(describing: error))
        }
        var seen = Set<String>()
        var rules: [Rule] = []
        for s in specs {
            guard seen.insert(s.id).inserted else { throw RulesError.duplicateRule(s.id) }
            var compiled: [[Node]] = []
            for p in s.patterns {
                let nodes = try PatternParser.parse(p, rule: s.id)
                let slots = Self.slotNames(nodes)
                for template in Array((s.args ?? [:]).values) + Array((s.reply ?? [:]).values) {
                    for name in Self.placeholders(in: template) where !slots.contains(name) {
                        throw RulesError.undefinedSlot(rule: s.id, slot: name)
                    }
                }
                compiled.append(nodes)
            }
            rules.append(Rule(id: s.id, tool: s.tool, args: s.args ?? [:], reply: s.reply ?? [:], patterns: compiled))
        }
        self.rules = rules
        self.appLookup = appLookup
    }

    public init(data: Data, appLookup: @escaping AppLookup) throws {
        try self.init(yaml: String(decoding: data, as: UTF8.self), appLookup: appLookup)
    }

    /// A lookup backed by OmiResolve's AppResolver (confident picks only).
    public static func appLookup(_ resolver: AppResolver) -> AppLookup {
        { query in resolver.pick(query).map { RuleApp(id: $0.id, name: $0.name) } }
    }

    // MARK: - Matching

    /// Matches a transcript. `language` forces the reply language; otherwise it follows the owner's words.
    public func match(_ utterance: String, language: ReplyLanguage? = nil) -> RuleMatch? {
        let raw = Utterance.tokens(utterance)
        let tokens = Utterance.stripFillers(raw)
        guard !tokens.isEmpty else { return nil }
        let folded = tokens.map(Utterance.foldWord)
        for rule in rules {
            for pattern in rule.patterns {
                var binds: [String: SlotValue] = [:]
                if matchNodes(pattern[...], tokens: tokens, folded: folded, pos: 0, binds: &binds) {
                    let lang = language ?? Utterance.language(tokens: tokens, slots: binds)
                    return build(rule, binds: binds, language: lang)
                }
            }
        }
        return nil
    }

    private func build(_ rule: Rule, binds: [String: SlotValue], language: ReplyLanguage) -> RuleMatch {
        var args: [String: String] = [:]
        for (k, template) in rule.args { args[k] = Self.fill(template, binds) { $0.value } }
        let template = rule.reply[language.rawValue] ?? rule.reply["en"] ?? ""
        let reply = Self.fill(template, binds) { language == .hi ? $0.hindiDisplay : $0.display }
        return RuleMatch(ruleID: rule.id, tool: rule.tool, args: args, reply: reply, language: language, slots: binds)
    }

    /// Backtracking matcher: does `nodes` consume exactly `tokens[pos...]`?
    private func matchNodes(_ nodes: ArraySlice<Node>, tokens: [String], folded: [String], pos: Int,
                            binds: inout [String: SlotValue]) -> Bool {
        guard let node = nodes.first else { return pos == tokens.count }
        let rest = nodes.dropFirst()
        switch node {
        case .word(let w):
            guard pos < folded.count, folded[pos] == w else { return false }
            return matchNodes(rest, tokens: tokens, folded: folded, pos: pos + 1, binds: &binds)
        case .choice(let alternatives, let optional):
            for alt in alternatives {
                var saved = binds
                if matchNodes(ArraySlice(alt + rest), tokens: tokens, folded: folded, pos: pos, binds: &saved) {
                    binds = saved
                    return true
                }
            }
            if optional {
                return matchNodes(rest, tokens: tokens, folded: folded, pos: pos, binds: &binds)
            }
            return false
        case .slot(let name, let type):
            let maxLen = min(type.maxTokens, tokens.count - pos)
            guard maxLen >= 1 else { return false }
            for len in 1...maxLen {
                let span = Array(tokens[pos..<(pos + len)])
                guard let value = parseSlot(type, span) else { continue }
                var saved = binds
                saved[name] = value
                if matchNodes(rest, tokens: tokens, folded: folded, pos: pos + len, binds: &saved) {
                    binds = saved
                    return true
                }
            }
            return false
        }
    }

    private func parseSlot(_ type: SlotType, _ span: [String]) -> SlotValue? {
        switch type {
        case .percent: return SlotParsers.percent(span)
        case .duration: return SlotParsers.duration(span)
        case .onoff: return SlotParsers.onoff(span)
        case .app: return SlotParsers.app(span, lookup: appLookup)
        }
    }

    // MARK: - Templates

    static func placeholders(in template: String) -> [String] {
        var out: [String] = []
        var cur: String?
        for c in template {
            if c == "{" { cur = "" } else if c == "}", let name = cur { out.append(name); cur = nil } else if cur != nil { cur?.append(c) }
        }
        return out
    }

    static func fill(_ template: String, _ binds: [String: SlotValue], _ pick: (SlotValue) -> String) -> String {
        var s = template
        for (name, v) in binds { s = s.replacingOccurrences(of: "{\(name)}", with: pick(v)) }
        return s
    }

    static func slotNames(_ nodes: [Node]) -> Set<String> {
        var out = Set<String>()
        for n in nodes {
            switch n {
            case .word: break
            case .slot(let name, _): out.insert(name)
            case .choice(let alts, _): for a in alts { out.formUnion(slotNames(a)) }
            }
        }
        return out
    }
}

// MARK: - Pattern parsing

/// Grammar: words, `{name:type}` slots, `(a|b c)` alternatives, `[a|b]` optional alternatives.
enum PatternParser {
    static func parse(_ pattern: String, rule: String) throws -> [RulesEngine.Node] {
        var lexemes: [String] = []
        var cur = ""
        var inSlot = false
        for c in pattern {
            if inSlot {
                cur.append(c)
                if c == "}" { lexemes.append(cur); cur = ""; inSlot = false }
                continue
            }
            switch c {
            case "{":
                if !cur.isEmpty { lexemes.append(cur); cur = "" }
                cur = "{"
                inSlot = true
            case "(", ")", "[", "]", "|":
                if !cur.isEmpty { lexemes.append(cur); cur = "" }
                lexemes.append(String(c))
            case " ", "\t":
                if !cur.isEmpty { lexemes.append(cur); cur = "" }
            default:
                cur.append(c)
            }
        }
        if inSlot { throw RulesError.invalidPattern(rule: rule, pattern: pattern, reason: "unclosed slot") }
        if !cur.isEmpty { lexemes.append(cur) }

        var i = 0
        func fail(_ reason: String) -> RulesError { .invalidPattern(rule: rule, pattern: pattern, reason: reason) }

        func parseSequence(until closers: Set<String>) throws -> [RulesEngine.Node] {
            var seq: [RulesEngine.Node] = []
            while i < lexemes.count {
                let lx = lexemes[i]
                if closers.contains(lx) || lx == "|" { return seq }
                i += 1
                switch lx {
                case "(", "[":
                    let close = lx == "(" ? ")" : "]"
                    var alts: [[RulesEngine.Node]] = [try parseSequence(until: [close])]
                    while i < lexemes.count && lexemes[i] == "|" {
                        i += 1
                        alts.append(try parseSequence(until: [close]))
                    }
                    guard i < lexemes.count, lexemes[i] == close else { throw fail("missing \(close)") }
                    i += 1
                    seq.append(.choice(alts, optional: lx == "["))
                case ")", "]":
                    throw fail("unexpected \(lx)")
                default:
                    if lx.hasPrefix("{") {
                        let inner = lx.dropFirst().dropLast()
                        let parts = inner.split(separator: ":", maxSplits: 1).map(String.init)
                        guard parts.count == 2, !parts[0].isEmpty else { throw fail("slot needs {name:type}") }
                        guard let type = SlotType(rawValue: parts[1]) else {
                            throw RulesError.unknownSlotType(rule: rule, type: parts[1])
                        }
                        seq.append(.slot(name: parts[0], type: type))
                    } else {
                        for w in Utterance.tokens(lx) { seq.append(.word(Utterance.foldWord(w))) }
                    }
                }
            }
            return seq
        }

        let nodes = try parseSequence(until: [])
        if i != lexemes.count { throw fail("unexpected \(lexemes[i])") }
        if nodes.isEmpty { throw fail("empty pattern") }
        return nodes
    }
}

// MARK: - Utterance normalization

enum Utterance {
    /// Lowercase tokens; Devanagari → Latin; "%" → "percent"; "wi-fi" → "wi fi"; apostrophes dropped.
    static func tokens(_ text: String) -> [String] {
        let latin = NameNormalizer.toLatin(text).lowercased()
        var out: [String] = []
        var cur = ""
        func flush() { if !cur.isEmpty { out.append(cur); cur = "" } }
        let chars = Array(latin)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "%" {
                flush(); out.append("percent")
            } else if c == "'" || c == "’" {
                // "what's" → "whats"
            } else if c == "." , !cur.isEmpty, cur.last?.isNumber == true, i + 1 < chars.count, chars[i + 1].isNumber {
                cur.append(c) // decimal "1.5"
            } else if c.isLetter || c.isNumber {
                cur.append(c)
            } else {
                flush()
            }
            i += 1
        }
        flush()
        return out
    }

    /// Spelling-tolerant comparison key (awaaz/aawaz/avaaz, kholo/kholoo, chalu/chaalu).
    static func foldWord(_ w: String) -> String {
        if w.first?.isNumber == true { return w }
        return NameNormalizer.fold(w)
    }

    static let fillersAnywhere: Set<String> = ["um", "umm", "uh", "uhh", "erm", "er", "hmm", "hm", "ah", "please", "pls", "plz",
                                               "zara", "jara", "kindly"]
    static let leadingPhrases: [[String]] = [
        ["hey", "omi"], ["ok", "omi"], ["okay", "omi"], ["hi", "omi"], ["omi"], ["hey"], ["ok"], ["okay"], ["so"],
        ["can", "you"], ["could", "you"], ["would", "you"], ["will", "you"], ["just"], ["acha"], ["achha"], ["accha"],
        ["haan"], ["arre"], ["arey"], ["yaar"], ["now"], ["abhi"], ["i", "want", "to"], ["i", "wanna"],
    ]
    static let trailingPhrases: [[String]] = [
        ["please"], ["na"], ["yaar"], ["now"], ["abhi"], ["for", "me"], ["jaldi"], ["thanks"], ["thank", "you"],
        ["omi"], ["right", "now"], ["jaldi", "se"], ["bhai"],
    ]

    static func stripFillers(_ tokens: [String]) -> [String] {
        var t = tokens.filter { !fillersAnywhere.contains($0) }
        var changed = true
        while changed {
            changed = false
            for p in leadingPhrases where t.count > p.count && Array(t.prefix(p.count)) == p {
                t.removeFirst(p.count); changed = true; break
            }
            for p in trailingPhrases where t.count > p.count && Array(t.suffix(p.count)) == p {
                t.removeLast(p.count); changed = true; break
            }
        }
        // Stutters: "the the", "volume volume".
        var out: [String] = []
        for w in t where w != out.last { out.append(w) }
        return out
    }

    /// Hinglish markers: if the owner used them, reply in Hinglish (Appendix K rule 5).
    static let hindiMarkers: Set<String> = [
        "karo", "kar", "kardo", "kholo", "khol", "band", "bandh", "chalu", "chaalu", "kya", "hai", "hain", "kitne", "baje",
        "aaj", "kaun", "kaunsa", "konsa", "lagao", "laga", "lo", "lelo", "ruko", "ruk", "jao", "bas", "chup", "wapas",
        "awaaz", "aawaz", "avaaz", "awaz", "badhao", "badha", "kam", "tez", "dheere", "dheemi", "gaana", "gana", "agla",
        "pichla", "pichhla", "chalao", "chala", "bajao", "rok", "roko", "roshni", "ka", "ki", "pe", "par", "chhupao",
        "chupao", "ghatao", "zyada", "thoda", "din", "batao", "rehne", "chhodo", "chodo", "minute", "ghanta", "ghante",
        "shuru", "neeche", "upar", "lena", "le", "badlo", "dikhao",
    ]

    static func language(tokens: [String], slots: [String: SlotValue]) -> ReplyLanguage {
        if slots.values.contains(where: \.hindi) { return .hi }
        return tokens.contains(where: hindiMarkers.contains) ? .hi : .en
    }
}
