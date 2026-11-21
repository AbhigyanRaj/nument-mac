import AppKit
import ApplicationServices
import Foundation
import OmiAX
import OmiBridge

// MARK: - Spotify (Step 21.1). AppleScript control and state; "play X" = search, press the top result in the app
// (Accessibility on its Chromium view), then verify with AppleScript before claiming anything.

/// "play tum hi ho song by arijit on spotify" → title "tum hi ho", artist "arijit". Pure, so it is unit-tested.
public enum SpotifyQuery {
    /// Words that only say "play something" (English and Hinglish), never part of a title.
    static let fillerWords: Set<String> = ["song", "songs", "gaana", "gana", "gaane", "gane", "bajao", "bajaao", "chalao", "lagao",
                                           "please", "plz", "spotify"]
    /// Multi-word filler, removed first ("baja do", "on spotify").
    static let fillerPhrases = ["on spotify", "in spotify", "spotify pe", "spotify par", "spotify mein", "spotify me", "baja do",
                                "chala do", "laga do", "put on", "the song", "a song", "ka gaana", "ke gaane", "wala gaana", "wala song",
                                "for me", "can you", "could you"]
    /// Words dropped only at the edges ("play date" keeps its "play"; "on" and "me" are never dropped: "Hold On", "Love Me").
    static let edgeWords: Set<String> = ["play", "the", "a", "some", "kuch", "koi", "ek", "track", "mein", "pe", "par",
                                         "ka", "ki", "ke", "wala", "wale", "vala"]

    public struct Parsed: Sendable, Equatable {
        public var title: String
        public var artist: String?
        /// What to type into a search box: title and artist together.
        public var search: String { [title, artist ?? ""].filter { !$0.isEmpty }.joined(separator: " ") }
    }

    static func words(_ s: String) -> [String] {
        s.lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") }).map(String.init)
    }

    /// Strips filler, then splits "X by Y" / "Y ka X" into title and artist.
    public static func parse(_ raw: String) -> Parsed {
        var text = " " + words(raw).joined(separator: " ") + " "
        for p in fillerPhrases { text = text.replacingOccurrences(of: " \(p) ", with: " ") }
        var artist: String?
        var title: String
        if let r = text.range(of: " by ", options: .backwards) {
            title = String(text[..<r.lowerBound])
            artist = String(text[r.upperBound...])
        } else {
            title = text
        }
        func tidy(_ s: String) -> String {
            var w = words(s).filter { !fillerWords.contains($0) }
            while let f = w.first, edgeWords.contains(f) { w.removeFirst() }
            while let l = w.last, edgeWords.contains(l) { w.removeLast() }
            return w.joined(separator: " ")
        }
        title = tidy(title)
        let a = artist.map(tidy)
        if title.isEmpty, let a, !a.isEmpty { return Parsed(title: a, artist: nil) }   // "arijit ke gaane" → the artist
        return Parsed(title: title, artist: (a?.isEmpty ?? true) ? nil : a)
    }

    /// The cleaned search text, or the raw text when cleaning left nothing.
    public static func clean(_ raw: String) -> String {
        let s = parse(raw).search
        return s.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : s
    }

    static func squash(_ s: String) -> String { words(s).joined() }

    /// 0…1: how well a result (name, artists) fits the request. Title words count most; a named artist must match.
    public static func score(name: String, artists: String, for q: Parsed) -> Double {
        let nameW = Set(words(name)), artistW = Set(words(artists))
        let titleW = words(q.title)
        guard !titleW.isEmpty else { return 0 }
        let inName = Double(titleW.filter(nameW.contains).count) / Double(titleW.count)
        let n = squash(name), t = squash(q.title)
        let squashHit = !n.isEmpty && (n.contains(t) || t.contains(n))
        var s = max(inName, squashHit ? 0.9 : 0) * 0.7
        if let a = q.artist {
            let aw = words(a)
            let hit = Double(aw.filter(artistW.contains).count) / Double(max(aw.count, 1))
            s += 0.3 * hit
        } else {
            // No artist named: the title may itself be an artist ("play arijit").
            let hit = Double(titleW.filter(artistW.contains).count) / Double(titleW.count)
            s += 0.3 * max(hit, inName)
        }
        return min(1, s)
    }

