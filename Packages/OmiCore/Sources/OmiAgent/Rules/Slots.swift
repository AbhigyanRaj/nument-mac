import Foundation
import OmiResolve

/// Slot types usable in `rules.yaml` patterns: `{n:percent}`, `{d:duration}`, `{s:onoff}`, `{app:app}`.
public enum SlotType: String, Sendable, Codable, CaseIterable {
    case percent, duration, onoff, app

    /// Longest token span a slot may cover.
    var maxTokens: Int {
        switch self {
        case .percent: return 4
        case .duration: return 6
        case .onoff: return 1
        case .app: return 4
        }
    }
}

/// An app the rules engine can target.
public struct RuleApp: Sendable, Hashable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

/// A filled slot.
public struct SlotValue: Sendable, Hashable {
    /// Machine value used in tool arguments: "30", "300" (seconds), "on", "com.tinyspeck.slackmacgap".
    public let value: String
    /// Human value used in replies: "30", "5 minutes", "on", "Slack".
    public let display: String
    /// Whether the spoken words were Hindi ("tees", "paanch minute", "band").
    public let hindi: Bool
    /// Value in Hindi replies (Devanagari): "5 मिनट", "बंद". Defaults to `display`.
    public let hindiDisplay: String

    public init(value: String, display: String, hindi: Bool, hindiDisplay: String? = nil) {
        self.value = value
        self.display = display
        self.hindi = hindi
        self.hindiDisplay = hindiDisplay ?? display
    }
}

enum SlotParsers {
    // MARK: percent

    static let percentSuffix: Set<String> = ["percent", "pratishat", "prateeshat", "pc"]

    static func percent(_ tokens: [String]) -> SlotValue? {
        var t = tokens
        if t.count >= 2, t[t.count - 2] == "per", t[t.count - 1] == "cent" { t.removeLast(2) }
        if let last = t.last, percentSuffix.contains(last) { t.removeLast() }
        guard !t.isEmpty else { return nil }
        let hindi = t.contains { NumberWords.isHindiNumber($0) && Double($0) == nil }
        if t.count == 1, let w = t.first {
            switch w {
            case "full", "max", "maximum", "poora", "pura", "puri", "poori": return SlotValue(value: "100", display: "100", hindi: false)
            case "half", "aadha", "adha", "aadhi", "adhi": return SlotValue(value: "50", display: "50", hindi: w != "half")
            default: break
            }
        }
        guard let n = NumberWords.parse(t), n >= 0, n <= 100, n == n.rounded() else { return nil }
        let v = String(Int(n))
        return SlotValue(value: v, display: v, hindi: hindi)
    }

    // MARK: duration

    static let unitSeconds: [String: Int] = [
        "s": 1, "sec": 1, "secs": 1, "second": 1, "seconds": 1, "sekand": 1,
        "m": 60, "min": 60, "mins": 60, "minute": 60, "minutes": 60, "minat": 60, "minit": 60,
        "h": 3600, "hr": 3600, "hrs": 3600, "hour": 3600, "hours": 3600, "ghanta": 3600, "ghante": 3600, "ghanton": 3600,
    ]

    static let hindiUnits: Set<String> = ["ghanta", "ghante", "ghanton", "sekand", "minat", "minit"]

    /// "5 min", "five minutes", "paanch minute", "an hour", "half an hour", "aadha ghanta", "dedh ghanta",
    /// "1 hour 30 minutes", "1 ghanta 30 minute", "90 seconds", "5m", "10sec".
    static func duration(_ tokens: [String]) -> SlotValue? {
        var total = 0.0
        var i = 0
        var hindi = false
        var sawUnit = false
        let t = splitAttached(tokens)
        while i < t.count {
            if t[i] == "and" || t[i] == "aur" {
                guard sawUnit else { return nil }
                i += 1
                continue
            }
            // Fixed phrases.
            if t[i] == "half" && i + 2 < t.count && (t[i + 1] == "an" || t[i + 1] == "a") && t[i + 2] == "hour" {
                total += 1800; i += 3; sawUnit = true; continue
            }
            if let fraction = hindiFraction(t[i]), i + 1 < t.count, let unit = unitSeconds[t[i + 1]] {
                total += fraction * Double(unit); i += 2; sawUnit = true; hindi = true; continue
            }
            // number + unit (number may be 1–2 words: "twenty five minutes").
            var matched = false
            for len in stride(from: min(2, t.count - i - 1), through: 1, by: -1) {
                let numTokens = Array(t[i..<(i + len)])
                guard i + len < t.count, let unit = unitSeconds[t[i + len]] else { continue }
                let n: Double?
                if numTokens == ["a"] || numTokens == ["an"] || numTokens == ["ek"] { n = 1 } else { n = NumberWords.parse(numTokens) }
                guard let value = n, value > 0 else { continue }
                if hindiUnits.contains(t[i + len])
                    || numTokens.contains(where: { Double($0) == nil && NumberWords.isHindiNumber($0) }) {
                    hindi = true
                }
                total += value * Double(unit)
                i += len + 1
                matched = true
                sawUnit = true
                break
            }
            if !matched { return nil }
        }
        guard sawUnit, total >= 1, total <= 86_400 else { return nil }
        let seconds = Int(total.rounded())
        return SlotValue(value: String(seconds), display: tokens.joined(separator: " "), hindi: hindi, hindiDisplay: hindiDuration(seconds))
    }

