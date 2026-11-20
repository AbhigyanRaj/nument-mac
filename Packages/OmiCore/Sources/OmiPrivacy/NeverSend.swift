import Foundation

/// Something the owner never wants sent to an AI provider (Settings → Privacy → "Never send to AI", Step 12.5).
public enum NeverSendItem: Sendable, Hashable, Codable {
    /// A WhatsApp chat, by display name.
    case chat(String)
    /// A contact, by entity ID.
    case contact(String)
    case gmailLabel(String)
    /// A sender address or domain ("@bank.com").
    case gmailSender(String)
    /// A folder path; everything inside is blocked.
    case folder(String)
}

/// The never-send list. Persistence (Settings) comes later; OmiTools checks every tool output against it.
public protocol NeverSendList: Sendable {
    func isBlocked(_ item: NeverSendItem) -> Bool
}

public extension NeverSendList {
    /// True when any of the items is blocked.
    func isBlocked(any items: [NeverSendItem]) -> Bool { items.contains { isBlocked($0) } }
}

/// In-memory never-send list with forgiving matching (chat names ignore case/emoji; folders match by prefix).
public struct InMemoryNeverSendList: NeverSendList {
    public var items: Set<NeverSendItem>

    public init(_ items: Set<NeverSendItem> = []) { self.items = items }

    public func isBlocked(_ item: NeverSendItem) -> Bool {
        if items.contains(item) { return true }
        for blocked in items {
            switch (blocked, item) {
            case (.chat(let a), .chat(let b)):
                if PrivacyText.nameKey(a) == PrivacyText.nameKey(b) { return true }
            case (.gmailLabel(let a), .gmailLabel(let b)):
                if a.caseInsensitiveCompare(b) == .orderedSame { return true }
            case (.gmailSender(let a), .gmailSender(let b)):
                let a = a.lowercased(), b = b.lowercased()
                if a == b || (a.hasPrefix("@") && b.hasSuffix(a)) { return true }
            case (.folder(let a), .folder(let b)):
                let a = Self.standardize(a), b = Self.standardize(b)
                if b == a || b.hasPrefix(a.hasSuffix("/") ? a : a + "/") { return true }
            default:
                continue
            }
        }
        return false
    }

    static func standardize(_ path: String) -> String {
        (path as NSString).expandingTildeInPath.precomposedStringWithCanonicalMapping
    }
}

public enum NeverSend {
    /// What the model sees instead of blocked content.
    public static let placeholder = "[hidden by your privacy settings]"

    /// Spoken/display line when Omi can't read something (Appendix K: say what to do next).
    public static func ownerLine(app: String) -> String {
        "That's on your never-send list, so I can't read it. I can open \(app) for you."
    }

    /// Returns the placeholder when the source is blocked, otherwise the content unchanged.
    public static func filter(_ content: String, source: [NeverSendItem], list: any NeverSendList) -> String {
        list.isBlocked(any: source) ? placeholder : content
    }
}