    /// The playing track is what was asked for (title words mostly in the track name, and the artist if one was named).
    public static func matches(track: String, artist: String, _ q: Parsed) -> Bool {
        let titleW = words(q.title)
        guard !titleW.isEmpty else { return false }
        let trackW = Set(words(track)), artistW = Set(words(artist))
        let inTrack = Double(titleW.filter(trackW.contains).count) / Double(titleW.count)
        let titleOK = inTrack >= 0.6 || squash(track).contains(squash(q.title))
        if let a = q.artist {
            let aw = words(a)
            let artistOK = Double(aw.filter(artistW.contains).count) / Double(max(aw.count, 1)) >= 0.5
            return titleOK && artistOK
        }
        // "play arijit": any song by that artist counts.
        return titleOK || Double(titleW.filter(artistW.contains).count) / Double(titleW.count) >= 0.6
    }

    /// One Web API search item.
    public struct Item: Sendable, Equatable {
        public var uri: String
        public var name: String
        public var artists: String
        public init(uri: String, name: String, artists: String) {
            self.uri = uri
            self.name = name
            self.artists = artists
        }
    }

    /// Items of a Web API search response (`tracks.items[]`).
    public static func items(fromSearch json: JSONValue, kind: String = "track") -> [Item] {
        (json["\(kind)s"]?["items"]?.arrayValue ?? []).compactMap { v in
            guard let uri = v["uri"]?.stringValue else { return nil }
            let artists = (v["artists"]?.arrayValue ?? []).compactMap { $0["name"]?.stringValue }.joined(separator: ", ")
            return Item(uri: uri, name: v["name"]?.stringValue ?? "", artists: artists)
        }
    }

    /// The best item for the request; with an artist named, only an item by that artist (else nil: no wrong song).
    public static func pick(_ items: [Item], for q: Parsed) -> Item? {
        let scored = items.enumerated().map { (i, item) in (item, score(name: item.name, artists: item.artists, for: q) - Double(i) * 0.001) }
        guard let best = scored.max(by: { $0.1 < $1.1 }) else { return nil }
        if let a = q.artist {
            let aw = words(a), artistW = Set(words(best.0.artists))
            if !aw.contains(where: artistW.contains) { return nil }
        }
        return best.1 >= 0.35 ? best.0 : nil
    }
}

