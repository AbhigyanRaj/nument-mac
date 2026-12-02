import Foundation
import OmiStore

/// Reads the owner's next words as feedback on the last task (I4). Conservative: only clear phrases count, so
/// ordinary follow-ups ("now open Gmail") are never scored.
public enum FeedbackClassifier {
    public static func classify(_ text: String) -> FeedbackSignal? {
        let t = normalize(text)
        guard !t.isEmpty else { return nil }
        let words = t.split(separator: " ").map(String.init)

        let thanks = ["thanks", "thank you", "thank u", "thx", "perfect", "great job", "good job", "well done", "awesome",
                      "shukriya", "dhanyavaad", "dhanyavad", "nice one", "that's it", "thats it", "exactly"]
        if thanks.contains(where: { t == $0 || t.hasPrefix($0 + " ") }) { return .thanks }

        let retry = ["try again", "retry", "try once more", "dobara try", "phir se try", "fir se try", "ek baar aur try"]
        if retry.contains(where: { t == $0 || t.hasPrefix($0 + " ") || (words.count <= 6 && t.contains($0)) }) { return .retry }

        let notCorrections = ["no worries", "no problem", "no thanks", "no need", "nahi chahiye", "no rush"]
        if notCorrections.contains(where: { t.hasPrefix($0) }) { return nil }
        let leads = ["no", "nope", "nah", "wrong", "galat", "nahi", "nahin", "not that", "not this", "that's not", "thats not",
                     "that is not", "that's wrong", "thats wrong", "you got it wrong", "i said", "i meant", "maine bola",
                     "maine kaha"]
        if leads.contains(where: { t == $0 || t.hasPrefix($0 + " ") }) { return .correction }
        let anywhere = ["the other one", "not this one", "not that one", "wrong one", "dusra wala", "doosra wala", "dusri wali",
                        "galat hai", "galat kiya", "that's not what i", "thats not what i", "not what i asked", "not what i meant"]
        if anywhere.contains(where: { t.contains($0) }) { return .correction }
        return nil
    }

    static func normalize(_ text: String) -> String {
        let lowered = text.lowercased().replacingOccurrences(of: "’", with: "'")
        let kept = lowered.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "'" || $0 == " " ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }
}

/// Request keywords for matching workflows: content words, numbers folded to "#" ("7th" and "5th" match).
public enum IntentKeywords {
    static let stop: Set<String> = [
        "a", "an", "the", "to", "of", "in", "on", "at", "for", "and", "or", "then", "also", "after", "with", "from", "by",
        "me", "my", "mine", "i", "i'm", "you", "your", "it", "its", "this", "that", "these", "those", "is", "are", "was",
        "be", "can", "could", "would", "will", "please", "pls", "just", "now", "what", "whats", "what's", "tell", "show",
        "give", "get", "hey", "omi", "ok", "okay", "so", "some", "all", "any", "do", "does", "did", "there", "here", "up",
        "karo", "kar", "kardo", "de", "dena", "dedo", "ka", "ki", "ke", "ko", "se", "mein", "mera", "meri",
        "mere", "hai", "hain", "aur", "phir", "fir", "wala", "wali", "wale", "bhi", "zara", "jara", "yeh", "ye", "woh", "wo",
        "background", "task",
    ]

    public static func of(_ text: String) -> [String] {
        var out = Set<String>()
        for raw in FeedbackClassifier.normalize(text).split(separator: " ") {
            var w = String(raw).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
            if w.range(of: #"^\d+(st|nd|rd|th)?$"#, options: .regularExpression) != nil { w = "#" }
            guard w.count >= 2 || w == "#", !stop.contains(w) else { continue }
            out.insert(w)
        }
        return out.sorted()
    }
}

/// Workflow memory (I2): multi-step runs that worked, found again for similar requests and shown to the planner,
/// so a request that took six rounds of trial the first time goes straight down the known path.
public struct WorkflowMemory: Sendable {
    public let repository: LearningRepository

    public init(_ repository: LearningRepository) {
        self.repository = repository
    }

    /// Steps that don't belong in a reusable recipe.
    static let skipped: Set<String> = ["tools.load", "ask_user", "report_unsupported", "task.status", "task.cancel", "memory.search"]

    /// "github.commits(count, repo)" for each done step, in order, repeats collapsed. nil when it isn't a recipe:
    /// fewer than 2 useful steps, more than 12, or the run ended on a failure.
    public static func template(_ steps: [(tool: String, argNames: [String], ok: Bool)]) -> [String]? {
        guard let last = steps.last, last.ok else { return nil }
        var out: [String] = []
        for s in steps where s.ok && !skipped.contains(s.tool) {
            let t = s.argNames.isEmpty ? s.tool : "\(s.tool)(\(s.argNames.sorted().joined(separator: ", ")))"
            if out.last != t { out.append(t) }
        }
        return (2...12).contains(out.count) ? out : nil
    }

    /// Saves a successful run; returns the workflow id.
    public func remember(intent: String, steps: [String]) async -> String? {
        let kw = IntentKeywords.of(intent)
        guard kw.count >= 2 else { return nil }
        return try? await repository.saveWorkflow(intent: String(intent.prefix(160)), keywords: kw, steps: steps).id
    }

    /// The best matches for `text`: enough shared keywords, weighted by how reliable each workflow has been.
    public func recall(_ text: String, limit: Int = 2) async -> [WorkflowRecord] {
        let q = Set(IntentKeywords.of(text))
        guard q.count >= 2, let all = try? await repository.workflows() else { return [] }
        let scored: [(WorkflowRecord, Double)] = all.compactMap { w in
            guard w.failures <= w.successes else { return nil }
            let k = Set(w.keywordList)
            let shared = q.intersection(k).count
            guard shared >= 2 else { return nil }
            let jaccard = Double(shared) / Double(q.union(k).count)
            guard jaccard >= 0.4 else { return nil }
            return (w, jaccard * w.reliability)
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
    }

    /// The context block: one line per workflow.
    public static func render(_ list: [WorkflowRecord]) -> String {
        guard !list.isEmpty else { return "" }
        let lines = list.map { w in
            let times = w.successes == 1 ? "once" : "\(w.successes)×"
            return "- \"\(w.intent)\": " + w.steps.joined(separator: " → ") + " (worked \(times))"
        }
        return "Similar requests that worked before (follow the same steps if they fit; skip any that don't):\n"
            + lines.joined(separator: "\n")
    }
}
