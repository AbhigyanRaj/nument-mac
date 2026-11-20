import Foundation

/// Picks the LLM job for a turn (plan B2). Conversational turns (small talk, general questions) go to the `chat` job,
/// routed to a faster model in `models-llm.json`; everything that might act goes to `agent`. Chat turns are slim (C1):
/// the compact `system-chat.md` prompt and three tools (memory.search, report_unsupported, tools.load), so a misrouted
/// turn can still look things up, say it can't do something, or load tools (which turns the rest of the turn into an
/// agent turn). Conservative: any action verb, first-person possessive, extra tool pack, selection or page context
/// keeps the turn on `agent`.
public enum ChatRouting {
    /// True when the turn needs nothing beyond the core tools and reads as conversation, not a request to act.
    public static func isConversational(_ text: String, packs: Set<ToolPack>, live: LiveContext) -> Bool {
        guard packs == [.core] else { return false }
        if let s = live.selection, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        let words = Set(text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        guard !words.isEmpty else { return false }
        // An open page only matters when the owner points at it ("this", "isko", "page").
        if live.pageTitle != nil || live.pageURL != nil, !words.isDisjoint(with: deicticWords) { return false }
        return words.isDisjoint(with: actionWords) && words.isDisjoint(with: personalWords) && words.isDisjoint(with: closingWords)
    }

    /// Wrap-ups ("thanks, that's all", "bye", "shukriya") stay on `agent`: the reply must be a few words with no question,
    /// which the chat model follows less reliably, and there's no follow-up to speed up.
    static let closingWords: Set<String> = [
        "thanks", "thank", "thx", "bye", "goodbye", "later", "nothing", "never", "mind", "shukriya", "dhanyavaad", "dhanyawad",
        "alvida", "itna", "शुक्रिया", "धन्यवाद", "बाय",
    ]

    /// Verbs that ask Omi to do something (English, Roman Hindi, Devanagari).
    static let actionWords: Set<String> = [
        "open", "close", "quit", "launch", "start", "stop", "set", "turn", "switch", "play", "pause", "resume", "skip", "send",
        "call", "message", "text", "email", "mail", "tell", "remind", "reminder", "schedule", "book", "order", "buy", "pay",
        "transfer", "delete", "remove", "trash", "move", "copy", "paste", "create", "make", "add", "write", "note", "save",
        "find", "search", "look", "show", "check", "read", "summarize", "summarise", "translate", "lock", "print", "post",
        "share", "install", "run", "kill", "go", "download", "upload", "mute", "unmute", "increase", "decrease", "raise",
        "lower", "enable", "disable", "alarm", "timer", "cancel", "undo", "fix", "update", "edit", "change", "rename",
        "remember", "forget", "notify", "ping", "wish", "reply", "forward", "record", "capture", "screenshot", "type",
        "draft", "compose", "list", "volume", "brightness", "wifi", "bluetooth", "lights",
        "karo", "kar", "kardo", "karna", "karke", "karwa", "karwao", "karwado", "kholo", "khol", "band", "bhejo", "bhej",
        "bhejdo", "bolo", "bol", "lagao", "laga", "chalao", "chala", "bajao", "dikhao", "dhoondo", "dhundo", "banao", "bana",
        "likho", "padho", "rakho", "hatao", "mitao", "yaad", "bhool", "bhulo",
        "करो", "कर", "करना", "खोलो", "बंद", "भेजो", "भेज", "बोलो", "लगाओ", "चलाओ", "बजाओ", "दिखाओ", "ढूंढो", "ढूँढो", "बनाओ",
        "लिखो", "पढ़ो", "याद",
    ]

    static let deicticWords: Set<String> = ["this", "that", "it", "page", "here", "screen", "isko", "iska", "iski", "yeh", "ye", "yahan", "इसको", "इसका", "यह", "ये", "यहाँ"]
    /// Questions about the owner's own life need memory.search and the agent's judgement.
    static let personalWords: Set<String> = [
        "my", "mine", "our", "mera", "meri", "mere", "mujhe", "maine", "hamara", "hamari", "hamare",
        "मेरा", "मेरी", "मेरे", "मुझे", "मैंने", "हमारा", "हमारी",
    ]
}
