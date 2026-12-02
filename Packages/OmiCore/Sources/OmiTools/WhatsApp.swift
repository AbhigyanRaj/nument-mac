import AppKit
import ApplicationServices
import Foundation
import OmiAX
import OmiBridge
import OmiFoundation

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

    /// One read of the chat list, with where it came from. Only a positive read exists: failures throw.
    public struct ChatListRead: Sendable, Equatable {
        public enum Source: String, Sendable { case accessibility, vision }
        public var rows: [ChatRow]
        public var source: Source
        /// The number on the sidebar "Chats" button (unread chats) when it was readable; 0 = shown without a number.
        public var unreadBadge: Int?
        public init(rows: [ChatRow], source: Source = .accessibility, unreadBadge: Int? = nil) {
            self.rows = rows
            self.source = source
            self.unreadBadge = unreadBadge
        }
        public var unread: [ChatRow] { rows.filter { $0.unread > 0 } }
    }

    /// What Omi says when the list can't be read (never "no unread").
    public static let unreadableMessage = "I couldn't read WhatsApp's chat list. Open WhatsApp on this screen and try again."

    // Name patterns (English UI; extend in whatsapp-selectors.json if WhatsApp changes).
    public static let searchWords = ["search", "ask meta ai or search"]
    public static let composeWords = ["type a message", "message", "compose"]
    public static let sendWords = ["send"]
    public static let voiceCallWords = ["voice call", "audio call"]
    public static let videoCallWords = ["video call"]
    nonisolated(unsafe) static let timeRegex = try? NSRegularExpression(pattern: #"^(\d{1,2}:\d{2}(\s?[ap]m)?|yesterday|today|monday|tuesday|wednesday|thursday|friday|saturday|sunday|\d{1,2}/\d{1,2}/\d{2,4})$"#, options: [.caseInsensitive])

    public static func searchField(in root: any UITreeNode) -> (any UITreeNode)? {
        root.first { n in
            ((n.role == "AXTextField" || n.role == "AXSearchField") && (n.subrole == "AXSearchField" || n.mentions(searchWords)))
                || n.identifier == "TokenizedSearchBar_TextView" || (n.subrole == "AXSearchField" && n.role != "AXButton")
        }
    }

    public static func composeField(in root: any UITreeNode) -> (any UITreeNode)? {
        root.all { n in (n.role == "AXTextArea" || n.role == "AXTextField") && n.mentions(composeWords) && !n.mentions(searchWords) }.last
    }

    public static func button(_ words: [String], in root: any UITreeNode) -> (any UITreeNode)? {
        root.first { $0.role == "AXButton" && $0.mentions(words) }
    }

    // MARK: Catalyst (WhatsApp for Mac 2.24+). The chat list is an AXGroup "ChatListView_TableView" whose children are
    // one AXButton per visible chat: desc = chat name (", Marked as unread" or ", 3 unread messages" appended when
    // unread), value = "Message from X, preview, 11:46 am, Received in Y, pinned". Unread rows also offer the custom
    // action "Read" (read rows offer "Unread"). Strings carry U+200E marks, so everything goes through `clean`.

    static let bidiMarks: Set<Unicode.Scalar> = ["\u{200E}", "\u{200F}", "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
                                                 "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}"]

    /// Removes bidi control marks and trims.
    public static func clean(_ s: String?) -> String {
        guard let s else { return "" }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: s.unicodeScalars.filter { !bidiMarks.contains($0) })
        return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Custom action names ("Name:Read\nTarget:0x0…" → "Read").
    static func customActions(_ node: any UITreeNode) -> [String] {
        node.nodeActions.compactMap { a in
            guard a.hasPrefix("Name:") else { return nil }
            return clean(String(a.dropFirst(5).prefix { $0 != "\n" }))
        }
    }

    /// The Catalyst chat list, or nil when it isn't in the tree (window closed, on another Space, not vended yet).
    public static func catalystChatList(in root: any UITreeNode) -> ChatListRead? {
        guard let table = root.first(where: { $0.identifier == "ChatListView_TableView" }) else { return nil }
        let rows = table.nodeChildren.compactMap(catalystRow)
        guard !rows.isEmpty else { return nil }
        return ChatListRead(rows: rows, source: .accessibility, unreadBadge: chatsBadge(in: root))
    }

    /// Unread chats on the sidebar "Chats" button ("Chats" → 0, "Chats, 3" → 3); nil when the button isn't there.
    public static func chatsBadge(in root: any UITreeNode) -> Int? {
        guard let b = root.first(where: { $0.identifier == "SidebarButton_Chats" }) else { return nil }
        let digits = clean(b.desc ?? b.title).filter(\.isNumber)
        return digits.isEmpty ? 0 : Int(digits.prefix(5))
    }

    static func catalystRow(_ node: any UITreeNode) -> ChatRow? {
        guard node.identifier != "ChatListView_archiveCell" else { return nil }
        var name = clean(node.desc ?? node.title)
        let value = clean(node.value)
        guard !name.isEmpty, !value.isEmpty else { return nil }
        var unread = 0
        if let r = name.range(of: #",\s*[^,]*\bunread\b[^,]*$"#, options: [.regularExpression, .caseInsensitive]) {
            unread = Int(String(name[r]).filter(\.isNumber).prefix(4)) ?? 1
            name = clean(String(name[..<r.lowerBound]))
        }
        let actions = customActions(node)
        if unread == 0, actions.contains("Read"), !actions.contains("Unread") { unread = 1 }
        guard !name.isEmpty else { return nil }
        let p = parseSummary(value)
        return ChatRow(name: name, preview: p.text, time: p.time, unread: max(0, unread))
    }

    /// Splits WhatsApp's spoken summary ("Message from Rahul, see you, 11:46 am, Received in Flatmates, pinned").
    static func parseSummary(_ s: String) -> (fromMe: Bool, sender: String?, text: String, time: String?) {
        let fields = clean(s).components(separatedBy: ", ").map { clean($0) }.filter { !$0.isEmpty }
        guard let head = fields.first else { return (false, nil, "", nil) }
        let timeIndex = fields.indices.dropFirst().first { isTime(fields[$0]) }
        let body = Array(fields[1..<(timeIndex ?? min(fields.count, 2))])
        let lower = head.lowercased()
        let fromMe = lower.hasPrefix("your ")
        var sender: String?
        if !fromMe, let r = head.range(of: " from ", options: .caseInsensitive) { sender = String(head[r.upperBound...]) }
        let text: String
        if lower == "your message" || lower.hasPrefix("message from ") {
            text = body.joined(separator: ", ")
        } else {
            text = ([head] + body).joined(separator: ", ")
        }
        return (fromMe, sender, text, timeIndex.map { fields[$0] })
    }

    /// Messages in the open Catalyst conversation ("ChatMessagesTableView" > "WAMessageBubbleTableViewCell"), or nil.
    public static func catalystMessages(in root: any UITreeNode, limit: Int = 15) -> [Message]? {
        guard let table = root.first(where: { $0.identifier == "ChatMessagesTableView" }) else { return nil }
        let cells = table.all { $0.identifier == "WAMessageBubbleTableViewCell" }
        let out = cells.compactMap { c -> Message? in
            let p = parseSummary(clean(c.desc ?? c.value ?? c.title))
            guard !p.text.isEmpty else { return nil }
            return Message(fromMe: p.fromMe, sender: p.sender, text: p.text, time: p.time)
        }
        return Array(out.suffix(limit))
    }

    /// The Catalyst conversation header ("NavigationBar_HeaderViewButton", desc = chat name).
    static func catalystHeader(in root: any UITreeNode) -> String? {
        root.first { $0.identifier == "NavigationBar_HeaderViewButton" }.map { clean($0.desc ?? $0.title) }
    }

    /// The dismiss button of a blocking "Update WhatsApp" sheet, if one is showing.
    public static func updateSheetDismiss(in root: any UITreeNode) -> (any UITreeNode)? {
        guard let sheet = root.first(where: { $0.role == "AXSheet" }) else { return nil }
        guard sheet.texts().contains(where: { clean($0).lowercased().contains("update") }) else { return nil }
        return sheet.first { $0.role == "AXButton" && ["dismiss", "not now", "later"].contains(clean($0.desc ?? $0.title).lowercased()) }
    }

    /// Any sheet (dialog) over the window.
    public static func hasSheet(_ root: any UITreeNode) -> Bool { root.first { $0.role == "AXSheet" } != nil }

    /// Best read of the chat list: the Catalyst structure first, the generic table heuristic as a fallback. nil = not read.
    public static func chatList(in root: any UITreeNode) -> ChatListRead? {
        if let c = catalystChatList(in: root) { return c }
        let legacy = chatRows(in: root)
        return legacy.isEmpty ? nil : ChatListRead(rows: legacy, source: .accessibility)
    }

    /// Parses the vision model's answer (untrusted): {"readable": true, "chats_badge": 2, "chats": [{"name", "unread",
    /// "preview", "time"}]}. nil unless it says the list was readable and names at least one chat.
    public static func parseVisionList(_ text: String) -> ChatListRead? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end,
              let obj = try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any],
              obj["readable"] as? Bool == true, let chats = obj["chats"] as? [[String: Any]] else { return nil }
        func str(_ v: Any?, _ max: Int) -> String {
            String(clean(v as? String).replacingOccurrences(of: "\n", with: " ").prefix(max))
        }
        func int(_ v: Any?) -> Int? { (v as? Int) ?? (v as? String).flatMap { Int($0) } }
        let rows = chats.prefix(40).compactMap { c -> ChatRow? in
            let name = str(c["name"], 80)
            guard !name.isEmpty else { return nil }
            let time = str(c["time"], 20)
            return ChatRow(name: name, preview: str(c["preview"], 200), time: time.isEmpty ? nil : time,
                           unread: min(max(int(c["unread"]) ?? 0, 0), 999))
        }
        guard !rows.isEmpty else { return nil }
        return ChatListRead(rows: rows, source: .vision, unreadBadge: int(obj["chats_badge"]).map { min(max($0, 0), 9_999) })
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
        if let m = catalystMessages(in: root, limit: limit) { return m }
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
        let want = clean(name).lowercased()
        guard !want.isEmpty else { return false }
        if let header = catalystHeader(in: root) { return header.lowercased() == want }
        return root.first { n in
            (n.role == "AXStaticText" || n.role == "AXHeading" || n.role == "AXButton") && clean(n.value ?? n.title).lowercased() == want
        } != nil
    }
}

