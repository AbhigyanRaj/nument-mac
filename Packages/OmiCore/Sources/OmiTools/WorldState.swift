import AppKit
import CoreServices
import EventKit
import Foundation
import OmiBridge
import OmiFoundation

/// What's open right now: Chrome tabs (which are visible, which play sound), Spotify, the next calendar event and
/// the apps that are running. Rendered as a few short lines for every answer, so "play X" uses the YouTube tab
/// that's already open and "what's this" knows the page.
public struct WorldSnapshot: Sendable, Equatable {
    public struct Tab: Sendable, Equatable {
        public var title: String
        /// Host plus a short path, e.g. "youtube.com/watch", "github.com/AbhigyanRaj/nument-mac".
        public var site: String
        /// Visible in its window.
        public var active: Bool
        public var audible: Bool

        public init(title: String, site: String, active: Bool, audible: Bool) {
            self.title = title
            self.site = site
            self.active = active
            self.audible = audible
        }
    }

    public struct Event: Sendable, Equatable {
        public var title: String
        public var start: Date
        public var end: Date
        public init(title: String, start: Date, end: Date) {
            self.title = title
            self.start = start
            self.end = end
        }
    }

    public var tabs: [Tab]
    /// All tabs Chrome reported (`tabs` may be fewer after de-duplication).
    public var tabCount: Int
    /// nil = Chrome not connected (unknown), as opposed to no tabs open.
    public var chromeKnown: Bool
    public var spotify: SpotifyTools.PlayerState?
    public var events: [Event]
    public var runningApps: [String]

    public init(tabs: [Tab] = [], tabCount: Int = 0, chromeKnown: Bool = false, spotify: SpotifyTools.PlayerState? = nil,
                events: [Event] = [], runningApps: [String] = []) {
        self.tabs = tabs
        self.tabCount = tabCount
        self.chromeKnown = chromeKnown
        self.spotify = spotify
        self.events = events
        self.runningApps = runningApps
    }

