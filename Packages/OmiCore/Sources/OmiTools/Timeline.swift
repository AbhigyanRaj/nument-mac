import AppKit
import Foundation
import GRDB
import OmiFoundation
import OmiPrivacy
import OmiStore

// Activity timeline + clipboard history (implementation.md Step 24). Local only, no screenshots.

public struct TimelineStore: Sendable {
    private let writer: any DatabaseWriter
    private let clock: any OmiClock
    public init(_ db: OmiDatabase, clock: any OmiClock = SystemClock()) { writer = db.writer; self.clock = clock }

    public struct Entry: Sendable, Equatable {
        public enum Kind: String, Sendable { case app, window, page, file }
        public var kind: Kind
        public var app: String?
        public var title: String?
        public var url: String?
        public var path: String?
        public var profile: String?
        public var startedAt: Date
        public var endedAt: Date?
        public init(kind: Kind, app: String? = nil, title: String? = nil, url: String? = nil, path: String? = nil,
                    profile: String? = nil, startedAt: Date, endedAt: Date? = nil) {
            self.kind = kind; self.app = app; self.title = title; self.url = url; self.path = path
            self.profile = profile; self.startedAt = startedAt; self.endedAt = endedAt
        }
    }

    public func insert(_ entries: [Entry]) async throws {
        guard !entries.isEmpty else { return }
        try await writer.write { db in
            for e in entries {
                try db.execute(sql: "INSERT INTO activity (kind, app, title, url, path, profile, started_at, ended_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                               arguments: [e.kind.rawValue, e.app, e.title, e.url, e.path, e.profile,
                                           e.startedAt.epochMilliseconds, e.endedAt?.epochMilliseconds])
            }
        }
    }

    public func query(text: String?, from: Date? = nil, to: Date? = nil, kind: Entry.Kind? = nil, limit: Int = 10) async throws -> [Entry] {
        let q = text.map(Self.fts) ?? ""
        return try await writer.read { db in
            let sql = q.isEmpty
                ? "SELECT * FROM activity WHERE (? IS NULL OR started_at >= ?) AND (? IS NULL OR started_at <= ?) AND (? IS NULL OR kind = ?) ORDER BY started_at DESC LIMIT ?"
                : "SELECT activity.* FROM activity_fts JOIN activity ON activity.id = activity_fts.rowid WHERE activity_fts MATCH ? AND (? IS NULL OR started_at >= ?) AND (? IS NULL OR started_at <= ?) AND (? IS NULL OR kind = ?) ORDER BY bm25(activity_fts), started_at DESC LIMIT ?"
            var args: [(any DatabaseValueConvertible)?] = []
            if !q.isEmpty { args.append(q) }
            args += [from?.epochMilliseconds, from?.epochMilliseconds, to?.epochMilliseconds, to?.epochMilliseconds,
                     kind?.rawValue, kind?.rawValue, limit]
            return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)).map { r in
                Entry(kind: Entry.Kind(rawValue: r["kind"]) ?? .app, app: r["app"], title: r["title"], url: r["url"], path: r["path"],
                      profile: r["profile"], startedAt: Date(timeIntervalSince1970: Double(r["started_at"] as Int64) / 1000),
                      endedAt: (r["ended_at"] as Int64?).map { Date(timeIntervalSince1970: Double($0) / 1000) })
            }
        }
    }

    // MARK: clipboard

    public struct Clip: Sendable, Equatable {
        public var text: String?
        public var url: String?
        public var sourceApp: String?
        public var copiedAt: Date
    }

    public func insertClip(_ c: Clip) async throws {
        try await writer.write { db in
            try db.execute(sql: "INSERT INTO clipboard_item (kind, text, url, source_app, copied_at) VALUES (?, ?, ?, ?, ?)",
                           arguments: [c.url != nil ? "url" : "text", c.text, c.url, c.sourceApp, c.copiedAt.epochMilliseconds])
        }
    }

    public func searchClips(_ text: String?, from: Date? = nil, limit: Int = 10) async throws -> [Clip] {
        let q = text.map(Self.fts) ?? ""
        return try await writer.read { db in
            let sql = q.isEmpty
                ? "SELECT * FROM clipboard_item WHERE (? IS NULL OR copied_at >= ?) ORDER BY copied_at DESC LIMIT ?"
                : "SELECT clipboard_item.* FROM clipboard_fts JOIN clipboard_item ON clipboard_item.id = clipboard_fts.rowid WHERE clipboard_fts MATCH ? AND (? IS NULL OR copied_at >= ?) ORDER BY copied_at DESC LIMIT ?"
            var args: [(any DatabaseValueConvertible)?] = []
            if !q.isEmpty { args.append(q) }
            args += [from?.epochMilliseconds, from?.epochMilliseconds, limit]
            return try Row.fetchAll(db, sql: sql, arguments: StatementArguments(args)).map { r in
                Clip(text: r["text"], url: r["url"], sourceApp: r["source_app"],
                     copiedAt: Date(timeIntervalSince1970: Double(r["copied_at"] as Int64) / 1000))
            }
        }
    }

    static func fts(_ text: String) -> String {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 2 }.prefix(10).map { "\"\($0)\"*" }.joined(separator: " OR ")
    }
}