/// Pure readers for Spotify's accessibility tree (testable on fake trees).
public enum SpotifyUI {
    static func label(_ n: any UITreeNode) -> String {
        (n.desc ?? n.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func squash(_ s: String) -> String { String(s.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains).map(Character.init)) }

    /// The search results view for `query` (its group is labelled "Search for <query> | Spotify").
    public static func searchView(in root: any UITreeNode, query: String) -> (any UITreeNode)? {
        let q = squash(query)
        return root.first { n in
            guard n.role == "AXGroup" else { return false }
            let l = label(n)
            return l.hasPrefix("Search for ") && (q.isEmpty || squash(l).contains(q))
        }
    }

    public struct TopResult: @unchecked Sendable {
        public var node: any UITreeNode
        public var name: String
        /// The top result is already the playing context (its button reads "Pause <name>").
        public var alreadyPlaying: Bool
    }

    static func isResults(_ n: any UITreeNode) -> Bool {
        let l = label(n)
        return l == "Search results" || l.hasPrefix("Jump in") || l.hasPrefix("Top result") || l == "Songs"
    }

    static func isPlayButton(_ n: any UITreeNode) -> Bool {
        guard n.role == "AXButton" else { return false }
        let l = label(n)
        return (l.hasPrefix("Play ") || l.hasPrefix("Pause ")) && l.count > 6
    }

    /// First "Play <name>" (or "Pause <name>") button inside the search results sections ("Search results", "Jump in…",
    /// "Top result"), i.e. the top playable result. Buttons elsewhere in the view are ignored: right after navigation
    /// the view is already titled "Search for …" while it still shows the previous page (a live test pressed that
    /// page's big Play button).
    public static func topResult(in root: any UITreeNode, query: String) -> TopResult? {
        guard let view = searchView(in: root, query: query) else { return nil }
        var button: (any UITreeNode)?
        for section in view.all(where: isResults) {
            if let b = section.first(where: isPlayButton) { button = b; break }
        }
        guard let b = button else { return nil }
        let l = label(b)
        let paused = l.hasPrefix("Pause ")
        return TopResult(node: b, name: String(l.dropFirst(paused ? 6 : 5)), alreadyPlaying: paused)
    }

    /// Like `topResult`, but among every play button in the results sections it prefers the one whose label fits the
    /// request best ("Play Tum Hi Ho by Arijit Singh" over a playlist that only shares a word). Ties keep the top one.
    public static func bestResult(in root: any UITreeNode, query: String, wanted: SpotifyQuery.Parsed) -> TopResult? {
        guard let view = searchView(in: root, query: query) else { return nil }
        var buttons: [any UITreeNode] = []
        var seen = Set<String>()
        for section in view.all(where: isResults) {
            for b in section.all(where: isPlayButton) where seen.insert(label(b)).inserted { buttons.append(b) }
        }
        guard !buttons.isEmpty else { return nil }
        func parts(_ b: any UITreeNode) -> (name: String, artist: String, paused: Bool) {
            let l = label(b)
            let paused = l.hasPrefix("Pause ")
            let rest = String(l.dropFirst(paused ? 6 : 5))
            if let r = rest.range(of: " by ", options: .backwards) { return (String(rest[..<r.lowerBound]), String(rest[r.upperBound...]), paused) }
            return (rest, "", paused)
        }
        var best = 0
        var bestScore = -1.0
        for (i, b) in buttons.enumerated() {
            let p = parts(b)
            // A small bonus for position keeps Spotify's own ranking when scores tie.
            let s = SpotifyQuery.score(name: p.name, artists: p.artist, for: wanted) - Double(i) * 0.01
            if s > bestScore + 0.05 { best = i; bestScore = s }
        }
        let b = buttons[best]
        let l = label(b)
        let paused = l.hasPrefix("Pause ")
        return TopResult(node: b, name: String(l.dropFirst(paused ? 6 : 5)), alreadyPlaying: paused)
    }

    /// The playing context from the player bar ("Enable Shuffle for lofi chill" → "lofi chill").
    public static func playingContext(in root: any UITreeNode) -> String? {
        guard let b = root.first(where: { n in
            n.role == "AXButton" && (label(n).hasPrefix("Enable Shuffle for ") || label(n).hasPrefix("Disable Shuffle for "))
        }) else { return nil }
        let l = label(b)
        return l.range(of: "Shuffle for ").map { String(l[$0.upperBound...]) }
    }

    /// The result's button now reads "Pause <name>" (Spotify flips it once that context plays).
    public static func showsPause(_ name: String, in root: any UITreeNode) -> Bool {
        root.first { $0.role == "AXButton" && label($0) == "Pause \(name)" } != nil
    }
}

public enum SpotifyTools {
    static let bundleID = "com.spotify.client"
    public static var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }

    public enum Op: String, Sendable, CaseIterable { case play, pause, playpause, next, previous }

    public struct PlayerState: Sendable, Equatable {
        public var state: String          // playing / paused / stopped
        public var track: String
        public var artist: String
        public var uri: String
        public var playing: Bool { state == "playing" }
        public var spoken: String { artist.isEmpty ? track : "\(track) by \(artist)" }
    }

    /// Spotify's player state over AppleScript. nil = not running; failure = AppleScript refused (e.g. Automation off).
    public static func playerState() async -> Result<PlayerState, AppleScriptRunner.ScriptError>? {
        guard isRunning else { return nil }
        let r = await AppleScriptRunner.shared.run("""
            tell application "Spotify"
                set s to player state as string
                if s is "stopped" then return s & "||||||"
                return s & "||" & (name of current track) & "||" & (artist of current track) & "||" & (spotify url of current track)
            end tell
            """)
        return r.map { s in
            let p = s.components(separatedBy: "||")
            func at(_ i: Int) -> String { i < p.count ? p[i] : "" }
            return PlayerState(state: at(0), track: at(1), artist: at(2), uri: at(3))
        }
    }

    /// Polls the player until `done` holds (state changes land 0.5 to 1 s after the command).
    static func waitForState(timeout: Duration = .seconds(3), _ done: (PlayerState) -> Bool) async -> PlayerState? {
        let deadline = ContinuousClock.now + timeout
        var last: PlayerState?
        repeat {
            if case .success(let s)? = await playerState() {
                last = s
                if done(s) { return s }
            }
            try? await Task.sleep(for: .milliseconds(150))
        } while ContinuousClock.now < deadline
        return last
    }

