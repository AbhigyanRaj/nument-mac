import Foundation

/// An app that can hold a call (Zoom, Teams, Meet in a browser…).
public struct MeetingApp: Sendable, Equatable, Hashable {
    /// Shown to the owner ("Zoom", "Google Meet").
    public var name: String
    /// Stored as the meeting's platform and used for "Always for Zoom".
    public var platform: String
    /// Audio processes to tap for the other side of the call.
    public var tapPrefixes: [String]
    /// A browser: only a call when a window title says so (Meet, Zoom web, Teams web…).
    public var isBrowser: Bool

    public init(name: String, platform: String, tapPrefixes: [String], isBrowser: Bool = false) {
        self.name = name
        self.platform = platform
        self.tapPrefixes = tapPrefixes
        self.isBrowser = isBrowser
    }
}

public enum MeetingApps {
    static let apps: [(prefixes: [String], app: MeetingApp)] = [
        (["us.zoom"], MeetingApp(name: "Zoom", platform: "zoom", tapPrefixes: ["us.zoom"])),
        (["com.microsoft.teams"], MeetingApp(name: "Microsoft Teams", platform: "teams", tapPrefixes: ["com.microsoft.teams"])),
        (["com.tinyspeck.slackmacgap"], MeetingApp(name: "Slack huddle", platform: "slack", tapPrefixes: ["com.tinyspeck.slackmacgap"])),
        (["com.cisco.webexmeetingsapp", "Cisco-Systems.Spark", "com.webex"], MeetingApp(name: "Webex", platform: "webex",
                                                                                         tapPrefixes: ["com.cisco", "Cisco-Systems", "com.webex"])),
        (["com.apple.FaceTime"], MeetingApp(name: "FaceTime", platform: "facetime", tapPrefixes: ["com.apple.FaceTime", "com.apple.avconferenced"])),
        (["com.hnc.Discord"], MeetingApp(name: "Discord", platform: "discord", tapPrefixes: ["com.hnc.Discord"])),
        (["net.whatsapp.WhatsApp"], MeetingApp(name: "WhatsApp call", platform: "whatsapp", tapPrefixes: ["net.whatsapp.WhatsApp"])),
        (["com.google.Chrome"], MeetingApp(name: "Chrome", platform: "browser", tapPrefixes: ["com.google.Chrome"], isBrowser: true)),
        (["company.thebrowser.Browser"], MeetingApp(name: "Arc", platform: "browser", tapPrefixes: ["company.thebrowser.Browser"], isBrowser: true)),
        (["com.microsoft.edgemac"], MeetingApp(name: "Edge", platform: "browser", tapPrefixes: ["com.microsoft.edgemac"], isBrowser: true)),
        (["com.brave.Browser"], MeetingApp(name: "Brave", platform: "browser", tapPrefixes: ["com.brave.Browser"], isBrowser: true)),
        (["org.mozilla.firefox"], MeetingApp(name: "Firefox", platform: "browser", tapPrefixes: ["org.mozilla.firefox"], isBrowser: true)),
        // Safari records and plays in WebKit helper processes.
        (["com.apple.Safari", "com.apple.WebKit"], MeetingApp(name: "Safari", platform: "browser", tapPrefixes: ["com.apple.WebKit"], isBrowser: true)),
    ]

    /// The call app for an audio process's bundle id (helpers included: "com.google.Chrome.helper").
    public static func identify(bundleID: String) -> MeetingApp? {
        apps.first { entry in entry.prefixes.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") || bundleID.hasPrefix($0) } }?.app
    }

    /// The bundle id whose windows to read for a browser app.
    public static func windowOwner(for app: MeetingApp) -> String? {
        switch app.name {
        case "Chrome": "com.google.Chrome"
        case "Arc": "company.thebrowser.Browser"
        case "Edge": "com.microsoft.edgemac"
        case "Brave": "com.brave.Browser"
        case "Firefox": "org.mozilla.firefox"
        case "Safari": "com.apple.Safari"
        default: nil
        }
    }

    /// A browser window title that means a call: returns the service name ("Google Meet").
    public static func callService(inWindowTitle title: String) -> String? {
        let t = title.lowercased()
        if t.hasPrefix("meet - ") || t.contains("google meet") || t.contains("meet.google.com") { return "Google Meet" }
        if t.contains("zoom meeting") || t.contains("zoom.us") || (t.contains("zoom") && t.contains("meeting")) { return "Zoom" }
        if t.contains("microsoft teams") && (t.contains("meeting") || t.contains("call")) { return "Microsoft Teams" }
        if t.contains("whereby") { return "Whereby" }
        if t.contains("jitsi") { return "Jitsi" }
        if t.contains("huddle") && t.contains("slack") { return "Slack huddle" }
        if t.contains("discord") && t.contains("voice") { return "Discord" }
        return nil
    }
}

/// Decides when a call started and ended from periodic "which call apps use the mic now" samples.
/// A call starts after the mic has been in use for `startAfter`; it ends after `endAfter` without it.
public struct MeetingDetectorState: Sendable {
    public enum Event: Sendable, Equatable {
        case started(MeetingApp)
        case ended(MeetingApp)
    }

    public var startAfter: TimeInterval
    public var endAfter: TimeInterval
    public private(set) var current: MeetingApp?
    private var firstSeen: [MeetingApp: Date] = [:]
    private var lastSeen: Date?

    public init(startAfter: TimeInterval = 10, endAfter: TimeInterval = 20) {
        self.startAfter = startAfter
        self.endAfter = endAfter
    }

    /// `active`: call apps using the mic right now (browsers only when a call window is open).
    public mutating func update(active: [MeetingApp], now: Date) -> Event? {
        if let call = current {
            if active.contains(call) { lastSeen = now; return nil }
            if let last = lastSeen, now.timeIntervalSince(last) >= endAfter {
                current = nil; lastSeen = nil; firstSeen = [:]
                return .ended(call)
            }
            return nil
        }
        firstSeen = firstSeen.filter { active.contains($0.key) }
        for app in active where firstSeen[app] == nil { firstSeen[app] = now }
        if let (app, since) = firstSeen.min(by: { $0.value < $1.value }), now.timeIntervalSince(since) >= startAfter {
            current = app; lastSeen = now
            return .started(app)
        }
        return nil
    }

    /// The owner started or stopped notes by hand; the detector follows.
    public mutating func reset() {
        current = nil; lastSeen = nil; firstSeen = [:]
    }
}
