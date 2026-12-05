import Foundation
import OmiFoundation
import OmiLLM

/// Replay (feature 3): a request that worked before is done again with the exact same tool calls, no model call.
/// Only action runs are kept (every step changed something, each verified, nothing needed a card, nothing sent
/// a message). The key is the normalized request, so only the same ask replays; a step that fails or now needs a
/// card stops the replay and the agent takes over.
public struct ReplayStep: Sendable, Codable, Equatable {
    public var tool: String
    public var args: String   // serialized JSON object
}

public struct ReplayRecipe: Sendable, Codable, Equatable {
    public var steps: [ReplayStep]
    public var reply: String
    public var successes: Int
    public var failures: Int
    public var lastUsed: Date
}

public actor ReplayBook {
    private let url: URL?
    private var recipes: [String: ReplayRecipe]
    static let maxRecipes = 400

    public init(url: URL?) {
        self.url = url
        if let url, let data = try? Data(contentsOf: url), let r = try? JSONDecoder().decode([String: ReplayRecipe].self, from: data) {
            recipes = r
        } else { recipes = [:] }
    }

    static let fillers: Set<String> = ["please", "pls", "hey", "omi", "ok", "okay", "can", "you", "could", "would", "just", "now", "for", "me", "the", "a", "an"]

    /// "Hey Omi, please open the Downloads folder!" → "open downloads folder".
    public static func key(_ text: String) -> String {
        let words = text.lowercased().unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "/" || $0 == "-" || $0 == "_" ? Character($0) : " " }
        return String(words).split(separator: " ").map(String.init).filter { !fillers.contains($0) }.joined(separator: " ")
    }

    public func lookup(_ text: String) -> ReplayRecipe? {
        let k = Self.key(text)
        guard k.split(separator: " ").count >= 2, let r = recipes[k], r.failures < 2 || r.successes > r.failures * 3 else { return nil }
        return r
    }

    public func record(_ text: String, steps: [ReplayStep], reply: String, now: Date) {
        let k = Self.key(text)
        guard k.split(separator: " ").count >= 2, (1...8).contains(steps.count) else { return }
        var r = recipes[k] ?? ReplayRecipe(steps: steps, reply: reply, successes: 0, failures: 0, lastUsed: now)
        r.steps = steps; r.reply = reply; r.successes += 1; r.lastUsed = now
        recipes[k] = r
        save()
    }

    public func outcome(_ text: String, ok: Bool, now: Date) {
        let k = Self.key(text)
        guard var r = recipes[k] else { return }
        if ok { r.successes += 1 } else { r.failures += 1 }
        r.lastUsed = now
        recipes[k] = r
        save()
    }

    private func save() {
        if recipes.count > Self.maxRecipes {
            for (k, _) in recipes.sorted(by: { $0.value.lastUsed < $1.value.lastUsed }).prefix(recipes.count - Self.maxRecipes) { recipes[k] = nil }
        }
        guard let url, let data = try? JSONEncoder().encode(recipes) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
