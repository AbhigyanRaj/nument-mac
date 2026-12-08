import OmiAX
import Testing
@testable import OmiTools

@Suite struct SpotifyUITests {
    // Spotify desktop (Chromium) with AXManualAccessibility, as probed live: the search view group, the result cards'
    // "Play <name>" buttons, the player bar's "Play" and "Enable Shuffle for <context>".
    static func tree(query: String = "lofi", first: String = "Play lofi chill", shuffle: String = "Enable Shuffle for tape memories") -> FakeNode {
        FakeNode("AXApplication", title: "Spotify", [FakeNode("AXWindow", [FakeNode("AXWebArea", title: "Search for \(query) | Spotify", [
            FakeNode("AXTable", desc: "Your Library", [FakeNode("AXButton", desc: "Liked Songs Playlist • Me")]),
            FakeNode("AXGroup", desc: "Player controls", [FakeNode("AXButton", desc: shuffle), FakeNode("AXButton", desc: "Play")]),
            FakeNode("AXGroup", title: "Search for \(query) | Spotify", desc: "Search for \(query) | Spotify", [
                FakeNode("AXTable", desc: "Search results", [FakeNode("AXLink", desc: "lofi beats")]),
                FakeNode("AXGroup", desc: "Jump in: lofi beats playlists", [
                    FakeNode("AXButton", desc: "lofi chill By Spotify"),
                    FakeNode("AXButton", desc: first),
                    FakeNode("AXButton", desc: "Play Jazz Vibes"),
                ]),
            ]),
        ])])])
    }

    @Test func picksTheTopResultInTheSearchView() throws {
        let top = try #require(SpotifyUI.topResult(in: Self.tree(), query: "lofi"))
        #expect(top.name == "lofi chill" && !top.alreadyPlaying)
        #expect(SpotifyUI.topResult(in: Self.tree(query: "jazz"), query: "lofi") == nil)   // old search page still showing
        #expect(SpotifyUI.topResult(in: Self.tree(query: "lo fi"), query: "lo-fi")?.name == "lofi chill")
        // View already titled "Search for lofi" but still showing the previous playlist page: no results sections → nil.
        let stale = FakeNode("AXApplication", [FakeNode("AXGroup", desc: "Search for lofi | Spotify", [
            FakeNode("AXHeading", desc: "Anuv Jain all songs"), FakeNode("AXButton", desc: "Play Anuv Jain all songs"),
        ])])
        #expect(SpotifyUI.topResult(in: stale, query: "lofi") == nil)
        let playing = try #require(SpotifyUI.topResult(in: Self.tree(first: "Pause lofi chill"), query: "lofi"))
        #expect(playing.alreadyPlaying && playing.name == "lofi chill")
    }

    @Test func confirmsThePlayingContext() {
        #expect(SpotifyUI.playingContext(in: Self.tree(shuffle: "Disable Shuffle for lofi chill")) == "lofi chill")
        #expect(SpotifyUI.showsPause("lofi chill", in: Self.tree(first: "Pause lofi chill")))
        #expect(!SpotifyUI.showsPause("lofi chill", in: Self.tree()))
    }
}
