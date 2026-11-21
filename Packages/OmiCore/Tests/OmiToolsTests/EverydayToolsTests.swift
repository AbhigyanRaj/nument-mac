import Foundation
import OmiAX
import OmiBridge
import OmiFoundation
import Testing
@testable import OmiTools

@Suite struct SpotifyQueryTests {
    @Test(arguments: [
        ("play tum hi ho song", "tum hi ho", nil as String?),
        ("tum hi ho gaana bajao", "tum hi ho", nil),
        ("play kesariya by arijit singh on spotify", "kesariya", "arijit singh"),
        ("spotify pe lofi chalao", "lofi", nil),
        ("Hold On by Justin Bieber", "hold on", "justin bieber"),
        ("arijit ke gaane", "arijit", nil),
        ("play the weeknd", "weeknd", nil),
        ("play some lofi music please", "lofi music", nil),
    ])
    func parsesTitleAndArtist(_ raw: String, _ title: String, _ artist: String?) {
        let p = SpotifyQuery.parse(raw)
        #expect(p.title == title && p.artist == artist, "\(raw) → \(p)")
    }

    @Test func cleanFallsBackToRawWhenNothingIsLeft() {
        #expect(SpotifyQuery.clean("play song") == "play song")
        #expect(SpotifyQuery.clean("play kesariya by arijit on spotify") == "kesariya arijit")
    }

    @Test func picksTheItemByTheNamedArtist() {
        let items = [
            SpotifyQuery.Item(uri: "spotify:track:cover", name: "Kesariya (Cover)", artists: "Some Cover Band"),
            SpotifyQuery.Item(uri: "spotify:track:real", name: "Kesariya", artists: "Pritam, Arijit Singh"),
        ]
        #expect(SpotifyQuery.pick(items, for: SpotifyQuery.parse("kesariya by arijit"))?.uri == "spotify:track:real")
        // Artist named but no result by them: nothing (no wrong song).
        #expect(SpotifyQuery.pick([items[0]], for: SpotifyQuery.parse("kesariya by arijit")) == nil)
        // No artist: Spotify's order, first good match wins.
        #expect(SpotifyQuery.pick(items, for: SpotifyQuery.parse("kesariya"))?.uri == "spotify:track:cover")
    }

