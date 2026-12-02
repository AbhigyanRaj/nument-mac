import Foundation
import OmiBridge
import Testing
@testable import OmiTools

@Suite struct WorldStateTests {
    static func tab(_ id: Int, _ title: String, _ url: String, active: Bool = false, audible: Bool = false) -> JSONValue {
        ["id": .number(Double(id)), "title": .string(title), "url": .string(url), "active": .bool(active), "audible": .bool(audible)]
    }

    static let tabs: [JSONValue] = [
        tab(1, "Inbox (3) - Gmail", "https://mail.google.com/mail/u/0/#inbox"),
        tab(2, "Lofi beats - YouTube", "https://www.youtube.com/watch?v=abc", audible: true),
        tab(3, "AbhigyanRaj/nument-mac", "https://github.com/AbhigyanRaj/nument-mac/commits/main", active: true),
        tab(4, "New Tab", "chrome://newtab/"),
        tab(5, "YouTube", "https://www.youtube.com/", active: true),
        tab(6, "YouTube Music", "https://music.youtube.com/"),
    ]

    @Test func youTubeTabPrefersThePlayingOne() {
        #expect(ChromeTools.youTubeTab(in: Self.tabs) == 2)
        let quiet = Self.tabs.filter { $0["id"]?.intValue != 2 }
        #expect(ChromeTools.youTubeTab(in: quiet) == 5)                       // visible next
        #expect(ChromeTools.youTubeTab(in: [Self.tabs[0], Self.tabs[5]]) == nil)  // YouTube Music is left alone
    }

    @Test func openTabMatchesSitesAndPages() {
        #expect(ChromeTools.openTab(for: "https://gmail.com", in: Self.tabs)?.id == 1)              // alias
        #expect(ChromeTools.openTab(for: "https://github.com", in: Self.tabs)?.id == 3)
        #expect(ChromeTools.openTab(for: "https://github.com/AbhigyanRaj/other", in: Self.tabs) == nil)
        #expect(ChromeTools.openTab(for: "https://www.youtube.com", in: Self.tabs)?.id == 5)       // visible one first
        #expect(ChromeTools.openTab(for: "https://example.com", in: Self.tabs) == nil)
        #expect(ChromeTools.shortTitle("Inbox (3) - you@x.com - Gmail") == "Inbox (3)")
    }

    @Test func siteIsShortAndSchemeless() {
        #expect(WorldSnapshot.site("https://www.youtube.com/watch?v=abc") == "youtube.com/watch")
        #expect(WorldSnapshot.site("https://github.com/AbhigyanRaj/nument-mac/commits/main") == "github.com/AbhigyanRaj/nument-mac")
        #expect(WorldSnapshot.site("chrome://newtab/") == nil)
    }

    @Test func linesPutWhatPlaysFirst() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let snap = WorldSnapshot(
            tabs: WorldSnapshot.tabs(from: Self.tabs), tabCount: Self.tabs.count, chromeKnown: true,
            spotify: .init(state: "paused", track: "Lahore", artist: "Guru Randhawa", uri: "spotify:track:1"),
            events: [.init(title: "Standup", start: now.addingTimeInterval(25 * 60), end: now.addingTimeInterval(55 * 60))],
            runningApps: ["Google Chrome", "Slack"])
        let lines = snap.lines(now: now)
        #expect(lines.first == "Playing in Chrome: Lofi beats - YouTube (youtube.com/watch)")
        #expect(lines.contains("Spotify paused: Lahore by Guru Randhawa"))
        #expect(lines.contains("Chrome tabs (6 open, 5 shown; * = visible):"))   // chrome:// pages are skipped
        #expect(lines.contains("- Lofi beats - YouTube (youtube.com/watch) [sound]"))
        #expect(lines.contains("- * AbhigyanRaj/nument-mac (github.com/AbhigyanRaj/nument-mac)"))
        #expect(!lines.contains { $0.contains("chrome://") })
        #expect(lines.contains { $0.hasPrefix("Next event: Standup at") && $0.hasSuffix("(in 25 min)") })
        #expect(lines.last == "Apps open: Google Chrome, Slack")

        let brief = snap.lines(compact: true, now: now)
        #expect(brief.count == 3)   // what plays, the visible tab, the event soon
        #expect(brief[1] == "Visible Chrome tab: AbhigyanRaj/nument-mac (github.com/AbhigyanRaj/nument-mac)")
    }

    @Test func unknownChromeSaysNothingAboutTabs() {
        let lines = WorldSnapshot(runningApps: ["Finder"]).lines()
        #expect(lines == ["Apps open: Finder"])
        #expect(WorldSnapshot(chromeKnown: true).lines() == ["Chrome: no tabs open."])
    }

    @Test func ongoingEventIsReported() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let snap = WorldSnapshot(events: [.init(title: "Design review", start: now.addingTimeInterval(-600), end: now.addingTimeInterval(1200))])
        #expect(snap.lines(now: now).first?.hasPrefix("In an event now: Design review (until") == true)
    }

    @Test func snapshotUsesTheSourceAndCaches() async {
        let calls = Counter()
        let world = WorldState(chromeTabs: { await calls.bump(); return Self.tabs })
        let a = await world.snapshot()
        let b = await world.snapshot()
        #expect(a.chromeKnown && a.tabCount == 6 && a == b)
        #expect(await calls.n == 1)
    }

    @Test func slowSourceIsAbandonedAtTheDeadline() async {
        let world = WorldState(chromeTabs: { try? await Task.sleep(for: .seconds(5)); return Self.tabs })
        let start = ContinuousClock.now
        let snap = await world.snapshot(deadline: .milliseconds(100))
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(!snap.chromeKnown)
    }

    actor Counter {
        var n = 0
        func bump() { n += 1 }
    }
}

@Suite struct SpokenTitleTests {
    @Test(arguments: [
        ("Lahore (Official Video) | Guru Randhawa | T-Series", "Lahore"),
        ("Guru Randhawa: Lahore [Official Video]", "Guru Randhawa: Lahore"),
        ("lofi hip hop radio 📚 beats to relax/study to", "lofi hip hop radio 📚 beats to relax/study to"),
        ("(Official) Song", "(Official) Song"),
    ])
    func titles(_ raw: String, _ spoken: String) { #expect(ChromeTools.spokenTitle(raw) == spoken) }
}
