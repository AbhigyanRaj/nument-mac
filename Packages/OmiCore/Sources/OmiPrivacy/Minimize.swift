import Foundation

/// A chat message as read from WhatsApp (before minimization).
public struct ChatMessage: Sendable, Hashable {
    public enum Content: Sendable, Hashable {
        case text(String)
        case photo(caption: String?)
        case voiceNote(seconds: Int)
        case video(caption: String?)
        case document(name: String)
        case sticker
    }

    public var sender: String
    public var content: Content
    public var date: Date?

    public init(sender: String, content: Content, date: Date? = nil) {
        self.sender = sender
        self.content = content
        self.date = date
    }

    public init(sender: String, text: String, date: Date? = nil) {
        self.init(sender: sender, content: .text(text), date: date)
    }
}

/// Unread messages in one chat.
public struct UnreadChat: Sendable, Hashable {
    public var chat: String
    public var messages: [ChatMessage]

    public init(chat: String, messages: [ChatMessage]) {
        self.chat = chat
        self.messages = messages
    }
}

/// One email in a thread.
public struct EmailMessage: Sendable, Hashable {
    public var from: String
    public var date: Date?
    public var body: String

    public init(from: String, date: Date? = nil, body: String) {
        self.from = from
        self.date = date
        self.body = body
    }
}

/// One inbox row.
public struct InboxItem: Sendable, Hashable {
    public var from: String
    public var subject: String
    public var snippet: String

    public init(from: String, subject: String, snippet: String) {
        self.from = from
        self.subject = subject
        self.snippet = snippet
    }
}

/// A minimized line ready for the model (before masking).
public struct MinimalLine: Sendable, Hashable {
    public var sender: String
    public var text: String
}

/// Minimum data per tool output (Step 12.4). Pure functions.
public enum Minimizer {
    public enum Limits {
        public static let chatMessages = 15, chatChars = 300
        public static let unreadChats = 10, unreadPerChat = 5, unreadChars = 200
        public static let threadMessages = 3, threadChars = 1_500
        public static let inboxItems = 15, inboxSnippet = 160
        public static let fileChars = 8_000
        public static let screenChars = 6_000
        public static let memoryItems = 10, memoryTokens = 1_200
    }