    /// Play / pause / next / previous, each verified by reading the player back. `noop` data = nothing to do
    /// (pause when nothing plays), so callers can try another player instead of claiming success.
    public static func control(_ op: Op) async -> ToolResult {
        let before: PlayerState
        switch await playerState() {
        case nil: return op == .pause ? .ok("Spotify isn't open.", data: ["noop": true]) : .fail("Spotify isn't open.")
        case .failure(let e)?: return .fail(e.localizedDescription)
        case .success(let s)?: before = s
        }
        if op == .pause, !before.playing { return .ok("Spotify isn't playing.", data: ["noop": true]) }
        if op == .play, before.playing { return .ok("Already playing \(before.spoken).", data: ["noop": true]) }
        let cmd = switch op { case .play: "play"; case .pause: "pause"; case .playpause: "playpause"; case .next: "next track"; case .previous: "previous track" }
        if case .failure(let e) = await AppleScriptRunner.shared.run("tell application \"Spotify\" to \(cmd)") { return .fail(e.localizedDescription) }
        switch op {
        case .pause:
            let after = await waitForState { !$0.playing }
            return after?.playing == false ? .ok("Paused.") : .ok("I asked Spotify to pause, but it still shows playing.", verified: false)
        case .play:
            let after = await waitForState { $0.playing }
            return after?.playing == true ? .ok("Playing \(after?.spoken ?? "").", data: stateData(after))
                : .ok("I asked Spotify to play, but it isn't playing.", verified: false)
        case .playpause:
            let after = await waitForState { $0.playing != before.playing }
            guard let after, after.playing != before.playing else { return .ok("I pressed play/pause, but Spotify didn't change.", verified: false) }
            return .ok(after.playing ? "Playing." : "Paused.", data: stateData(after))
        case .next, .previous:
            let after = await waitForState { !$0.uri.isEmpty && $0.uri != before.uri }
            guard let after, after.uri != before.uri else {
                return .ok(op == .next ? "I asked for the next song, but the track didn't change." : "I asked for the previous song, but the track didn't change.", verified: false)
            }
            return .ok("Now playing \(after.spoken).", data: stateData(after))
        }
    }

    static func stateData(_ s: PlayerState?) -> JSONValue {
        guard let s else { return .null }
        return ["track": .string(s.track), "artist": .string(s.artist), "state": .string(s.state), "uri": .string(s.uri)]
    }

    public static func nowPlaying() async -> ToolResult {
        switch await playerState() {
        case nil: return .ok("Spotify isn't open.")
        case .failure(let e)?: return .fail(e.localizedDescription)
        case .success(let s)?:
            guard s.state != "stopped", !s.track.isEmpty else { return .ok("Nothing's playing in Spotify.") }
            return .ok(s.playing ? s.spoken : "Paused: \(s.spoken)", data: stateData(s))
        }
    }

    public static func volume() async -> Int? {
        guard isRunning, case .success(let s) = await AppleScriptRunner.shared.run("tell application \"Spotify\" to return sound volume") else { return nil }
        return Int(s)
    }

    public static func setVolume(_ v: Int) async {
        guard isRunning else { return }
        _ = await AppleScriptRunner.shared.run("tell application \"Spotify\" to set sound volume to \(max(0, min(100, v)))")
    }