// MARK: - Live driver

/// Reads WhatsApp's window from a picture when Accessibility can't (the app injects it; it runs while WhatsApp is in
/// front and needs Screen Recording). Returns nil when the picture didn't show a readable chat list.
public typealias WhatsAppVisionFallback = @Sendable (_ pid: pid_t) async throws -> WhatsAppUI.ChatListRead?

@MainActor
public final class WhatsAppDriver {
    public static let bundleID = "net.whatsapp.WhatsApp"
    /// Vision fallback for the chat list (nil = Accessibility only).
    public var vision: WhatsAppVisionFallback?
    public init(vision: WhatsAppVisionFallback? = nil) { self.vision = vision }

    var app: NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first }
    public var isRunning: Bool { app != nil }

    func root() -> AXNode? { AXNode.app(bundleID: Self.bundleID) }

    func windows(_ root: AXNode) -> [AXNode] { (root.attr(kAXWindowsAttribute) as [AXUIElement]?)?.map(AXNode.init) ?? [] }

    /// Catalyst vends its views lazily: until something reads AXChildrenInNavigationOrder down the window, the content
    /// group has no AXChildren at all (that is why the list looked empty). Cheap: ~80 elements.
    func vend(_ root: AXNode) {
        func touch(_ n: AXNode, _ depth: Int) {
            guard depth < 10 else { return }
            for c in (n.attr("AXChildrenInNavigationOrder") as [AXUIElement]?) ?? [] { touch(AXNode(c), depth + 1) }
        }
        for w in windows(root) { touch(w, 0) }
    }

    /// Launches WhatsApp if needed and returns its AX root.
    func ensureApp(activate: Bool) async throws -> AXNode {
        guard AXIsProcessTrusted() else { throw ToolError.permission("Accessibility") }
        if !isRunning {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) else {
                throw ToolError.notFound("WhatsApp isn't installed.")
            }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = activate
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            for _ in 0..<20 where !isRunning { try await Task.sleep(for: .milliseconds(150)) }
        }
        guard let r = root() else { throw ToolError.notFound("WhatsApp isn't open.") }
        return r
    }

    /// Asks WhatsApp to show its window (the Dock-click "reopen"), with AppleScript as a fallback.
    func reopen() async {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        }
        try? await Task.sleep(for: .milliseconds(400))
        if let r = root(), windows(r).isEmpty {
            _ = await AppleScriptRunner.shared.run("""
                tell application id "net.whatsapp.WhatsApp"
                    reopen
                    activate
                end tell
                """)
        }
    }

    /// Brings WhatsApp's window up on this screen (it may be closed or on another Space, where AX lists no window).
    func bringUp(until deadline: ContinuousClock.Instant) async throws -> AXNode {
        let root = try await ensureApp(activate: true)
        app?.activate()
        var reopened = false
        while windows(root).isEmpty {
            guard ContinuousClock.now < deadline else { throw ToolError.failed(WhatsAppUI.unreadableMessage) }
            if !reopened {
                reopened = true
                try? await Task.sleep(for: .milliseconds(250))
                if windows(root).isEmpty { await reopen() }
            } else {
                try await Task.sleep(for: .milliseconds(120))
            }
        }
        return root
    }

    /// Runs `body` with WhatsApp's window up (≤ 3 s to appear), then gives focus back to the app the owner was using.
    func withWhatsAppFront<T>(_ body: (AXNode, ContinuousClock.Instant) async throws -> T) async throws -> T {
        let previous = NSWorkspace.shared.frontmostApplication
        defer { if let previous, previous.bundleIdentifier != Self.bundleID { previous.activate() } }
        let deadline = ContinuousClock.now + .seconds(3)
        let root = try await bringUp(until: deadline)
        return try await body(root, deadline)
    }

    /// Polls for the chat list until `deadline` (at least ~0.5 s), dismissing WhatsApp's "Update" nag if it blocks it.
    func readList(_ root: AXNode, until deadline: ContinuousClock.Instant) async -> WhatsAppUI.ChatListRead? {
        let end = max(deadline, ContinuousClock.now + .milliseconds(500))
        var dismissed = false
        repeat {
            vend(root)
            for w in windows(root) {
                if let list = WhatsAppUI.chatList(in: w) { return list }
                if !dismissed, let b = WhatsAppUI.updateSheetDismiss(in: w) as? AXNode {
                    dismissed = b.press()
                    Log.tools.info("whatsapp: dismissed the update prompt")
                }
            }
            try? await Task.sleep(for: .milliseconds(150))
        } while ContinuousClock.now < end
        return nil
    }

    /// Reads the chat list. `front: true` (the owner asked) may bring WhatsApp forward and then gives focus back; it
    /// falls back to vision, and throws an honest error when nothing could be read. `front: false` (background polls)
    /// never changes focus and throws when the window isn't readable where it is. Never returns an unread guess.
    public func chatList(front: Bool) async throws -> WhatsAppUI.ChatListRead {
        if !front {
            guard AXIsProcessTrusted(), isRunning, let root = root(), !windows(root).isEmpty,
                  let list = await readList(root, until: ContinuousClock.now + .milliseconds(500)) else {
                throw ToolError.failed(WhatsAppUI.unreadableMessage)
            }
            return list
        }
        return try await withWhatsAppFront { root, deadline in
            if let list = await readList(root, until: deadline) { return list }
            if let vision, let pid = app?.processIdentifier {
                do {
                    if let list = try await vision(pid) { return list }
                } catch {
                    Log.tools.info("whatsapp: vision fallback failed: \(String(describing: error), privacy: .public)")
                }
            }
            if windows(root).contains(where: { WhatsAppUI.hasSheet($0) }) {
                throw ToolError.failed("WhatsApp is showing a dialog. Close it and try again.")
            }
            throw ToolError.failed(WhatsAppUI.unreadableMessage)
        }
    }

    public func chats() async throws -> [WhatsAppUI.ChatRow] { try await chatList(front: true).rows }

    public func unread() async throws -> [WhatsAppUI.ChatRow] { try await chatList(front: true).unread }

    /// Opens the chat whose display name is exactly `name` (already resolved by the resolver).
    public func openChat(_ name: String) async throws {
        try await withWhatsAppFront { root, _ in try await openChat(name, root: root) }
    }

    func window(_ root: AXNode) -> AXNode { windows(root).first ?? root }

    /// Opens `name` in the frontmost WhatsApp window and verifies the conversation header shows it (a compose box alone
    /// isn't proof: it is there for whichever chat is open).
    func openChat(_ name: String, root: AXNode) async throws {
        vend(root)
        if WhatsAppUI.headerShows(name, in: window(root)) { return }
        let want = WhatsAppUI.clean(name).lowercased()
        func matches(_ n: AXNode) -> Bool {
            guard n.role != "AXTextField", n.identifier != "TokenizedSearchBar_TextView" else { return false }
            if let row = WhatsAppUI.catalystRow(n), row.name.lowercased() == want { return true }
            return WhatsAppUI.clean(n.value).lowercased() == want || WhatsAppUI.clean(n.title).lowercased() == want
                || WhatsAppUI.clean(n.desc).lowercased() == want
        }
        if let table = window(root).find(where: { $0.identifier == "ChatListView_TableView" }),
           let row = table.children.first(where: matches), row.press() {
            // Visible in the list: pressed directly, nothing typed.
        } else {
            if let search = WhatsAppUI.searchField(in: window(root)) as? AXNode {
                search.focus()
                if !search.setValue(name) {
                    _ = search.press()
                    try await Task.sleep(for: .milliseconds(150))
                    Keyboard.type(name)
                }
            } else {
                Keyboard.press(key: 3, flags: .maskCommand)        // ⌘F
                try await Task.sleep(for: .milliseconds(200))
                Keyboard.type(name)
            }
            try await Task.sleep(for: .milliseconds(700))
            vend(root)
            if let row = window(root).find(where: matches), row.press() || row.focus() {
            } else {
                Keyboard.press(key: 36)                                  // Return
            }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(150))
            vend(root)
            if WhatsAppUI.headerShows(name, in: window(root)) { return }
        }
        throw ToolError.notFound("Couldn't open the chat with \(name).")
    }

    /// Latest messages in one chat (opening it marks them read). Empty = the conversation couldn't be read.
    public func readMessages(_ name: String, limit: Int = 15) async throws -> [WhatsAppUI.Message] {
        try await withWhatsAppFront { root, _ in
            try await openChat(name, root: root)
            for _ in 0..<10 {
                vend(root)
                if let m = WhatsAppUI.catalystMessages(in: window(root), limit: limit), !m.isEmpty { return m }
                try await Task.sleep(for: .milliseconds(150))
            }
            return WhatsAppUI.messages(in: window(root), limit: limit)
        }
    }

    func composeField(_ root: AXNode) -> AXNode? {
        window(root).find { $0.identifier == "ChatBar_ComposerTextView" } ?? (WhatsAppUI.composeField(in: window(root)) as? AXNode)
    }

    /// Sends text to a chat (caller must have confirmed). Verifies a new bubble with the text appears.
    public func send(_ text: String, to name: String) async throws -> ToolResult {
        try await withWhatsAppFront { root, _ in
            try await openChat(name, root: root)
            let before = WhatsAppUI.messages(in: window(root), limit: 5).map(\.text)
            if let compose = composeField(root) {
                compose.focus()
                if !compose.setValue(text) { Keyboard.paste(text) }
            } else {
                Keyboard.paste(text)
            }
            try await Task.sleep(for: .milliseconds(200))
            guard WhatsAppUI.headerShows(name, in: window(root)) else {
                return .fail("The open chat changed before sending, so I didn't send it.")
            }
            if let send = WhatsAppUI.button(WhatsAppUI.sendWords, in: window(root)) as? AXNode, send.press() {} else { Keyboard.press(key: 36) }
            for _ in 0..<15 {
                try await Task.sleep(for: .milliseconds(200))
                vend(root)
                let after = WhatsAppUI.messages(in: window(root), limit: 5).map(\.text)
                if after != before, after.contains(where: { $0.contains(text.prefix(20)) }) { return .ok("Sent to \(name).") }
            }
            return .ok("I pressed send to \(name), but couldn't confirm it went through. Check WhatsApp.", verified: false)
        }
    }

    public func call(_ name: String, video: Bool) async throws -> ToolResult {
        try await withWhatsAppFront { root, _ in
            try await openChat(name, root: root)
            guard let b = WhatsAppUI.button(video ? WhatsAppUI.videoCallWords : WhatsAppUI.voiceCallWords, in: window(root)) as? AXNode else {
                return .fail("I couldn't find the call button in WhatsApp.")
            }
            return b.press() ? .ok("Calling \(name). I can't confirm it connected.", verified: false) : .fail("Couldn't start the call.")
        }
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
            e?.setIntegerValueField(.eventSourceUserData, value: OmiEventTag.value)
            e?.post(tap: .cghidEventTap)
        }
    }
    static func type(_ s: String) {
        let u = Array(s.utf16)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
            e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u)
            e?.setIntegerValueField(.eventSourceUserData, value: OmiEventTag.value)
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
