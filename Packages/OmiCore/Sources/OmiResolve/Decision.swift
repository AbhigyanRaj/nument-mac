import Foundation

/// Reply language for questions the resolver asks (Appendix K rule 5: Hinglish when the owner speaks Hinglish).
public enum ReplyLanguage: String, Sendable, Codable {
    case en, hi
}

/// Why a candidate scored the way it did (for logs, tests and the choice UI).
public enum MatchReason: String, Sendable, Codable {
    case alias, role, exact, squash, text, phonetic, none
}

/// A candidate with its final score.
public struct Scored<Candidate: Sendable>: Sendable {
    public let candidate: Candidate
    public let score: Double
    public let base: Double
    public let reason: MatchReason
    /// Exact or alias match (used by resolvers where exact names are decisive, e.g. apps and projects).
    public let decisive: Bool
    /// Uncapped score, used only to order candidates whose capped scores tie at 1.0.
    public let raw: Double

    public init(candidate: Candidate, score: Double, base: Double, reason: MatchReason, decisive: Bool = false,
                raw: Double? = nil) {
        self.candidate = candidate
        self.score = score
        self.base = base
        self.reason = reason
        self.decisive = decisive
        self.raw = raw ?? score
    }
}

/// The outcome of a resolution (Step 15.5 "decide").
public enum Resolution<Candidate: Sendable>: Sendable {
    /// Confident: act without a question.
    case pick(Scored<Candidate>)
    /// Unsure: ask one short question with 1–3 choices (best first).
    case ask(choices: [Scored<Candidate>], question: String)
    /// Nobody close: say so and ask who they mean.
    case notFound(message: String)

    public var picked: Candidate? {
        if case .pick(let s) = self { return s.candidate }
        return nil
    }

    public var choices: [Candidate] {
        switch self {
        case .pick(let s): return [s.candidate]
        case .ask(let c, _): return c.map(\.candidate)
        case .notFound: return []
        }
    }

    public var isAsk: Bool {
        if case .ask = self { return true }
        return false
    }

    public var isNotFound: Bool {
        if case .notFound = self { return true }
        return false
    }
}

/// Thresholds from Step 15.5.
public struct DecisionPolicy: Sendable {
    public var pickThreshold: Double = 0.85
    public var pickMargin: Double = 0.15
    public var askThreshold: Double = 0.60
    /// Other candidates shown alongside the best one must score at least this much.
    public var choiceFloor: Double = 0.50
    public var maxChoices: Int = 3

    public init() {}

    public static let standard = DecisionPolicy()

    /// Apps, projects, profiles: same thresholds; their scorers mark exact names as decisive.
    public static let entities = DecisionPolicy()

    /// Applies the decision rules to scored candidates.
    public func decide<C: Sendable>(
        _ scored: [Scored<C>],
        query: String,
        language: ReplyLanguage,
        kind: EntityKindWording,
        name: (C) -> String
    ) -> Resolution<C> {
        let sorted = scored.sorted { ($0.score, $0.raw) > ($1.score, $1.raw) }
        let decisive = sorted.filter(\.decisive)
        if decisive.count == 1, let only = decisive.first {
            return .pick(only)
        }
        guard let top = sorted.first, top.score >= askThreshold - 1e-9 else {
            return .notFound(message: Copy.notFound(query: query, kind: kind, language: language))
        }
        let second = sorted.count > 1 ? sorted[1].score : 0
        if top.score >= pickThreshold - 1e-9 && top.score - second >= pickMargin - 1e-9 {
            return .pick(top)
        }
        var choices = [top]
        for s in sorted.dropFirst() where choices.count < maxChoices && s.score >= choiceFloor {
            choices.append(s)
        }
        return .ask(choices: choices, question: Copy.choiceQuestion(choices.map { name($0.candidate) }, language: language))
    }
}

/// What kind of thing we are resolving (for wording).
public enum EntityKindWording: Sendable {
    case person, app, project, chromeProfile
}

/// User-facing lines (Appendix K: short, plain, no apologies; Hindi in Devanagari when spoken to in Hindi or Hinglish).
public enum Copy {
    public static func choiceQuestion(_ names: [String], language: ReplyLanguage) -> String {
        switch (names.count, language) {
        case (0, _): return ""
        case (1, .en): return "Do you mean \(names[0])?"
        case (1, .hi): return "\(names[0]), सही?"
        case (_, .en): return names.dropLast().joined(separator: ", ") + " or " + (names.last ?? "") + "?"
        case (_, .hi): return names.dropLast().joined(separator: ", ") + " या " + (names.last ?? "") + "?"
        }
    }

    public static func notFound(query: String, kind: EntityKindWording, language: ReplyLanguage) -> String {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (kind, language) {
        case (.person, .en): return "I don't see anyone called '\(q)'. Who do you mean?"
        case (.person, .hi): return "'\(q)' नाम का कोई नहीं मिला। कौन?"
        case (.app, .en): return "I don't see an app called '\(q)'. Which app?"
        case (.app, .hi): return "'\(q)' नाम का ऐप नहीं मिला। कौन सा ऐप?"
        case (.project, .en): return "I don't see a project called '\(q)'. Which one?"
        case (.project, .hi): return "'\(q)' नाम का प्रोजेक्ट नहीं मिला। कौन सा?"
        case (.chromeProfile, .en): return "I don't see a Chrome profile called '\(q)'. Which one?"
        case (.chromeProfile, .hi): return "'\(q)' नाम की Chrome प्रोफ़ाइल नहीं मिली। कौन सी?"
        }
    }
}