/// Decides whether something may be recorded at all (Step 24.1 exclusions + secrets).
public struct TimelinePolicy: Sendable {
    public var excludedApps: Set<String> = ["com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop",
                                            "com.apple.keychainaccess", "com.voicely.omi", "com.nument.app"]
    public var excludedDomains: [String] = ["bank", "netbanking", "paytm", "phonepe", "razorpay.com/pay", "upi", "health",
                                            "accounts.google.com", "login", "signin", "password"]
    public init() {}

    public func allowsApp(_ bundleID: String?) -> Bool { !(bundleID.map(excludedApps.contains) ?? false) }
    public func allowsURL(_ url: String) -> Bool {
        let l = url.lowercased()
        return l.hasPrefix("http") && !excludedDomains.contains { l.contains($0) }
    }
    public func allowsClip(text: String, types: [String], sourceApp: String?) -> Bool {
        let blockedTypes = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"]
        if types.contains(where: blockedTypes.contains) { return false }
        if !allowsApp(sourceApp) { return false }
        if text.isEmpty || text.count > 10_000 { return false }
        return !SecretScanner.containsSecret(text)
    }
}

/// Watches app switches, window titles, files and the clipboard; batches writes every 30 s.
@MainActor
public final class ActivityRecorder {
    private let store: TimelineStore
    private let policy: TimelinePolicy
    private var pending: [TimelineStore.Entry] = []
    private var currentApp: (bundle: String?, name: String?, since: Date)?
    private var lastTitle: String?
    private var lastChange = NSPasteboard.general.changeCount
    private var timers: [Timer] = []
    private var observer: NSObjectProtocol?
    public var clipboardEnabled = true
    public var timelineEnabled = true

    public init(store: TimelineStore, policy: TimelinePolicy = TimelinePolicy()) { self.store = store; self.policy = policy }

    public func start() {
        observer = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundle = app?.bundleIdentifier, name = app?.localizedName
            MainActor.assumeIsolated { self?.appActivated(bundle: bundle, name: name) }
        }
        timers.append(Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.pollClipboard() } })
        timers.append(Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.pollWindowTitle() } })
        timers.append(Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.flush() } })
    }

    public func stop() {
        timers.forEach { $0.invalidate() }
        timers = []
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        flush()
    }

    /// Called by the Chrome bridge for tab.activated/updated events.
    public func pageVisited(title: String?, url: String, profile: String?) {
        guard timelineEnabled, policy.allowsURL(url) else { return }
        pending.append(.init(kind: .page, app: "com.google.Chrome", title: title.map { String($0.prefix(120)) }, url: url,
                             profile: profile, startedAt: Date()))
    }

    func appActivated(bundle: String?, name: String?) {
        guard timelineEnabled else { return }
        let now = Date()
        if let cur = currentApp, policy.allowsApp(cur.bundle) {
            pending.append(.init(kind: .app, app: cur.name ?? cur.bundle, startedAt: cur.since, endedAt: now))
        }
        currentApp = (bundle, name, now)
        lastTitle = nil
        pollWindowTitle()
    }

    func pollWindowTitle() {
        guard timelineEnabled, let app = NSWorkspace.shared.frontmostApplication, policy.allowsApp(app.bundleIdentifier), AXIsProcessTrusted() else { return }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        var win: CFTypeRef?
        guard AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &win) == .success, let w = win else { return }
        var t: CFTypeRef?
        AXUIElementCopyAttributeValue(unsafeDowncast(w, to: AXUIElement.self), kAXTitleAttribute as CFString, &t)
        guard let title = (t as? String).map({ String($0.prefix(120)) }), !title.isEmpty, title != lastTitle else { return }
        lastTitle = title
        pending.append(.init(kind: .window, app: app.localizedName, title: title, startedAt: Date()))
    }

    func pollClipboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChange else { return }
        lastChange = pb.changeCount
        guard clipboardEnabled, let text = pb.string(forType: .string) else { return }
        let types = pb.types?.map(\.rawValue) ?? []
        let source = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard policy.allowsClip(text: text, types: types, sourceApp: source) else { return }
        let isURL = text.hasPrefix("http") && !text.contains(" ")
        let clip = TimelineStore.Clip(text: isURL ? nil : text, url: isURL ? text : nil,
                                      sourceApp: NSWorkspace.shared.frontmostApplication?.localizedName, copiedAt: Date())
        Task { [store] in try? await store.insertClip(clip) }
    }

    public func flush() {
        guard !pending.isEmpty else { return }
        let batch = pending
        pending = []
        Task { [store] in try? await store.insert(batch) }
    }
}
