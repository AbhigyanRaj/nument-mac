import Foundation

/// Turns reply text into what a voice should read (Step 10.4):
/// - strips markdown, emoji and code; never reads URLs or code ("I've put the link on screen");
/// - reads numbers, ₹ amounts, times and dates in the reply language
///   ("₹1,200" → "twelve hundred rupees" / "baarah sau rupaye"; "5:30 PM" → "five thirty PM" / "saade paanch baje");
/// - applies the pronunciation lexicon ("IIITD" → "triple I T D", "nument" → "new-ment").
///
/// Pure and cheap (regexes compiled once); runs per chunk on the speech path.
public struct SpeechText: Sendable, Equatable {
    public var lexicon: PronunciationLexicon

    public init(lexicon: PronunciationLexicon = .builtIn) {
        self.lexicon = lexicon
    }

    // MARK: Public helpers

    public static func containsDevanagari(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0900...0x097F).contains($0.value) }
    }

    /// Whether `text` has anything a voice can say (a letter or digit).
    public static func isSpeakable(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }

    public static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace }).filter { $0.contains { $0.isLetter || $0.isNumber } }.count
    }

    /// The first `n` words of `text`, original spacing collapsed.
    public static func prefix(words n: Int, of text: String) -> String {
        guard n > 0 else { return "" }
        var out: [Substring] = []
        var count = 0
        for token in text.split(whereSeparator: { $0.isWhitespace }) {
            out.append(token)
            if token.contains(where: { $0.isLetter || $0.isNumber }) { count += 1 }
            if count >= n { break }
        }
        return out.joined(separator: " ")
    }

    // MARK: Normalize

    public func normalize(_ input: String, language: SpokenLanguage) -> String {
        var removedLink = false
        var removedCode = false
        var text = input

        // 1. Code blocks (also an unclosed fence at the end of a chunk).
        text = P.codeFence.replacing(in: text) { _ in
            removedCode = true
            return " "
        }
        // 2. Markdown images and links → label; bare URLs → removed.
        text = P.mdImage.replacing(in: text) { _ in "" }
        text = P.mdLink.replacing(in: text) { m in
            let label = m.group(1) ?? ""
            if P.url.matches(label) {
                removedLink = true
                return ""
            }
            return label
        }
        text = P.url.replacing(in: text) { _ in
            removedLink = true
            return ""
        }
        text = P.email.replacing(in: text) { m in
            let local = (m.group(1) ?? "").replacingOccurrences(of: ".", with: " dot ")
            let domain = (m.group(2) ?? "").replacingOccurrences(of: ".", with: " dot ")
            return "\(local) at \(domain)"
        }
        // 3. Inline code: short plain words are read, anything else stays on screen.
        text = P.inlineCode.replacing(in: text) { m in
            let inner = m.group(1) ?? ""
            if P.simpleCode.matches(inner), inner.split(separator: " ").count <= 3 {
                return inner.replacingOccurrences(of: "_", with: " ")
            }
            removedCode = true
            // Paths and file names keep the sentence intact: "App/Foo/VoiceCoordinator.swift" -> "VoiceCoordinator".
            let last = inner.split(separator: "/").last.map(String.init) ?? inner
            let base = last.split(separator: ".").first.map(String.init) ?? last
            if !base.isEmpty, P.simpleCode.matches(base), base.count <= 40 {
                return base.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            }
            return "this"
        }
        // 4. Markdown structure and emphasis.
        text = Self.stripMarkdownLines(text)
        text = P.bold.replacing(in: text) { $0.group(2) }
        text = P.strike.replacing(in: text) { $0.group(1) }
        text = P.italicStar.replacing(in: text) { $0.group(1) }
        text = P.italicUnderscore.replacing(in: text) { $0.group(1) }
        // 5. Emoji and symbols.
        text = Self.stripEmoji(text)
        // 6. Pronunciations (before numbers: "e.g.", "Dr.").
        text = lexicon.apply(text)
        // 7. Numbers, money, times, dates.
        if language != .hindi {
            text = SpokenForms(language: language).apply(text)
        }
        // 8. Leftover symbols and spacing.
        text = Self.cleanSymbols(text, language: language)

        if removedLink || removedCode {
            let lower = text.lowercased()
            let mentionsScreen = lower.contains("on screen") || lower.contains("screen par") || lower.contains("स्क्रीन")
            if !mentionsScreen {
                // "Here's the link: <url>" already names the thing → just "It's on screen."
                let named = removedLink ? (lower.contains("link") || text.contains("लिंक")) : lower.contains("code")
                let note = Self.screenNote(link: removedLink, alreadyNamed: named, language: language)
                text = text.isEmpty ? note : Self.endSentence(text, language: language) + " " + note
            }
        }
        return text
    }

    static func screenNote(link: Bool, alreadyNamed: Bool, language: SpokenLanguage) -> String {
        if alreadyNamed {
            switch language {
            case .english: return "It's on screen."
            case .hinglish: return "Screen par hai."
            case .hindi: return "स्क्रीन पर है।"
            }
        }
        switch (language, link) {
        case (.english, true): return "I've put the link on screen."
        case (.english, false): return "I've put the code on screen."
        case (.hinglish, true): return "Link screen par daal diya hai."
        case (.hinglish, false): return "Code screen par daal diya hai."
        case (.hindi, true): return "लिंक स्क्रीन पर डाल दिया है।"
        case (.hindi, false): return "कोड स्क्रीन पर डाल दिया है।"
        }
    }

    static func endSentence(_ text: String, language: SpokenLanguage = .english) -> String {
        guard let last = text.last else { return text }
        if ".!?।…".contains(last) { return text }
        var trimmed = text
        while let l = trimmed.last, ",;:—-".contains(l) || l == " " { trimmed.removeLast() }
        return trimmed + (language == .hindi ? "।" : ".")
    }

    /// Headings, quotes, bullets, numbered lists, tables, rules; lines joined into sentences.
    static func stripMarkdownLines(_ text: String) -> String {
        guard text.contains(where: \.isNewline) || text.hasPrefix("#") || text.hasPrefix(">") || text.hasPrefix("-")
            || text.hasPrefix("*") || text.hasPrefix("•") || text.first?.isNumber == true || text.contains("|")
        else { return text }
        var lines: [String] = []
        for raw in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            var line = String(raw).trimmingCharacters(in: .whitespaces)
            if P.rule.matches(line) { continue }
            line = P.lineHeading.replacing(in: line) { _ in "" }
            line = P.lineQuote.replacing(in: line) { _ in "" }
            line = P.lineBullet.replacing(in: line) { _ in "" }
            line = P.lineNumbered.replacing(in: line) { _ in "" }
            if line.contains("|") {
                if P.tableSeparator.matches(line) { continue }
                line = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }.joined(separator: ", ")
            }
            line = line.trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { lines.append(line) }
        }
        guard lines.count > 1 else { return lines.first ?? "" }
        return lines.enumerated().map { i, line in i == lines.count - 1 ? line : endSentence(line) }
            .joined(separator: " ")
    }

    static func stripEmoji(_ text: String) -> String {
        var out = ""
        for ch in text {
            switch ch {
            case "→", "⇒", "➜", "➡": out += " to "; continue
            case "•", "·", "▪", "◦": out += ", "; continue
            default: break
            }
            let scalars = ch.unicodeScalars
            guard let first = scalars.first else { continue }
            if first.isASCII { out.append(ch); continue }
            let isEmoji =
                scalars.contains { $0.properties.isEmojiPresentation }
                || (first.properties.isEmoji && scalars.contains { $0.value == 0xFE0F || $0.value == 0x200D })
                || (0x2190...0x2BFF).contains(first.value)  // arrows, technical, dingbats, misc symbols
                || (0x1F000...0x1FAFF).contains(first.value)
                || (0xFE00...0xFE0F).contains(first.value)
            if !isEmoji { out.append(ch) }
        }
        return out
    }

    static func cleanSymbols(_ text: String, language: SpokenLanguage) -> String {
        var t = text
        let and = language == .english ? " and " : " aur "
        t = t.replacingOccurrences(of: "&", with: and)
        t = t.replacingOccurrences(of: "=", with: " equals ")
        t = t.replacingOccurrences(of: "@", with: " at ")
        t = t.replacingOccurrences(of: "/", with: " ")
        t = P.leftoverSymbols.replacing(in: t) { _ in " " }
        t = P.standaloneUnderscore.replacing(in: t) { _ in " " }
        t = P.spaces.replacing(in: t) { _ in " " }
        t = P.spaceBeforePunct.replacing(in: t) { $0.group(1) }
        t = P.repeatedPunct.replacing(in: t) { m in
            let s = m.text
            if s.hasPrefix("...") || s.hasPrefix("…") { return "…" }
            return s.first.map(String.init)
        }
        t = P.danglingPunctAtStart.replacing(in: t) { _ in "" }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        // "Here's the link:" with the URL gone → "Here's the link."
        while let last = t.last, ":(-".contains(last) {
            t.removeLast()
            t = t.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty, t.last.map({ !".!?…।".contains($0) }) == true { t += language == .hindi ? "।" : "." }
        }
        return t
    }
}

