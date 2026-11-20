import AppKit
import Foundation
import OmiBridge

// MARK: - Spotify (Step 21.1) — AppleScript control; search via Web API (optional) or spotify:search URI.

public enum SpotifyTools {
    static let bundleID = "com.spotify.client"
    public static var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }

    public enum Op: String, Sendable, CaseIterable { case play, pause, playpause, next, previous }

    public static func control(_ op: Op) async -> ToolResult {
        guard isRunning else { return .fail("Spotify isn't open.") }
        let cmd = switch op { case .play: "play"; case .pause: "pause"; case .playpause: "playpause"; case .next: "next track"; case .previous: "previous track" }
        switch await AppleScriptRunner.shared.run("tell application \"Spotify\" to \(cmd)") {
        case .success: return .ok(op == .next ? "Next song." : op == .previous ? "Previous song." : "Done.", verified: false)
        case .failure(let e): return .fail(e.localizedDescription)
        }
    }

    public static func nowPlaying() async -> ToolResult {
        guard isRunning else { return .fail("Spotify isn't open.") }
        let r = await AppleScriptRunner.shared.run("""
            tell application "Spotify"
                if player state is stopped then return ""
                return (name of current track) & " — " & (artist of current track) & "|" & (player state as string)
            end tell
            """)
        guard case .success(let s) = r, !s.isEmpty else { return .ok("Nothing's playing.") }
        let parts = s.split(separator: "|")
        return .ok("\(parts.first ?? "")", data: ["track": .string(String(parts.first ?? "")), "state": .string(String(parts.last ?? ""))])
    }

    public static func volume() async -> Int? {
        guard isRunning, case .success(let s) = await AppleScriptRunner.shared.run("tell application \"Spotify\" to return sound volume") else { return nil }
        return Int(s)
    }

    public static func setVolume(_ v: Int) async {
        guard isRunning else { return }
        _ = await AppleScriptRunner.shared.run("tell application \"Spotify\" to set sound volume to \(max(0, min(100, v)))")
    }

    /// Plays a Spotify URI (track / album / playlist).
    public static func play(uri: String) async -> ToolResult {
        guard uri.hasPrefix("spotify:"), !uri.contains("\"") else { return .fail("That isn't a Spotify link.") }
        if !isRunning, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: .init())
            try? await Task.sleep(for: .seconds(2))
        }
        switch await AppleScriptRunner.shared.run("tell application \"Spotify\" to play track \"\(uri)\"") {
        case .success: return await nowPlaying()
        case .failure(let e): return .fail(e.localizedDescription)
        }
    }

    /// Search without the Web API: opens Spotify's search for the query (the owner picks, or AX presses the top result later).
    public static func openSearch(_ query: String) -> ToolResult {
        guard let q = query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "spotify:search:\(q)") else { return .fail("Couldn't search that.") }
        NSWorkspace.shared.open(url)
        return .ok("Searching Spotify for “\(query)”.", verified: false)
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