    /// Opens Spotify in the background if needed and waits until it answers AppleScript.
    static func launch() async -> Bool {
        if !isRunning, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        }
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            if case .success? = await playerState() { return true }
            try? await Task.sleep(for: .milliseconds(300))
        }
        return false
    }

    /// Plays a Spotify URI (track / album / playlist) and verifies it started.
    public static func play(uri: String) async -> ToolResult {
        guard uri.hasPrefix("spotify:"), !uri.contains("\"") else { return .fail("That isn't a Spotify link.") }
        guard await launch() else { return .fail("Spotify didn't open.") }
        if case .failure(let e) = await AppleScriptRunner.shared.run("tell application \"Spotify\" to play track \"\(uri)\"") {
            return .fail(e.localizedDescription)
        }
        let isTrack = uri.hasPrefix("spotify:track:")
        let after = await waitForState(timeout: .seconds(4)) { $0.playing && (!isTrack || $0.uri == uri) }
        guard let after, after.playing else { return .fail("I asked Spotify to play it, but it isn't playing.") }
        if isTrack, after.uri != uri { return .fail("Spotify is playing \(after.spoken), not the song I asked for.", data: stateData(after)) }
        return .ok("Playing \(after.spoken).", data: stateData(after))
    }

    /// "Play X" without the Web API: opens Spotify's search for X, presses the top result's play button through
    /// Accessibility, and only says "Playing" once AppleScript shows playback and the result's context is confirmed.
    public static func playTopResult(_ query: String, wanted: SpotifyQuery.Parsed? = nil) async -> ToolResult {
        let wanted = wanted ?? SpotifyQuery.parse(query)
        guard AXIsProcessTrusted() else { return .fail("Turn on Accessibility for Omi so I can press play in Spotify.") }
        guard await launch() else { return .fail("Spotify didn't open.") }
        let before = try? await playerState()?.get()
        // Opening the search brings Spotify forward; give focus back to what the owner was using afterwards.
        let previous = NSWorkspace.shared.frontmostApplication
        defer { if let previous, previous.bundleIdentifier != bundleID { previous.activate() } }
        guard openSearch(query).ok else { return .fail("Couldn't search Spotify for that.") }
        guard let app = AXNode.app(bundleID: bundleID) else { return .fail("Spotify isn't open.") }
        // Chromium only exposes the page while its window is up, so make sure Spotify is in front while we look. A
        // closed window (Spotify keeps running) needs the Dock-click "reopen", then the search again.
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.activate()
        if !hasWindow(app), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
            for _ in 0..<15 where !hasWindow(app) { try? await Task.sleep(for: .milliseconds(150)) }
            try? await Task.sleep(for: .milliseconds(300))
            _ = openSearch(query)
        }
        // Chromium builds its web accessibility tree only when asked. AXManualAccessibility alone stopped working in a
        // live test after the window was reopened; AXEnhancedUserInterface always does (both report "unsupported").
        // Enhanced UI can disturb window animations, so it is switched off again when we're done.
        AXUIElementSetAttributeValue(app.element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(app.element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        defer { AXUIElementSetAttributeValue(app.element, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse) }
        // The same top result on two polls in a row: the results page has finished rendering.
        var top: SpotifyUI.TopResult?
        var seen: String?
        let deadline = ContinuousClock.now + .seconds(8)
        var nudged = false
        while ContinuousClock.now < deadline {
            let t = SpotifyUI.bestResult(in: app, query: query, wanted: wanted)
            if let t, t.name == seen { top = t; break }
            seen = t?.name
            if t == nil, !nudged, ContinuousClock.now > deadline - .seconds(5) {
                // Nothing after 3 s: bring the window up again and re-ask Chromium for its tree.
                nudged = true
                NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.activate()
                AXUIElementSetAttributeValue(app.element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        guard let top else { return .fail("I opened Spotify's search for \(query), but couldn't find a result to play.") }
        if top.alreadyPlaying, let before, before.playing {
            if SpotifyQuery.matches(track: before.track, artist: before.artist, wanted) {
                return .ok("Already playing \(before.spoken).", data: stateData(before))
            }
            // That context is already on but not this song: move on instead of pausing it.
            let next = await control(.next)
            guard next.ok, next.verification == .verified else { return .fail("\(top.name) is already playing, but I couldn't skip to the next song.") }
            return next
        }
        guard let button = top.node as? AXNode, button.press() else {
            return .fail("I found \(top.name) in Spotify, but couldn't press play.")
        }
        let after = await waitForState(timeout: .seconds(4)) { s in
            s.playing && (s.uri != before?.uri || before?.playing != true)
        }
        guard let after, after.playing else {
            return .fail("I pressed play on \(top.name) in Spotify, but it isn't playing.")
        }
        // Context check: the result's button flips to "Pause <name>", or the player bar names it.
        var confirmed = false
        for _ in 0..<6 {
            if SpotifyUI.showsPause(top.name, in: app) || SpotifyUI.playingContext(in: app) == top.name { confirmed = true; break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        let isTrack = top.name.contains(" by ")
        let trackMatches = SpotifyQuery.matches(track: after.track, artist: after.artist, wanted)
        // A song result must actually be the song; a playlist or artist result is confirmed by its context.
        if isTrack ? trackMatches : (confirmed || trackMatches) { return .ok("Playing \(after.spoken) on Spotify.", data: stateData(after)) }
        return .fail("Spotify is playing \(after.spoken), but I couldn't confirm it's \(top.name).", data: stateData(after))
    }

    static func hasWindow(_ app: AXNode) -> Bool { !((app.attr(kAXWindowsAttribute) as [AXUIElement]?) ?? []).isEmpty }

    /// Opens Spotify's search for the query (the owner picks). Does not play anything.
    public static func openSearch(_ query: String) -> ToolResult {
        guard let q = query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "spotify:search:\(q)"), NSWorkspace.shared.open(url) else { return .fail("Couldn't search that.") }
        return .ok("Opened Spotify's search for “\(query)”. Nothing is playing yet.", verified: false)
    }

    /// Web API search (Client Credentials). Returns the URI of the item that fits the request (by artist when one is
    /// named), or nil.
    public static func searchWebAPI(_ query: String, wanted: SpotifyQuery.Parsed? = nil, kind: String = "track", clientID: String,
                                    clientSecret: String) async -> String? {
        guard let tokenURL = URL(string: "https://accounts.spotify.com/api/token") else { return nil }
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("Basic " + Data("\(clientID):\(clientSecret)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("grant_type=client_credentials".utf8)
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let tok = try? JSONDecoder().decode(JSONValue.self, from: d)["access_token"]?.stringValue,
              var comps = URLComponents(string: "https://api.spotify.com/v1/search") else { return nil }
        comps.queryItems = [.init(name: "q", value: query), .init(name: "type", value: kind), .init(name: "limit", value: "10"), .init(name: "market", value: "IN")]
        guard let url = comps.url else { return nil }
        var s = URLRequest(url: url)
        s.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        guard let (sd, _) = try? await URLSession.shared.data(for: s), let json = try? JSONDecoder().decode(JSONValue.self, from: sd) else { return nil }
        return SpotifyQuery.pick(SpotifyQuery.items(fromSearch: json, kind: kind), for: wanted ?? SpotifyQuery.parse(query))?.uri
    }
}

// MARK: - Notes (Step 21.3) — AppleScript; body is HTML.

public enum NotesTools {
    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }
    static func html(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            .split(separator: "\n", omittingEmptySubsequences: false).map { "<div>\($0.isEmpty ? "<br>" : String($0))</div>" }.joined()
    }

    public static func create(title: String, body: String) async -> ToolResult {
        let r = await AppleScriptRunner.shared.run("""
            tell application "Notes"
                set n to make new note at default account with properties {name:"\(esc(title))", body:"<h1>\(esc(html(title)))</h1>\(esc(html(body)))"}
                return id of n
            end tell
            """)
        switch r {
        case .success(let id): return .ok("Saved a note: \(title).", data: ["id": .string(id)])
        case .failure(let e): return .fail(e.localizedDescription)
        }
    }

    public static func append(title: String, text: String) async -> ToolResult {
        let r = await AppleScriptRunner.shared.run("""
            tell application "Notes"
                set matches to notes whose name is "\(esc(title))"
                if (count of matches) is 0 then return "missing"
                set n to item 1 of matches
                set body of n to (body of n) & "\(esc(html(text)))"
                return "ok"
            end tell
            """)
        switch r {
        case .success("missing"): return await create(title: title, body: text)
        case .success: return .ok("Added to “\(title)”.")
        case .failure(let e): return .fail(e.localizedDescription)
        }
    }

    public static func search(_ query: String, limit: Int = 8) async -> ToolResult {
        let r = await AppleScriptRunner.shared.run("""
            tell application "Notes"
                set out to ""
                set found to notes whose name contains "\(esc(query))" or plaintext contains "\(esc(query))"
                repeat with i from 1 to (count of found)
                    if i > \(limit) then exit repeat
                    set out to out & name of item i of found & linefeed
                end repeat
                return out
            end tell
            """)
        switch r {
        case .success(let s):
            let names = s.split(separator: "\n").map(String.init)
            return .ok(names.isEmpty ? "No notes found." : "Found \(names.count) note\(names.count == 1 ? "" : "s").",
                       data: .array(names.map { .string($0) }))
        case .failure(let e): return .fail(e.localizedDescription)
        }
    }
}