    /// Cuts to at most `max` characters at a word boundary and adds "…".
    public static func truncate(_ s: String, max: Int) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count > max, max > 1 else { return t }
        let cut = t.prefix(max - 1)
        if let space = cut.lastIndex(where: \.isWhitespace), cut.distance(from: cut.startIndex, to: space) > max / 2 {
            return String(cut[..<space]) + "…"
        }
        return String(cut) + "…"
    }

    /// Media placeholders: `[photo]`, `[voice note 0:42]`.
    public static func render(_ c: ChatMessage.Content, maxChars: Int) -> String {
        switch c {
        case .text(let t): return truncate(t, max: maxChars)
        case .photo(let caption): return caption.map { "[photo] " + truncate($0, max: maxChars) } ?? "[photo]"
        case .voiceNote(let s): return "[voice note \(s / 60):\(String(format: "%02d", s % 60))]"
        case .video(let caption): return caption.map { "[video] " + truncate($0, max: maxChars) } ?? "[video]"
        case .document(let name): return "[document: \(truncate(name, max: 60))]"
        case .sticker: return "[sticker]"
        }
    }

    /// WhatsApp chat read: last 15 messages, each ≤ 300 chars, media as placeholders.
    public static func whatsAppChat(_ messages: [ChatMessage]) -> [MinimalLine] {
        messages.suffix(Limits.chatMessages).map {
            MinimalLine(sender: $0.sender, text: render($0.content, maxChars: Limits.chatChars))
        }
    }

    /// Unread summary: max 10 chats; per chat the last 5 unread, ≤ 200 chars each.
    public static func unreadSummary(_ chats: [UnreadChat]) -> [(chat: String, lines: [MinimalLine])] {
        chats.prefix(Limits.unreadChats).map { c in
            (c.chat, c.messages.suffix(Limits.unreadPerChat).map {
                MinimalLine(sender: $0.sender, text: render($0.content, maxChars: Limits.unreadChars))
            })
        }
    }

    /// Gmail thread: last 3 messages, quoted history and signatures stripped, ≤ 1,500 chars each.
    public static func gmailThread(_ messages: [EmailMessage]) -> [EmailMessage] {
        messages.suffix(Limits.threadMessages).map {
            EmailMessage(from: $0.from, date: $0.date,
                         body: truncate(stripSignature(stripQuotedHistory($0.body)), max: Limits.threadChars))
        }
    }

    /// Inbox summary: ≤ 15 rows; subject + sender + 160-char snippet.
    public static func inboxSummary(_ items: [InboxItem]) -> [InboxItem] {
        items.prefix(Limits.inboxItems).map {
            InboxItem(from: $0.from, subject: truncate($0.subject, max: 200), snippet: truncate($0.snippet, max: Limits.inboxSnippet))
        }
    }

    /// File excerpt: ≤ 8,000 chars chosen around the query (whole file when small).
    public static func fileExcerpt(_ text: String, query: String?, maxChars: Int = Limits.fileChars) -> String {
        guard text.count > maxChars else { return text }
        guard let q = query?.trimmingCharacters(in: .whitespaces), !q.isEmpty,
              let hit = text.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) else {
            return truncate(text, max: maxChars)
        }
        let center = text.distance(from: text.startIndex, to: hit.lowerBound)
        var startOffset = max(0, center - maxChars / 3)
        startOffset = min(startOffset, text.count - (maxChars - 2))
        let start = text.index(text.startIndex, offsetBy: startOffset)
        let end = text.index(start, offsetBy: maxChars - 2, limitedBy: text.endIndex) ?? text.endIndex
        return (startOffset > 0 ? "…" : "") + String(text[start..<end]) + (end < text.endIndex ? "…" : "")
    }

    /// Screen / page text: focused window or main article only, ≤ 6,000 chars.
    public static func screenText(_ text: String) -> String {
        truncate(text, max: Limits.screenChars)
    }

    /// Memory recall: ≤ 10 items and ≤ 1,200 tokens total (≈ 4 characters per token).
    public static func memoryRecall(_ items: [String]) -> [String] {
        var budget = Limits.memoryTokens * 4
        var out: [String] = []
        for item in items.prefix(Limits.memoryItems) {
            guard budget > 0 else { break }
            let t = truncate(item, max: min(item.count, budget))
            budget -= t.count
            out.append(t)
        }
        return out
    }

    /// Rough token estimate (≈ 4 chars per token).
    public static func estimatedTokens(_ s: String) -> Int { (s.count + 3) / 4 }

    /// Removes quoted history ("On … wrote:", lines starting with ">", forwarded/original-message markers).
    public static func stripQuotedHistory(_ body: String) -> String {
        var kept: [Substring] = []
        for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix(">") { continue }
            let lower = t.lowercased()
            if (lower.hasPrefix("on ") && lower.hasSuffix("wrote:")) || lower.hasPrefix("-----original message")
                || lower.hasPrefix("---------- forwarded message") || lower.hasPrefix("from:") && kept.count > 2 {
                break
            }
            kept.append(line)
        }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Removes a trailing signature ("-- ", "Regards,", "Sent from my iPhone", …).
    public static func stripSignature(_ body: String) -> String {
        let lines = body.split(separator: "\n", omittingEmptySubsequences: false)
        let markers = ["-- ", "--", "regards", "best regards", "warm regards", "thanks & regards", "thanks and regards",
                       "best,", "cheers,", "sent from my iphone", "sent from my android", "get outlook for"]
        for (i, line) in lines.enumerated() where i > 0 {
            let t = line.trimmingCharacters(in: .whitespaces).lowercased()
            if markers.contains(where: { t == $0 || (t.hasPrefix($0) && t.count <= $0.count + 2) }) {
                return lines[..<i].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return body
    }
}