/// Precompiled patterns.
enum P {
    static let codeFence = Pattern("```[\\s\\S]*?(?:```|$)")
    static let mdImage = Pattern("!\\[[^\\]]*\\]\\([^)]*\\)")
    static let mdLink = Pattern("\\[([^\\]]+)\\]\\(([^)\\s]+)\\)")
    static let url = Pattern("(?:\\b(?:https?|ftp)://|\\bwww\\.)[^\\s<>()\\[\\]]*[^\\s<>()\\[\\].,;:!?'\"]", caseInsensitive: true)
    static let email = Pattern("\\b([A-Za-z0-9._%+-]+)@([A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)+)\\b")
    static let inlineCode = Pattern("`([^`\\n]+)`")
    static let simpleCode = Pattern("^[A-Za-z][A-Za-z0-9 _-]{0,29}$")
    static let bold = Pattern("(\\*\\*|__)(?=\\S)(.+?)(?<=\\S)\\1")
    static let strike = Pattern("~~(.+?)~~")
    static let italicStar = Pattern("(?<![\\w*])\\*(?=\\S)([^*\\n]+?)(?<=\\S)\\*(?![\\w*])")
    static let italicUnderscore = Pattern("(?<![\\w_])_(?=\\S)([^_\\n]+?)(?<=\\S)_(?![\\w_])")
    static let rule = Pattern("^\\s*(?:[-*_]\\s*){3,}$")
    static let lineHeading = Pattern("^#{1,6}\\s+")
    static let lineQuote = Pattern("^>+\\s?")
    static let lineBullet = Pattern("^(?:[-*+•]|\\[[ xX]\\])\\s+")
    static let lineNumbered = Pattern("^\\d{1,2}[.)]\\s+")
    static let tableSeparator = Pattern("^\\|?\\s*:?-{2,}")
    static let leftoverSymbols = Pattern("[*#|~`<>\\[\\]{}^\\\\]+")
    static let standaloneUnderscore = Pattern("(?<![\\p{L}\\p{N}])_+|_+(?![\\p{L}\\p{N}])")
    static let spaces = Pattern("\\s{2,}")
    static let spaceBeforePunct = Pattern("\\s+([,.!?;:।])")
    static let repeatedPunct = Pattern("(?:\\.{3,}|…+)|([,.;:!?])(?:\\s*\\1)+")
    static let danglingPunctAtStart = Pattern("^[\\s,.;:!?—-]+")
}