    /// 300 → "5 मिनट", 5400 → "1 घंटे 30 मिनट", 90 → "1 मिनट 30 सेकंड" (digits, Devanagari units).
    static func hindiDuration(_ seconds: Int) -> String {
        let h = seconds / 3600, m = seconds % 3600 / 60, s = seconds % 60
        var parts: [String] = []
        if h > 0 { parts.append("\(h) घंटे") }
        if m > 0 { parts.append("\(m) मिनट") }
        if s > 0 { parts.append("\(s) सेकंड") }
        return parts.joined(separator: " ")
    }

    /// "5m" → ["5", "m"], "10sec" → ["10", "sec"].
    static func splitAttached(_ tokens: [String]) -> [String] {
        var out: [String] = []
        for tok in tokens {
            if let firstLetter = tok.firstIndex(where: \.isLetter), firstLetter != tok.startIndex,
               tok[..<firstLetter].allSatisfy(\.isNumber), unitSeconds[String(tok[firstLetter...])] != nil {
                out.append(String(tok[..<firstLetter]))
                out.append(String(tok[firstLetter...]))
            } else {
                out.append(tok)
            }
        }
        return out
    }

    /// aadha = ½, dedh = 1½, dhai = 2½, sava = 1¼, paune = ¾ (Appendix H).
    static func hindiFraction(_ w: String) -> Double? {
        switch w {
        case "aadha", "adha", "aadhe", "adhe": return 0.5
        case "dedh", "derh": return 1.5
        case "dhai", "dhaai", "adhai": return 2.5
        case "sava", "savaa": return 1.25
        case "paune", "pauna": return 0.75
        default: return nil
        }
    }

    // MARK: onoff

    static let on: Set<String> = ["on", "chalu", "chaalu", "enable", "enabled", "activate", "start", "shuru"]
    static let off: Set<String> = ["off", "band", "bandh", "disable", "disabled", "deactivate", "stop"]
    static let hindiOnOff: Set<String> = ["chalu", "chaalu", "band", "bandh", "shuru"]

    static func onoff(_ tokens: [String]) -> SlotValue? {
        guard tokens.count == 1, let w = tokens.first else { return nil }
        let hindi = hindiOnOff.contains(w)
        if on.contains(w) { return SlotValue(value: "on", display: "on", hindi: hindi, hindiDisplay: "चालू") }
        if off.contains(w) { return SlotValue(value: "off", display: "off", hindi: hindi, hindiDisplay: "बंद") }
        return nil
    }

    // MARK: app

    /// Words that never belong inside an app name; they signal a compound request ("open Slack and message Rahul").
    static let appStopWords: Set<String> = [
        "and", "aur", "then", "phir", "fir", "also", "bhi", "ko", "se", "message", "send", "bhejo", "call", "mail",
        "email", "with", "to", "for", "about", "tell", "ask", "search", "find", "play", "type", "write",
    ]

    static func app(_ tokens: [String], lookup: RulesEngine.AppLookup) -> SlotValue? {
        guard !tokens.isEmpty, !tokens.contains(where: appStopWords.contains) else { return nil }
        guard let app = lookup(tokens.joined(separator: " ")) else { return nil }
        return SlotValue(value: app.id, display: app.name, hindi: false)
    }
}