    /// Tabs from the extension's `tabs.list` (id, title, url, active, audible). Pages without a web URL are skipped.
    public static func tabs(from list: [JSONValue]) -> [Tab] {
        list.compactMap { t in
            guard let u = t["url"]?.stringValue, let site = site(u) else { return nil }
            let title = (t["title"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return Tab(title: title.isEmpty ? site : title, site: site,
                       active: t["active"]?.boolValue == true, audible: t["audible"]?.boolValue == true)
        }
    }

    /// "youtube.com/watch", "github.com/AbhigyanRaj/nument-mac": no scheme, no "www.", no query, ≤ 2 path parts.
    public static func site(_ url: String) -> String? {
        guard let u = URL(string: url), let scheme = u.scheme, scheme == "https" || scheme == "http",
              var host = u.host?.lowercased() else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let parts = u.path.split(separator: "/").prefix(2).map(String.init)
        let s = ([host] + parts).joined(separator: "/")
        return s.count > 60 ? String(s.prefix(60)) : s
    }

    /// Lines for the prompt, most useful first: what plays, the visible tabs, the next event, then the rest.
    /// `compact` (chat lane) keeps only what plays, the visible tab and an event starting soon.
    public func lines(maxTabs: Int = 8, compact: Bool = false, now: Date = Date()) -> [String] {
        var out: [String] = []
        for t in tabs where t.audible { out.append("Playing in Chrome: \(Self.clip(t.title)) (\(t.site))") }
        if let s = spotify, s.state != "stopped", !s.track.isEmpty {
            if s.playing { out.append("Playing in Spotify: \(s.spoken)") } else if !compact { out.append("Spotify paused: \(s.spoken)") }
        }
        let event = nextEvent(now: now, compact: compact)
        if compact {
            if let v = tabs.first(where: \.active) { out.append("Visible Chrome tab: \(Self.clip(v.title)) (\(v.site))") }
            if let event { out.append(event) }
            return out
        }
        if chromeKnown {
            if tabs.isEmpty {
                out.append("Chrome: no tabs open.")
            } else {
                let ordered = tabs.filter { $0.audible } + tabs.filter { $0.active && !$0.audible } + tabs.filter { !$0.active && !$0.audible }
                let shown = ordered.prefix(maxTabs)
                out.append("Chrome tabs (\(tabCount) open\(tabCount > shown.count ? ", \(shown.count) shown" : ""); * = visible):")
                for t in shown { out.append("- \(t.active ? "* " : "")\(Self.clip(t.title)) (\(t.site))\(t.audible ? " [sound]" : "")") }
            }
        }
        if let event { out.append(event) }
        if !runningApps.isEmpty { out.append("Apps open: " + runningApps.prefix(12).joined(separator: ", ")) }
        return out
    }

    /// "In a meeting: Standup (until 3:30 pm)" or "Next event: Standup at 3:30 pm (in 25 min)", within 12 hours.
    /// The chat lane only hears about events now or within the hour.
    func nextEvent(now: Date, compact: Bool) -> String? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_IN")
        f.dateFormat = "h:mm a"
        if let cur = events.first(where: { $0.start <= now && $0.end > now }) {
            return "In an event now: \(Self.clip(cur.title)) (until \(f.string(from: cur.end)))"
        }
        guard let next = events.first(where: { $0.start > now && $0.start.timeIntervalSince(now) < 12 * 3600 }) else { return nil }
        let mins = Int(next.start.timeIntervalSince(now) / 60)
        if compact, mins > 60 { return nil }
        let rel = mins < 60 ? "in \(max(mins, 1)) min" : "in \(mins / 60) h \(mins % 60) min"
        return "Next event: \(Self.clip(next.title)) at \(f.string(from: next.start)) (\(rel))"
    }

    static func clip(_ s: String, max: Int = 70) -> String {
        let t = s.replacingOccurrences(of: "\n", with: " ")
        return t.count > max ? String(t.prefix(max)) + "…" : t
    }
}

/// Builds `WorldSnapshot`s. Each source has its own short deadline, so a slow Chrome or AppleScript never delays
/// a turn; the last snapshot is cached for a couple of seconds and calendar events for five minutes.
public actor WorldState {
    public typealias TabSource = @Sendable () async -> [JSONValue]?

    private let chromeTabs: TabSource?
    private let ownBundleID = Bundle.main.bundleIdentifier
    private var cached: (at: ContinuousClock.Instant, snapshot: WorldSnapshot)?
    private var events: (at: Date, list: [WorldSnapshot.Event])?
    private var spotifyAllowed: (at: Date, allowed: Bool)?

    /// `chromeTabs` returns every connected profile's tabs, nil when Chrome isn't connected.
    public init(chromeTabs: TabSource?) {
        self.chromeTabs = chromeTabs
    }

    /// Chrome tabs of all connected profiles via the extension.
    public init(bridge: BridgeServer) {
        self.init(chromeTabs: {
            let emails = Array(Set(bridge.sessions.map { $0.profile.email.lowercased() }))
            guard !emails.isEmpty else { return nil }
            var all: [JSONValue] = []
            var any = false
            for email in emails {
                if let list = (try? await bridge.request("tabs.list", profile: email.isEmpty ? nil : email, timeout: .seconds(1)))?.arrayValue {
                    all += list
                    any = true
                }
            }
            return any ? all : nil
        })
    }

    /// The latest snapshot without waiting (nil before the first refresh).
    public func latest() -> WorldSnapshot? { cached?.snapshot }

    /// A fresh snapshot, or the cached one when it is younger than `maxAge`. Never waits longer than `deadline`.
    public func snapshot(maxAge: Duration = .seconds(2), deadline: Duration = .milliseconds(300)) async -> WorldSnapshot {
        if let c = cached, ContinuousClock.now - c.at < maxAge { return c.snapshot }
        async let tabs = Self.within(deadline) { [chromeTabs] in await chromeTabs?() }
        async let spotify = Self.within(deadline) { [self] in await spotifyState() }
        async let apps = MainActor.run { [ownBundleID] in Self.runningApps(excluding: ownBundleID) }
        let evs = await calendarEvents()
        let list = await tabs ?? nil
        var snap = WorldSnapshot(spotify: (await spotify) ?? nil, events: evs, runningApps: await apps)
        if let list {
            snap.chromeKnown = true
            snap.tabCount = list.count
            snap.tabs = WorldSnapshot.tabs(from: list)
        }
        cached = (ContinuousClock.now, snap)
        return snap
    }

    private func spotifyState() async -> SpotifyTools.PlayerState? {
        guard SpotifyTools.isRunning else { return nil }
        // Never trigger the macOS Automation prompt from a background read: only ask Spotify when already allowed.
        let now = Date()
        if spotifyAllowed == nil || now.timeIntervalSince(spotifyAllowed!.at) > 60 {
            // AEDeterminePermissionToAutomateTarget can block for a long time (Spotify busy or launching): run it off the
            // cooperative pool and give up after 1 s, so it can never starve every other task.
            let allowed = await Self.within(.seconds(1)) { await Self.automationAllowedOffPool(bundleID: SpotifyTools.bundleID) }
            spotifyAllowed = (now, allowed ?? false)
        }
        guard spotifyAllowed?.allowed == true, case .success(let s)? = await SpotifyTools.playerState() else { return nil }
        return s
    }

    private func calendarEvents() async -> [WorldSnapshot.Event] {
        let now = Date()
        if let e = events, now.timeIntervalSince(e.at) < 300 { return e.list }
        // Only when Calendars access was already given: a context read never shows a permission prompt.
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess, let kit = AppleEventKit.shared,
              let found = try? await kit.events(from: now.addingTimeInterval(-3 * 3600), to: now.addingTimeInterval(12 * 3600)) else {
            events = (now, [])
            return []
        }
        let list = found.filter { !$0.allDay && !$0.declined }.map { WorldSnapshot.Event(title: $0.title, start: $0.start, end: $0.end) }
        events = (now, list)
        return list
    }

    @MainActor static func runningApps(excluding own: String?) -> [String] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != own }
            .compactMap(\.localizedName)
    }

    static let automationQueue = DispatchQueue(label: "omi.automation-check")

    static func automationAllowedOffPool(bundleID: String) async -> Bool {
        await withCheckedContinuation { c in automationQueue.async { c.resume(returning: automationAllowed(bundleID: bundleID)) } }
    }

    /// True when macOS already lets this app send Apple Events to `bundleID` (checked without asking).
    static func automationAllowed(bundleID: String) -> Bool {
        var target = AEAddressDesc()
        let bytes = Array(bundleID.utf8)
        guard AECreateDesc(DescType(typeApplicationBundleID), bytes, bytes.count, &target) == noErr else { return false }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard), AEEventID(typeWildCard), false) == noErr
    }

    /// `op`'s result, or nil if it takes longer than `limit` (the work is abandoned, not awaited).
    public static func within<T: Sendable>(_ limit: Duration, _ op: @escaping @Sendable () async -> T) async -> T? {
        let (stream, cont) = AsyncStream<T?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let work = Task { cont.yield(await op()); cont.finish() }
        let timer = Task { try? await Task.sleep(for: limit); cont.yield(nil); cont.finish() }
        var it = stream.makeAsyncIterator()
        let first = await it.next() ?? nil
        work.cancel()
        timer.cancel()
        return first
    }
}