    @Test func parsesWebAPIItems() throws {
        let json = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
            {"tracks":{"items":[{"uri":"spotify:track:1","name":"Tum Hi Ho","artists":[{"name":"Arijit Singh"},{"name":"Mithoon"}]}]}}
            """#.utf8))
        #expect(SpotifyQuery.items(fromSearch: json) == [SpotifyQuery.Item(uri: "spotify:track:1", name: "Tum Hi Ho", artists: "Arijit Singh, Mithoon")])
    }

    @Test func verifiesThePlayingTrack() {
        let q = SpotifyQuery.parse("tum hi ho by arijit")
        #expect(SpotifyQuery.matches(track: "Tum Hi Ho", artist: "Arijit Singh", q))
        #expect(!SpotifyQuery.matches(track: "Tum Hi Ho", artist: "Some Cover Band", q))
        #expect(!SpotifyQuery.matches(track: "Channa Mereya", artist: "Arijit Singh", q))
        #expect(SpotifyQuery.matches(track: "Channa Mereya", artist: "Arijit Singh", SpotifyQuery.parse("arijit")))
    }

    @Test func prefersTheSongRowThatMatches() throws {
        let tree = FakeNode("AXApplication", [FakeNode("AXGroup", desc: "Search for tum hi ho arijit | Spotify", [
            FakeNode("AXGroup", desc: "Top result", [FakeNode("AXButton", desc: "Play Arijit Singh Love Songs")]),
            FakeNode("AXGroup", desc: "Songs", [
                FakeNode("AXButton", desc: "Play Tum Hi Ho (Lofi Flip) by DJ Someone"),
                FakeNode("AXButton", desc: "Play Tum Hi Ho by Arijit Singh"),
            ]),
        ])])
        let best = try #require(SpotifyUI.bestResult(in: tree, query: "tum hi ho arijit", wanted: SpotifyQuery.parse("tum hi ho by arijit")))
        #expect(best.name == "Tum Hi Ho by Arijit Singh")
        // Without a better match the top result stays.
        let top = try #require(SpotifyUI.bestResult(in: SpotifyUITests.tree(), query: "lofi", wanted: SpotifyQuery.parse("lofi")))
        #expect(top.name == "lofi chill")
    }
}

@Suite struct FolderToolsTests {
    let home = "/Users/me"

    @Test(arguments: [
        (nil as String?, "/Users/me/Desktop"), ("desktop", "/Users/me/Desktop"), ("on my Desktop", "/Users/me/Desktop"),
        ("Documents", "/Users/me/Documents"), ("in downloads", "/Users/me/Downloads"), ("downloads folder", "/Users/me/Downloads"),
        ("~/Projects", "/Users/me/Projects"), ("/tmp/x", "/tmp/x"), ("Desktop/clients", "/Users/me/Desktop/clients"),
        ("home", "/Users/me"),
    ])
    func resolvesSpokenLocations(_ spoken: String?, _ expected: String) {
        #expect(FileTools.resolveFolder(spoken, home: home, finderFolder: nil, exists: { _ in false }) == expected)
    }

    @Test func hereMeansTheFrontFinderFolder() {
        #expect(FileTools.resolveFolder("here", home: home, finderFolder: "/Users/me/Work", exists: { _ in false }) == "/Users/me/Work")
        #expect(FileTools.resolveFolder(nil, home: home, finderFolder: "/Users/me/Work", exists: { _ in false }) == "/Users/me/Work")
        #expect(FileTools.resolveFolder("here", home: home, finderFolder: nil, exists: { _ in false }) == "/Users/me/Desktop")
    }

    @Test func bareNamesAreLookedUpUnderHomeDesktopDocuments() {
        let exists: (String) -> Bool = { $0 == "/Users/me/Desktop/clients" }
        #expect(FileTools.resolveFolder("clients", home: home, finderFolder: nil, exists: exists) == "/Users/me/Desktop/clients")
        #expect(FileTools.resolveFolder("nowhere", home: home, finderFolder: nil, exists: exists) == nil)
    }

    @Test func namesAreSanitized() {
        #expect(FileTools.sanitizeName(" Invoices 2026 ") == "Invoices 2026")
        #expect(FileTools.sanitizeName("a:b") == "a-b")
        #expect(FileTools.sanitizeName("../etc") == nil)
        #expect(FileTools.sanitizeName("  ") == nil)
    }

    @Test func createsRenamesAndUndoes() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("omi-folder-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: base) }
        let folder = (base as NSString).appendingPathComponent("New Stuff")
        let made = FileTools.createFolder(folder)
        #expect(made.ok && made.verification == .verified && made.undo == .deletePaths([folder]))
        #expect(FileTools.createFolder(folder).data["noop"]?.boolValue == true)
        let file = (base as NSString).appendingPathComponent("report.pdf")
        FileManager.default.createFile(atPath: file, contents: Data())
        #expect(FileTools.renamedPath(file, to: "final") == (base as NSString).appendingPathComponent("final.pdf"))
        let renamed = FileTools.rename(file, to: "final")
        #expect(renamed.ok && FileManager.default.fileExists(atPath: (base as NSString).appendingPathComponent("final.pdf")))
        #expect(renamed.undo == .moveFiles([[(base as NSString).appendingPathComponent("final.pdf"), file]]))
    }
}

@Suite struct DeepLinkTests {
    @Test(arguments: [
        ("bluetooth", "com.apple.BluetoothSettings"), ("wifi settings", "com.apple.wifi-settings-extension"),
        ("screen recording permission", "Privacy_ScreenCapture"), ("sound", "com.apple.Sound-Settings.extension"),
        ("do not disturb", "com.apple.Focus-Settings.extension"), ("accessibility", "com.apple.Accessibility-Settings.extension"),
        ("accessibility permission", "Privacy_Accessibility"),
    ])
    func settingsPanes(_ pane: String, _ id: String) {
        #expect(SettingsLinks.url(for: pane)?.absoluteString.contains(id) == true, "\(pane)")
    }

    @Test func unknownPaneOpensSettingsItself() { #expect(SettingsLinks.url(for: "flux capacitor") == nil) }

    @Test func meetingLinks() {
        #expect(MeetingLinks.first(in: "Join: https://us02web.zoom.us/j/123456789?pwd=abc and notes") == "https://us02web.zoom.us/j/123456789?pwd=abc")
        #expect(MeetingLinks.first(in: "Room 4 · https://meet.google.com/abc-defg-hij") == "https://meet.google.com/abc-defg-hij")
        #expect(MeetingLinks.first(in: "lunch at https://example.com") == nil)
        #expect(MeetingLinks.appURL(for: "https://zoom.us/j/123456789?pwd=abc") == "zoommtg://zoom.us/join?action=join&confno=123456789&pwd=abc")
        #expect(MeetingLinks.appURL(for: "https://meet.google.com/abc-defg-hij") == "https://meet.google.com/abc-defg-hij")
    }

    @Test func chromeWindowArguments() {
        #expect(ChromeProfiles.openArguments(profileDirectory: "Profile 1", url: "https://x.com", incognito: false)
                == ["-na", "Google Chrome", "--args", "--profile-directory=Profile 1", "--new-window", "https://x.com"])
        #expect(ChromeProfiles.openArguments(profileDirectory: nil, url: nil, incognito: true) == ["-na", "Google Chrome", "--args", "--incognito"])
    }
}

@Suite struct CodingHandoffTests {
    @Test(arguments: [
        ("ask Codex to fix the login bug", CodingEngine.codex), ("use OpenCode for this", .opencode), ("open code se karo", .opencode),
        ("cloud code se fix karao", .claude), ("ask claude code to add tests", .claude),
    ])
    func enginesByName(_ text: String, _ engine: CodingEngine) {
        #expect(CodingCommands.engine(mentionedIn: text) == engine)
    }

    @Test func choiceOrder() {
        #expect(CodingCommands.choose(argument: "codex", request: "ask claude", setting: .opencode) == .codex)
        #expect(CodingCommands.choose(argument: nil, request: "ask codex to refactor", setting: .claude) == .codex)
        #expect(CodingCommands.choose(argument: nil, request: "fix the login bug", setting: .opencode) == .opencode)
        #expect(CodingCommands.engine(mentionedIn: "fix the login bug") == nil)
    }

    @Test func commandsPerEngine() {
        let prompt = "fix Rahul's bug\nthen run tests"
        #expect(CodingCommands.command(engine: .claude, executable: "/u/.local/bin/claude", directory: "/u/my app", prompt: prompt)
                == "cd '/u/my app' && '/u/.local/bin/claude' 'fix Rahul'\\''s bug then run tests'")
        #expect(CodingCommands.command(engine: .codex, executable: "/u/.local/bin/codex", directory: "/p", prompt: "x")
                == "cd '/p' && '/u/.local/bin/codex' 'x'")
        #expect(CodingCommands.command(engine: .opencode, executable: "/u/.opencode/bin/opencode", directory: "/p", prompt: "x")
                == "cd '/p' && '/u/.opencode/bin/opencode' --prompt 'x'")
    }

    @Test func appleScriptEscapesQuotes() {
        let script = CodingCommands.appleScript(for: #"cd '/p' && 'claude' 'say "hi" \ ok'"#)
        #expect(script.contains(#"do script "cd '/p' && 'claude' 'say \"hi\" \\ ok'""#))
        #expect(script.contains("tell application \"Terminal\""))
    }

    @Test func locatesInstallerFoldersFirst() {
        let c = CodingCommands.candidates(.opencode, home: "/u", path: "/usr/bin:/opt/homebrew/bin")
        #expect(c.first == "/u/.opencode/bin/opencode")
        #expect(c.contains("/opt/homebrew/bin/opencode") && c.filter { $0 == "/opt/homebrew/bin/opencode" }.count == 1)
        #expect(CodingCommands.locate(.claude, home: "/u", path: "", isExecutable: { $0 == "/opt/homebrew/bin/claude" }) == "/opt/homebrew/bin/claude")
        #expect(CodingCommands.locate(.codex, home: "/u", path: "", isExecutable: { _ in false }) == nil)
    }
}
