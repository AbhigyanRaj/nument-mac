import Foundation

/// Instant, deterministic dictation cleanup (implementation.md Step 23.3). The LLM polish (23.4) runs after this.
public enum DictationCleanup {
    /// Fillers removed when standalone (between word boundaries / punctuation).
    static let fillers = ["um", "umm", "ummm", "uh", "uhh", "uhm", "erm", "er", "hmm", "hmmm", "ah", "aah"]
    /// Hinglish openers removed only at the very start of a sentence.
    static let openers = ["matlab", "haan toh", "toh", "so basically", "basically", "like"]

    static let spoken: [(String, String)] = [
        ("new paragraph", "\n\n"), ("nayi line", "\n"), ("new line", "\n"), ("next line", "\n"),
        ("full stop", "."), ("period", "."), ("question mark", "?"), ("exclamation mark", "!"), ("exclamation point", "!"),
        ("comma", ","), ("colon", ":"), ("semicolon", ";"), ("open bracket", "("), ("close bracket", ")"),
    ]

    public static func clean(_ raw: String, codeMode: Bool = false) -> String {
        var s = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return s }
        if codeMode { return applySpokenPunctuation(s) }
        // 1. fillers
        for f in fillers {
            s = s.replacingOccurrences(of: #"(?i)(^|[\s,])\#(f)[.,!?]?(?=\s|$)"#, with: "$1", options: .regularExpression)
        }
        // 2. stutters / repeated words: "the the" → "the", "I I" → "I"
        s = s.replacingOccurrences(of: #"(?i)\b(\w+)(\s+\1\b)+"#, with: "$1", options: .regularExpression)
        // 3. sentence-start openers
        for o in openers {
            s = s.replacingOccurrences(of: #"(?i)(^|[.!?]\s+)\#(o),?\s+"#, with: "$1", options: .regularExpression)
        }
        // 4. spoken punctuation
        s = applySpokenPunctuation(s)
        // 5. spacing + capitalization
        s = s.replacingOccurrences(of: #"\s+([,.!?;:)])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"([,;:])(?=\S)"#, with: "$1 ", options: .regularExpression)
            .replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"(?<=^|\s)i(?=\s|'|$)"#, with: "I", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        s = capitalizeSentences(s)
        return s
    }

    static func applySpokenPunctuation(_ input: String) -> String {
        var s = input
        for (spokenForm, symbol) in spoken {
            s = s.replacingOccurrences(of: #"(?i)\s*\b\#(spokenForm)\b\s*"#, with: symbol == "\n" || symbol == "\n\n" ? symbol : "\(symbol) ",
                                       options: .regularExpression)
        }
        return s.replacingOccurrences(of: #" +\n"#, with: "\n", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }

    static func capitalizeSentences(_ s: String) -> String {
        var out = ""
        var capNext = true
        for ch in s {
            if capNext, ch.isLetter { out.append(contentsOf: ch.uppercased()); capNext = false; continue }
            out.append(ch)
            if ".!?\n".contains(ch) { capNext = true } else if !ch.isWhitespace { capNext = false }
        }
        return out
    }
}

/// App-aware dictation style (Step 23.4).
public enum DictationStyle: String, Sendable {
    case casualChat, email, document, searchBox, code

    static let chatApps: Set<String> = [
        "net.whatsapp.WhatsApp", "com.tinyspeck.slackmacgap", "com.apple.MobileSMS", "ru.keepcoder.Telegram", "com.hnc.Discord",
        "com.microsoft.teams2", "com.microsoft.teams", "com.facebook.archon", "org.whispersystems.signal-desktop",
    ]
    static let mailApps: Set<String> = [
        "com.apple.mail", "com.microsoft.Outlook", "com.readdle.SparkDesktop", "com.readdle.smartemail-Mac",
        "com.superhuman.electron", "com.mimestream.Mimestream", "it.bloop.airmail2",
    ]
    static let codeApps: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92",
        "com.exafunction.windsurf", "com.cognition.devin", "dev.zed.Zed", "com.apple.dt.Xcode", "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty", "io.alacritty",
    ]
    static let browsers: Set<String> = [
        "com.google.Chrome", "com.apple.Safari", "company.thebrowser.Browser", "com.microsoft.edgemac", "com.brave.Browser",
        "org.mozilla.firefox", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
    ]

    /// `windowTitle` refines browsers: Gmail/Outlook web → email, Slack/WhatsApp/Teams web → chat, Google search → search box.
    public static func forApp(bundleID: String?, windowTitle: String? = nil) -> DictationStyle {
        let id = bundleID ?? ""
        if chatApps.contains(id) { return .casualChat }
        if mailApps.contains(id) { return .email }
        if codeApps.contains(id) || id.hasPrefix("com.jetbrains.") { return .code }
        if browsers.contains(id), let t = windowTitle?.lowercased() {
            if t.contains("gmail") || t.contains("inbox") || t.contains("outlook") || t.contains("compose") { return .email }
            if t.contains("slack") || t.contains("whatsapp") || t.contains("microsoft teams") || t.contains("discord")
                || t.contains("messenger") || t.contains("telegram") { return .casualChat }
            if t.hasSuffix("- google search") || t == "google" { return .searchBox }
            if t.contains("github") || t.contains("colab") || t.contains("codesandbox") || t.contains("replit") { return .code }
        }
        return .document
    }

    /// Description passed to the polish prompt ("" for code = no polish).
    public var promptStyle: String {
        switch self {
        case .casualChat: "casual chat message: relaxed, short, keep Hinglish, no greeting or sign-off added"
        case .email: "email: proper sentences and paragraphs; if the speaker dictated a greeting or sign-off, put each on its own line"
        case .document: "note or document: proper sentences, paragraphs, lists where spoken"
        case .searchBox: "search query: minimal, no trailing period"
        case .code: "message to an AI coding assistant or terminal: fix grammar, spelling and punctuation; keep commands, file names, code, function names and technical terms exactly as said; no greeting; lists only if spoken"
        }
    }
}

extension DictationCleanup {
    static let commandWords: Set<String> = [
        "git", "npm", "npx", "yarn", "pnpm", "bun", "cd", "ls", "cat", "rm", "mkdir", "mv", "cp", "sudo", "brew", "pip",
        "pip3", "python", "python3", "node", "docker", "kubectl", "make", "swift", "cargo", "go", "curl", "ssh", "grep",
        "echo", "export", "chmod", "touch", "vim", "nano", "code", "open", "kill", "pkill", "ps", "tail", "head", "find",
    ]

    /// A shell command (sent as typed, no AI polish) rather than prose to an AI agent typed into a terminal or IDE.
    /// Short English dictation that the local cleanup already left finished: punctuated, capitalised, no
    /// self-corrections, spoken numbers, emails or list cues. Balanced mode skips the AI call for these (it would
    /// return the same text), which saves roughly 40% of cleanup calls.
    public static func alreadyClean(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.unicodeScalars.allSatisfy({ $0.isASCII }) else { return false }
        let words = t.split(whereSeparator: { $0.isWhitespace })
        guard (2...30).contains(words.count) else { return false }
        guard let first = t.first, first.isUppercase || first.isNumber else { return false }
        if words.count > 4, let last = t.last, !".?!".contains(last) { return false }
        let lower = " " + t.lowercased().replacingOccurrences(of: #"[^a-z0-9' ]"#, with: " ", options: .regularExpression) + " "
        let cues = ["no wait", "wait no", "sorry", "scratch that", "i mean", "actually no", "or rather", "no no", "not that",
                    "at the rate", "dot com", "dot in", "underscore", "firstly", "secondly", "point one", "number one", "bullet",
                    "percent", "rupees", "dollars", "hundred", "thousand", "million", "lakh", "crore",
                    "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
                    "fifteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]
        if cues.contains(where: { lower.contains(" \($0) ") }) { return false }
        let fillers = ["um", "umm", "uh", "uhh", "er", "erm", "hmm", "you know", "like like", "kind of like"]
        if fillers.contains(where: { lower.contains(" \($0) ") }) { return false }
        let bare = lower.split(separator: " ")
        if zip(bare, bare.dropFirst()).contains(where: { $0 == $1 && $0 != "that" && $0 != "had" }) { return false }   // "the the"
        if t.range(of: #"(^| )i( |'|$)"#, options: .regularExpression) != nil { return false }      // lone lowercase "i"
        if t.range(of: #"[.?!] +[a-z]"#, options: .regularExpression) != nil { return false }       // sentence starts lowercase
        return true
    }

    /// Whether dictated text should go to the AI clean-up at all. Single words and finished text don't (saves the call
    /// and its latency); Polished always does (it rewrites, not just fixes); code-style text is only cleaned as prose.
    public static func needsCleanup(_ text: String, polished: Bool = false, code: Bool = false) -> Bool {
        guard text.split(whereSeparator: { $0.isWhitespace }).count >= 2 else { return false }
        if code { return !looksLikeCommand(text) }
        if polished { return true }
        return !alreadyClean(text)
    }

    public static func looksLikeCommand(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.contains(" --") || t.contains("&&") || t.contains(" | ") || t.hasPrefix("./") || t.hasPrefix("/") { return true }
        let words = t.split(whereSeparator: { $0.isWhitespace })
        guard let first = words.first?.lowercased().trimmingCharacters(in: .punctuationCharacters) else { return false }
        return words.count <= 8 && commandWords.contains(first)
    }
}

/// Devanagari → casual Roman Hinglish (for matching, memory search and the "Roman" dictation setting) — Step 8.5.
public enum Hinglish {
    static let common: [String: String] = [
        "है": "hai", "हैं": "hain", "मैं": "main", "में": "mein", "नहीं": "nahi", "क्या": "kya", "हाँ": "haan", "हां": "haan",
        "तुम": "tum", "आप": "aap", "हम": "hum", "को": "ko", "का": "ka", "की": "ki", "के": "ke", "से": "se", "पे": "pe", "पर": "par",
        "और": "aur", "भी": "bhi", "तो": "toh", "ठीक": "theek", "अच्छा": "accha", "बोलो": "bolo", "कल": "kal", "आज": "aaj",
        "माँ": "maa", "मां": "maa", "पापा": "papa", "भाई": "bhai", "दीदी": "didi", "जी": "ji", "यार": "yaar", "मिनट": "minute",
        "आ": "aa", "आओ": "aao", "आना": "aana", "हूँ": "hoon", "हूं": "hoon", "था": "tha", "थी": "thi", "जाओ": "jao",
        "रहा": "raha", "रही": "rahi", "रहे": "rahe", "हो": "ho", "गया": "gaya", "गई": "gayi", "कर": "kar", "करो": "karo", "दो": "do",
    ]

    public static func romanize(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) }) else { return text }
        return text.split(separator: " ", omittingEmptySubsequences: false).map { word -> String in
            let w = String(word)
            let core = w.trimmingCharacters(in: .punctuationCharacters)
            if let m = common[core] { return w.replacingOccurrences(of: core, with: m) }
            guard core.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) }) else { return w }
            var latin = core.applyingTransform(.toLatin, reverse: false) ?? core
            latin = latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin
            // Schwa deletion at word end ("kamala" → "kamal") for words longer than 3 letters.
            if latin.count > 3, latin.hasSuffix("a"), !latin.hasSuffix("aa") { latin.removeLast() }
            return w.replacingOccurrences(of: core, with: latin.lowercased())
        }.joined(separator: " ")
    }
}
