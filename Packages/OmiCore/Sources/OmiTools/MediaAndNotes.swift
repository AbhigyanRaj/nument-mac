import AppKit
import ApplicationServices
import Foundation
import OmiAX
import OmiBridge

// MARK: - Spotify (Step 21.1). AppleScript control and state; "play X" = search, press the top result in the app
// (Accessibility on its Chromium view), then verify with AppleScript before claiming anything.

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
        return l == "Search results" || l.hasPrefix("Jump in") || l.hasPrefix("Top result")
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
        guard let after, after.playing else { return .ok("I asked Spotify to play it, but it isn't playing.", verified: false) }
        if isTrack, after.uri != uri { return .ok("Spotify is playing \(after.spoken), not the song I asked for.", data: stateData(after), verified: false) }
        return .ok("Playing \(after.spoken).", data: stateData(after))
    }

    /// "Play X" without the Web API: opens Spotify's search for X, presses the top result's play button through
    /// Accessibility, and only says "Playing" once AppleScript shows playback and the result's context is confirmed.
    public static func playTopResult(_ query: String) async -> ToolResult {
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
            let t = SpotifyUI.topResult(in: app, query: query)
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
        if top.alreadyPlaying, before?.playing == true {
            return .ok("Already playing \(top.name).", data: stateData(before))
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
        if confirmed { return .ok("Playing \(top.name) on Spotify.", data: stateData(after)) }
        return .ok("Spotify is playing \(after.spoken), but I couldn't confirm it's \(top.name).", data: stateData(after), verified: false)
    }

    static func hasWindow(_ app: AXNode) -> Bool { !((app.attr(kAXWindowsAttribute) as [AXUIElement]?) ?? []).isEmpty }

    /// Opens Spotify's search for the query (the owner picks). Does not play anything.
    public static func openSearch(_ query: String) -> ToolResult {
        guard let q = query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "spotify:search:\(q)"), NSWorkspace.shared.open(url) else { return .fail("Couldn't search that.") }
        return .ok("Opened Spotify's search for “\(query)”. Nothing is playing yet.", verified: false)
    }

    /// Web API search (Client Credentials). Returns the best URI or nil.
    public static func searchWebAPI(_ query: String, kind: String = "track", clientID: String, clientSecret: String) async -> String? {
        guard let tokenURL = URL(string: "https://accounts.spotify.com/api/token") else { return nil }
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.setValue("Basic " + Data("\(clientID):\(clientSecret)".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("grant_type=client_credentials".utf8)
        guard let (d, _) = try? await URLSession.shared.data(for: req),
              let tok = try? JSONDecoder().decode(JSONValue.self, from: d)["access_token"]?.stringValue,
              var comps = URLComponents(string: "https://api.spotify.com/v1/search") else { return nil }
        comps.queryItems = [.init(name: "q", value: query), .init(name: "type", value: kind), .init(name: "limit", value: "5"), .init(name: "market", value: "IN")]
        guard let url = comps.url else { return nil }
        var s = URLRequest(url: url)
        s.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
        guard let (sd, _) = try? await URLSession.shared.data(for: s), let json = try? JSONDecoder().decode(JSONValue.self, from: sd) else { return nil }
        return json["\(kind)s"]?["items"]?.arrayValue?.first?["uri"]?.stringValue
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
