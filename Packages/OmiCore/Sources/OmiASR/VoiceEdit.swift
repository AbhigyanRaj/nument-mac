import Foundation

/// Voice edits: the owner selects text, dictates an instruction ("make it more formal", "isko short karo") and the
/// selection is replaced by the rewrite. Dictating plain words over a selection still just replaces it, so only
/// speech that reads as an instruction about the selected text becomes an edit.
public enum VoiceEdit {
    /// Selections worth editing: a few characters up to a long email.
    public static let maxSelection = 4_000

    static let leadVerbs: Set<String> = [
        "make", "change", "rewrite", "rephrase", "reword", "translate", "shorten", "shorter", "expand", "fix", "correct",
        "convert", "turn", "summarize", "summarise", "simplify", "polish", "improve", "proofread", "format", "remove",
        "add", "replace", "capitalize", "capitalise", "lowercase", "uppercase", "bullet", "tone", "write", "redo",
        "edit", "condense", "trim", "clean", "put",
    ]
    static let adjectives: Set<String> = [
        "formal", "informal", "casual", "shorter", "longer", "polite", "friendlier", "friendly", "professional", "simpler",
        "concise", "crisper", "clearer", "warmer", "softer", "stronger", "funnier", "bullets", "bullet", "points",
        "hindi", "english", "hinglish", "grammar", "spelling", "typos",
    ]
    /// Hindi: "isko formal karo", "ise chhota kar do", "hindi mein likho".
    static let hindiMarkers: [String] = ["isko", "isse", "ise", "iska", "is ko", "ye ", "yeh "]
    static let hindiVerbs: [String] = ["karo", "kar do", "kardo", "likho", "banao", "bana do", "badlo", "badal do", "sudharo", "theek karo"]

    /// The dictated words read as an instruction about the selection.
    public static func isInstruction(_ said: String) -> Bool {
        let low = said.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let words = low.split { !$0.isLetter }.map(String.init)
        guard !words.isEmpty, words.count <= 25 else { return false }
        if leadVerbs.contains(words[0]) && words.count <= 20 { return true }
        // "more formal please", "shorter", "in Hindi"
        if words.count <= 6, words.contains(where: adjectives.contains) { return true }
        if low.hasPrefix("can you ") || low.hasPrefix("could you ") || low.hasPrefix("please ") {
            let rest = words.drop { ["can", "could", "you", "please"].contains($0) }
            if let first = rest.first, leadVerbs.contains(first) { return true }
        }
        let padded = " " + low + " "
        if hindiMarkers.contains(where: { padded.contains(" " + $0) }), hindiVerbs.contains(where: low.contains) { return true }
        if words.count <= 8, hindiVerbs.contains(where: low.hasSuffix) { return true }
        return false
    }

    /// The rewrite prompt. `selection` and `instruction` are already masked.
    public static func prompt(selection: String, instruction: String, appName: String) -> String {
        """
        Rewrite the SELECTED TEXT the way the owner asked. They said this out loud (speech recognition, may mix Hindi \
        and English): "\(instruction)". The text is in \(appName).
        Keep its meaning, names, numbers and tokens like ⟨PERSON_1⟩ exactly, and keep its language unless they asked \
        for another one (Hindi means Roman Hinglish unless they say Devanagari). Keep line breaks and lists unless \
        asked to change them. No em or en dashes. Output only the new text, no quotes, no comments.

        SELECTED TEXT:
        \(selection)
        """
    }

    /// Rejects an answer instead of a rewrite (empty, or a wild length swing for a non-summary request).
    public static func plausible(_ out: String, selection: String, instruction: String) -> Bool {
        let t = out.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return false }
        let ratio = Double(t.count) / Double(max(selection.count, 1))
        let low = instruction.lowercased()
        let shrinking = ["short", "summar", "concise", "condense", "trim", "chhota", "kam"].contains { low.contains($0) }
        let growing = ["expand", "longer", "detail", "elaborate", "add", "bada", "lamba"].contains { low.contains($0) }
        return ratio >= (shrinking ? 0.03 : 0.25) && ratio <= (growing ? 6 : 3)
    }

    /// Model replies often wrap the text in quotes or a "Here's…" line.
    public static func clean(_ out: String) -> String {
        var t = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if let first = t.split(separator: "\n", maxSplits: 1).first, first.lowercased().hasPrefix("here"), first.hasSuffix(":") {
            t = String(t.dropFirst(first.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for (a, b) in [("\"", "\""), ("\u{201C}", "\u{201D}")] where t.hasPrefix(a) && t.hasSuffix(b) && t.count > 1 {
            t = String(t.dropFirst().dropLast())
        }
        return t.replacingOccurrences(of: " \u{2014} ", with: ", ").replacingOccurrences(of: "\u{2014}", with: ", ")
            .replacingOccurrences(of: " \u{2013} ", with: ", ")
    }
}
