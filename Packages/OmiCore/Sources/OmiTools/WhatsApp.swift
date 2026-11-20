import AppKit
import ApplicationServices
import Foundation
import OmiAX
import OmiBridge

/// WhatsApp for Mac (Catalyst, `net.whatsapp.WhatsApp`) driver — implementation.md Step 20.
/// Finds elements by role + accessible names (never screen positions). Pure parsing lives in `WhatsAppUI`
/// so it can be tested on fake trees; the live driver adds focus handling, waits and fallbacks.
public enum WhatsAppUI {
    public struct ChatRow: Sendable, Equatable {
        public var name: String
        public var preview: String
        public var time: String?
        public var unread: Int
        public init(name: String, preview: String, time: String? = nil, unread: Int = 0) {
            self.name = name
            self.preview = preview
            self.time = time
            self.unread = unread
        }
    }
    public struct Message: Sendable, Equatable {
        public var fromMe: Bool
        public var sender: String?
        public var text: String
        public var time: String?
        public init(fromMe: Bool, sender: String? = nil, text: String, time: String? = nil) {
            self.fromMe = fromMe
            self.sender = sender
            self.text = text
            self.time = time
        }
    }

    // Name patterns (English UI; extend in whatsapp-selectors.json if WhatsApp changes).
    public static let searchWords = ["search", "ask meta ai or search"]
    public static let composeWords = ["type a message", "message", "compose"]
    public static let sendWords = ["send"]
    public static let voiceCallWords = ["voice call", "audio call"]
    public static let videoCallWords = ["video call"]
    nonisolated(unsafe) static let timeRegex = try? NSRegularExpression(pattern: #"^(\d{1,2}:\d{2}(\s?[ap]m)?|yesterday|today|monday|tuesday|wednesday|thursday|friday|saturday|sunday|\d{1,2}/\d{1,2}/\d{2,4})$"#, options: [.caseInsensitive])

    public static func searchField(in root: any UITreeNode) -> (any UITreeNode)? {
        root.first { n in
            (n.role == "AXTextField" || n.role == "AXSearchField") && (n.subrole == "AXSearchField" || n.mentions(searchWords))
        }
    }

    public static func composeField(in root: any UITreeNode) -> (any UITreeNode)? {
        root.all { n in (n.role == "AXTextArea" || n.role == "AXTextField") && n.mentions(composeWords) && !n.mentions(searchWords) }.last
    }

    public static func button(_ words: [String], in root: any UITreeNode) -> (any UITreeNode)? {
        root.first { $0.role == "AXButton" && $0.mentions(words) }
    }

    /// Chat list rows: cells (or rows) whose texts look like name / preview / time / badge.
    public static func chatRows(in root: any UITreeNode) -> [ChatRow] {
        let containers = root.all { $0.role == "AXTable" || $0.role == "AXOutline" || $0.role == "AXList" || $0.role == "AXCollectionView" }
        guard let list = containers.max(by: { $0.nodeChildren.count < $1.nodeChildren.count }) else { return [] }
        return list.nodeChildren.compactMap { row in parseRow(row.texts()) }
    }

    static func parseRow(_ texts: [String]) -> ChatRow? {
        var parts = texts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return nil }
        var unread = 0
        if let i = parts.firstIndex(where: { $0.range(of: #"^\d{1,3}\s*(unread( message[s]?)?)?$"#, options: [.regularExpression, .caseInsensitive]) != nil }) {
            unread = Int(parts[i].filter(\.isNumber)) ?? 1
            parts.remove(at: i)
        } else if let i = parts.firstIndex(where: { $0.lowercased().contains("unread") }) {
            unread = Int(parts[i].filter(\.isNumber)) ?? 1
            parts.remove(at: i)
        }
        var time: String?
        if let i = parts.firstIndex(where: { isTime($0) }) { time = parts.remove(at: i) }
        guard let name = parts.first else { return nil }
        return ChatRow(name: name, preview: parts.dropFirst().first ?? "", time: time, unread: unread)
    }

    static func isTime(_ s: String) -> Bool {
        guard let r = timeRegex else { return false }
        return r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Message bubbles in the open conversation (best effort: cells after the header, last `limit`).
    public static func messages(in root: any UITreeNode, limit: Int = 15) -> [Message] {
        let containers = root.all { $0.role == "AXTable" || $0.role == "AXList" || $0.role == "AXCollectionView" || $0.role == "AXScrollArea" }
        // The conversation is usually the right-most / last big list.
        guard let list = containers.last else { return [] }
        let cells = list.nodeChildren.suffix(limit * 2)
        var out: [Message] = []
        for c in cells {
            let t = c.texts()
            guard let text = t.first(where: { !isTime($0) && !$0.lowercased().hasPrefix("read") && !$0.lowercased().hasPrefix("delivered") }) else { continue }
            let joined = t.joined(separator: " ").lowercased()
            let fromMe = joined.contains("you:") || joined.contains("sent") || joined.contains("delivered") || joined.contains("read")
            out.append(Message(fromMe: fromMe, sender: nil, text: text, time: t.first(where: isTime)))
        }
        return Array(out.suffix(limit))
    }

    /// Does the open conversation header show this chat name?
    public static func headerShows(_ name: String, in root: any UITreeNode) -> Bool {
        root.first { ($0.role == "AXStaticText" || $0.role == "AXHeading" || $0.role == "AXButton") && (($0.value ?? $0.title ?? "") == name) } != nil
    }
}

// MARK: - Live driver

@MainActor
public final class WhatsAppDriver {
    public static let bundleID = "net.whatsapp.WhatsApp"
    public init() {}

    public var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty }

    func root() -> AXNode? { AXNode.app(bundleID: Self.bundleID) }

    /// Opens WhatsApp in the background if needed and returns its AX root.
    func ensureApp() async throws -> AXNode {
        guard AXIsProcessTrusted() else { throw ToolError.permission("Accessibility") }
        if !isRunning, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            try await Task.sleep(for: .seconds(2))
        }
        guard let r = root() else { throw ToolError.notFound("WhatsApp isn't installed.") }
        return r
    }

    /// Runs `body` with WhatsApp frontmost, then gives focus back to the app the owner was using.
    func withWhatsAppFront<T>(_ body: () async throws -> T) async throws -> T {
        let previous = NSWorkspace.shared.frontmostApplication
        let wa = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first
        wa?.activate()
        try await Task.sleep(for: .milliseconds(250))
        defer { if previous?.bundleIdentifier != Self.bundleID { previous?.activate() } }
        return try await body()
    }

    public func chats() async throws -> [WhatsAppUI.ChatRow] { WhatsAppUI.chatRows(in: try await ensureApp()) }

    public func unread() async throws -> [WhatsAppUI.ChatRow] { try await chats().filter { $0.unread > 0 } }

    /// Opens the chat whose display name is exactly `name` (already resolved by the resolver).
    public func openChat(_ name: String) async throws {
        let app = try await ensureApp()
        try await withWhatsAppFront {
            if let search = WhatsAppUI.searchField(in: app) as? AXNode {
                search.focus()
                search.setValue(name)
            } else {
                Keyboard.press(key: 3, flags: .maskCommand)        // ⌘F
                try await Task.sleep(for: .milliseconds(200))
                Keyboard.type(name)
            }
            try await Task.sleep(for: .milliseconds(600))
            // Press the matching row if visible, else Return selects the top result.
            if let row = app.find(where: { ($0.value == name || $0.title == name || $0.desc?.hasPrefix(name) == true) && $0.role != "AXTextField" }),
               row.press() || row.focus() {
            } else {
                Keyboard.press(key: 36)                                  // Return
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        guard WhatsAppUI.headerShows(name, in: app) || WhatsAppUI.composeField(in: app) != nil else {
            throw ToolError.notFound("Couldn't open the chat with \(name).")
        }
    }

    public func readMessages(_ name: String, limit: Int = 15) async throws -> [WhatsAppUI.Message] {
        try await openChat(name)
        guard let app = root() else { return [] }
        return WhatsAppUI.messages(in: app, limit: limit)
    }

    /// Sends text to an open chat (caller must have confirmed). Verifies a new bubble with the text appears.
    public func send(_ text: String, to name: String) async throws -> ToolResult {
        try await openChat(name)
        guard let app = root() else { return .fail("WhatsApp closed.") }
        let before = WhatsAppUI.messages(in: app, limit: 5).map(\.text)
        try await withWhatsAppFront {
            if let compose = WhatsAppUI.composeField(in: app) as? AXNode {
                compose.focus()
                if !compose.setValue(text) { Keyboard.paste(text) }
            } else {
                Keyboard.paste(text)
            }
            try await Task.sleep(for: .milliseconds(150))
            if let send = WhatsAppUI.button(WhatsAppUI.sendWords, in: app) as? AXNode, send.press() {} else { Keyboard.press(key: 36) }
        }
        for _ in 0..<15 {
            try await Task.sleep(for: .milliseconds(200))
            let after = WhatsAppUI.messages(in: app, limit: 5).map(\.text)
            if after != before, after.contains(where: { $0.contains(text.prefix(20)) }) { return .ok("Sent to \(name).") }
        }
        return .ok("I pressed send to \(name), but couldn't confirm it went through. Check WhatsApp.", verified: false)
    }

    public func call(_ name: String, video: Bool) async throws -> ToolResult {
        try await openChat(name)
        guard let app = root() else { return .fail("WhatsApp closed.") }
        guard let b = WhatsAppUI.button(video ? WhatsAppUI.videoCallWords : WhatsAppUI.voiceCallWords, in: app) as? AXNode else {
            return .fail("I couldn't find the call button in WhatsApp.")
        }
        return try await withWhatsAppFront { b.press() ? .ok(video ? "Video calling \(name)." : "Calling \(name).", verified: false) : .fail("Couldn't start the call.") }
    }

    /// Opens a chat with a phone number via the URL scheme, with text prefilled (send still needs confirmation).
    public func openNumber(_ e164Digits: String, text: String) -> Bool {
        guard let t = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "whatsapp://send?phone=\(e164Digits.filter(\.isNumber))&text=\(t)") else { return false }
        return NSWorkspace.shared.open(url)
    }
}

/// Synthetic keyboard helpers (needs Accessibility).
enum Keyboard {
    static func press(key: UInt16, flags: CGEventFlags = []) {
        let src = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down)
            e?.flags = flags
            e?.post(tap: .cghidEventTap)
        }
    }
    static func type(_ s: String) {
        let u = Array(s.utf16)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
            e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
            e?.post(tap: .cghidEventTap)
        }
    }
    @MainActor static func paste(_ s: String) {
        let pb = NSPasteboard.general
        let old = pb.string(forType: .string)
        pb.clearContents()
        pb.setString(s, forType: .string)
        press(key: 9, flags: .maskCommand)              // ⌘V
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            pb.clearContents()
            if let old { pb.setString(old, forType: .string) }
        }
    }
}
