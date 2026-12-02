import AppKit
import Foundation
import OmiBridge
import OmiFoundation

/// Chrome tools over the extension bridge (implementation.md Step 18.6–18.8).
public struct ChromeProfile: Sendable, Equatable {
    public var directory: String   // "Default", "Profile 1"
    public var name: String        // "Abhigyan", "Abhigyan (iiitd.ac.in)"
    public var email: String

    public init(directory: String, name: String, email: String) {
        self.directory = directory
        self.name = name
        self.email = email
    }
}

public enum ChromeProfiles {
    public static var localStateURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome/Local State")
    }

    /// Reads Chrome's Local State (names + emails). Local only.
    public static func list() -> [ChromeProfile] {
        guard let data = try? Data(contentsOf: localStateURL) else { return [] }
        return parse(localState: data)
    }

    /// Profiles in a Local State file (`profile.info_cache`: directory → name, user_name), in Chrome's own
    /// order ("Default", "Profile 1", "Profile 2", … "Profile 10").
    public static func parse(localState data: Data) -> [ChromeProfile] {
        guard let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object(let cache)? = json["profile"]?["info_cache"] else { return [] }
        return cache.map { dir, v in
            let name = v["name"]?.stringValue ?? ""
            return ChromeProfile(directory: dir, name: name.isEmpty ? dir : name, email: v["user_name"]?.stringValue ?? "")
        }.sorted { order($0.directory) < order($1.directory) }
    }

    private static func order(_ dir: String) -> (Int, String) {
        if dir == "Default" { return (0, "") }
        if dir.hasPrefix("Profile "), let n = Int(dir.dropFirst(8)) { return (n + 1, "") }
        return (Int.max, dir)
    }

    /// Directories of the profiles whose extension is connected, given the bridge sessions' emails. Emails match
    /// case-insensitively; a session without an email (profile not signed in) counts for the only profile
    /// without an email, if there is exactly one.
    public static func connected(_ profiles: [ChromeProfile], sessionEmails: [String]) -> Set<String> {
        let emails = Set(sessionEmails.map { $0.lowercased() }.filter { !$0.isEmpty })
        var out = Set(profiles.filter { !$0.email.isEmpty && emails.contains($0.email.lowercased()) }.map(\.directory))
        let anonymous = profiles.filter { $0.email.isEmpty }
        if sessionEmails.contains(where: \.isEmpty), anonymous.count == 1 { out.insert(anonymous[0].directory) }
        return out
    }

    /// `/usr/bin/open` arguments for a new Chrome window: a profile, an incognito window, a first page. Chrome forwards
    /// them to the running instance, so this works whether or not Chrome (or that profile) has a window.
    public static func openArguments(profileDirectory: String?, url: String?, incognito: Bool) -> [String] {
        var args = ["-na", "Google Chrome", "--args"]
        if let dir = profileDirectory, !dir.isEmpty { args.append("--profile-directory=\(dir)") }
        args.append(incognito ? "--incognito" : "--new-window")
        if let url, !url.isEmpty { args.append(url) }
        return args
    }

    /// Opens a new Chrome window (see `openArguments`). False when `open` failed.
    @discardableResult
    public static func openWindow(profileDirectory: String?, url: String?, incognito: Bool) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = openArguments(profileDirectory: profileDirectory, url: url, incognito: incognito)
        p.standardError = FileHandle.nullDevice
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }

    /// Opens a URL in a specific profile (works even if that profile has no open window).
    @discardableResult
    public static func open(_ url: String, profileDirectory: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-na", "Google Chrome", "--args", "--profile-directory=\(profileDirectory)", url]
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }
}

public struct ChromeTools: Sendable {
    let bridge: BridgeServer
    public init(bridge: BridgeServer) { self.bridge = bridge }

    /// Email of the connected profile to target (nil → most recent connection).
    public typealias ProfileEmail = String?

    public var connectedEmails: [String] { bridge.sessions.map(\.profile.email) }

    /// Opens a URL, or a Google search for plain text, in the requested profile.
    public func openOrSearch(_ text: String, profile: ChromeProfile? = nil) async -> ToolResult {
        let url = Self.urlFor(text)
        if let profile, !connectedEmails.contains(where: { $0.caseInsensitiveCompare(profile.email) == .orderedSame }) {
            return ChromeProfiles.open(url, profileDirectory: profile.directory)
                ? .ok("Opened in \(profile.name).", verified: false) : .fail("Couldn't open Chrome.")
        }
        if !url.hasPrefix("https://www.google.com/search?"), let tab = Self.openTab(for: url, in: await tabs(profile: profile?.email)),
           (try? await bridge.request("tabs.activate", args: ["tabId": .number(Double(tab.id))], profile: profile?.email)) != nil {
            return .ok("Switched to your \(Self.shortTitle(tab.title)) tab.", data: ["tabId": .number(Double(tab.id)), "reused": true])
        }
        do {
            _ = try await bridge.request("tabs.open", args: ["url": .string(url), "active": true], profile: profile?.email)
            return .ok(text == url ? "Opened." : "Searching for “\(text)”.")
        } catch {
            NSWorkspace.shared.open(URL(string: url)!)   // fallback: default browser window
            return .ok("Opened.", verified: false)
        }
    }

    /// Main readable text of the active (or given) tab — untrusted content, minimized by caller.
    public func readPage(tabID: Int? = nil, profile: String? = nil, maxChars: Int = 6_000) async -> ToolResult {
        var args: [String: JSONValue] = ["maxChars": .number(Double(maxChars))]
        if let tabID { args["tabId"] = .number(Double(tabID)) }
        do {
            let r = try await bridge.request("page.read", args: .object(args), profile: profile)
            return .ok(r["title"]?.stringValue ?? "Page", data: r)
        } catch { return Self.fail(error) }
    }

    public func snapshot(tabID: Int? = nil, profile: String? = nil) async -> ToolResult {
        var args: [String: JSONValue] = [:]
        if let tabID { args["tabId"] = .number(Double(tabID)) }
        do { return .ok("Snapshot", data: try await bridge.request("page.snapshot", args: .object(args), profile: profile)) }
        catch { return Self.fail(error) }
    }

    /// Runs actions by element ref (click/type/select/press/scroll). Risky ones must be confirmed by the caller.
    public func act(_ actions: [JSONValue], tabID: Int? = nil, profile: String? = nil) async -> ToolResult {
        var args: [String: JSONValue] = ["actions": .array(actions)]
        if let tabID { args["tabId"] = .number(Double(tabID)) }
        do { return .ok("Done.", data: try await bridge.request("page.act", args: .object(args), profile: profile, timeout: .seconds(20))) }
        catch { return Self.fail(error) }
    }

    public func tabs(profile: String? = nil) async -> [JSONValue] {
        (try? await bridge.request("tabs.list", profile: profile))?.arrayValue ?? []
    }

    /// Finds a tab by fuzzy title/URL match and focuses it.
    public func activate(matching query: String, profile: String? = nil) async -> ToolResult {
        let q = query.lowercased()
        let all = await tabs(profile: profile)
        guard let t = all.first(where: { ($0["title"]?.stringValue?.lowercased().contains(q) ?? false) || ($0["url"]?.stringValue?.lowercased().contains(q) ?? false) }),
              let id = t["id"]?.intValue else { return .fail("No tab matches “\(query)”.") }
        do {
            _ = try await bridge.request("tabs.activate", args: ["tabId": .number(Double(id))], profile: profile)
            return .ok("Switched to \(t["title"]?.stringValue ?? "that tab").")
        } catch { return Self.fail(error) }
    }

    /// YouTube: open search results then click the first non-ad video and verify playback.
    public func youtubePlay(_ query: String, profile: String? = nil) async -> ToolResult {
        guard let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return .fail("Couldn't search that.") }
        let results = "https://www.youtube.com/results?search_query=\(q)"
        do {
            // Reuse an open YouTube tab (the one playing, else the visible one) instead of stacking new tabs.
            let all = await tabs(profile: profile)
            var tab: Int?
            if let reuse = Self.youTubeTab(in: all) {
                _ = try await bridge.request("tabs.navigate", args: ["tabId": .number(Double(reuse)), "url": .string(results), "timeoutMs": 8000],
                                             profile: profile, timeout: .seconds(10))
                _ = try? await bridge.request("tabs.activate", args: ["tabId": .number(Double(reuse))], profile: profile)
                tab = reuse
            } else {
                tab = try await bridge.request("tabs.open", args: ["url": .string(results)], profile: profile)["tabId"]?.intValue
            }
            // Only one thing plays at a time: pause other tabs making sound.
            for other in all where other["audible"]?.boolValue == true {
                guard let id = other["id"]?.intValue, id != tab else { continue }
                _ = try? await bridge.request("media.control", args: ["tabId": .number(Double(id)), "op": "pause"], profile: profile, timeout: .seconds(3))
            }
            let tabArg: JSONValue = tab.map { .number(Double($0)) } ?? .null
            _ = try? await bridge.request("page.wait", args: ["tabId": tabArg, "selector": "ytd-video-renderer a#video-title", "timeoutMs": 8000], profile: profile)
            let snap = try await bridge.request("page.snapshot", args: ["tabId": tabArg, "maxElements": 120], profile: profile)
            let link = snap["elements"]?.arrayValue?.first { e in
                e["role"]?.stringValue == "link" && (e["name"]?.stringValue?.count ?? 0) > 12
                    && !(e["name"]?.stringValue?.lowercased().contains("sponsored") ?? false) && e["inViewport"]?.boolValue == true
            }
            guard let ref = link?["ref"]?.stringValue else {
                return .ok("Opened YouTube results for “\(query)”, but nothing is playing yet.", verified: false)
            }
            _ = try await bridge.request("page.act", args: ["tabId": tabArg, "actions": [["op": "click", "ref": .string(ref)]]], profile: profile)
            let title = Self.spokenTitle(link?["name"]?.stringValue ?? query)
            var playing = false
            for _ in 0..<10 where !playing {
                try? await Task.sleep(for: .milliseconds(500))
                let state = try? await bridge.request("media.control", args: ["tabId": tabArg, "op": "state"], profile: profile)
                playing = state?["paused"]?.boolValue == false
            }
            return playing ? .ok("Playing “\(title)”.")
                : .ok("Opened “\(title)” on YouTube, but I can't confirm it's playing.", verified: false)
        } catch { return Self.fail(error) }
    }

    /// Play / pause / toggle / volume / seek on the active tab's (or `tabID`'s) video; play and pause are read back.
    public func media(_ op: String, value: Double? = nil, tabID: Int? = nil, profile: String? = nil) async -> ToolResult {
        var args: [String: JSONValue] = ["op": .string(op)]
        if let value { args["value"] = .number(value) }
        if let tabID { args["tabId"] = .number(Double(tabID)) }
        do {
            let r = try await bridge.request("media.control", args: .object(args), profile: profile)
            let paused = r["paused"]?.boolValue
            switch op {
            case "pause":
                return paused == true ? .ok("Paused.", data: r) : .ok("I asked the video to pause, but it's still playing.", data: r, verified: false)
            case "play":
                // play() is async in the page: give it a moment, then read the state back.
                if paused == false { return .ok("Playing.", data: r) }
                try? await Task.sleep(for: .milliseconds(600))
                var stateArgs: [String: JSONValue] = ["op": "state"]
                if let tabID { stateArgs["tabId"] = .number(Double(tabID)) }
                let s = try? await bridge.request("media.control", args: .object(stateArgs), profile: profile)
                return s?["paused"]?.boolValue == false ? .ok("Playing.", data: s ?? r)
                    : .ok("I asked the video to play, but it's still paused.", data: s ?? r, verified: false)
            case "toggle":
                return .ok(paused == true ? "Paused." : "Playing.", data: r, verified: paused != nil)
            default:
                return .ok("Done.", data: r)
            }
        } catch { return Self.fail(error) }
    }

    public enum AudiblePause: Sendable, Equatable {
        case nothingPlaying          // tabs were read and none plays sound
        case unreadable              // Chrome didn't answer: can't say either way
        case result(ToolResult)
    }

    /// Pauses every Chrome tab that is playing sound (YouTube etc.), each read back.
    public func pauseAudible(profile: String? = nil) async -> AudiblePause {
        guard let list = (try? await bridge.request("tabs.list", profile: profile))?.arrayValue else { return .unreadable }
        let audible = list.filter { $0["audible"]?.boolValue == true }
        guard !audible.isEmpty else { return .nothingPlaying }
        var paused: [String] = []
        for t in audible {
            guard let id = t["id"]?.intValue else { continue }
            let r = await media("pause", tabID: id, profile: profile)
            if r.ok, r.verification == .verified { paused.append(t["title"]?.stringValue ?? "the video") }
        }
        guard let first = paused.first else { return .result(.fail("Chrome is playing sound, but I couldn't pause it.")) }
        let name = first.count > 60 ? String(first.prefix(60)) + "…" : first
        return .result(.ok(paused.count == 1 ? "Paused \(name)." : "Paused \(paused.count) Chrome tabs.",
                           data: ["tabs": .number(Double(paused.count))]))
    }

    /// The YouTube tab to reuse for a new video: the one playing sound, else a visible one, else the last opened.
    /// YouTube Music and Studio are left alone.
    public static func youTubeTab(in tabs: [JSONValue]) -> Int? {
        let yt = tabs.filter { t in
            guard let u = t["url"]?.stringValue, let host = URL(string: u)?.host?.lowercased() else { return false }
            return host == "youtube.com" || host == "www.youtube.com" || host == "m.youtube.com"
        }
        let pick = yt.first { $0["audible"]?.boolValue == true } ?? yt.first { $0["active"]?.boolValue == true } ?? yt.last
        return pick?["id"]?.intValue
    }

    /// An open tab already showing `url`: same page, or (for a bare site like "gmail.com") any page of that site,
    /// preferring a visible tab.
    public static func openTab(for url: String, in tabs: [JSONValue]) -> (id: Int, title: String)? {
        guard let target = Page(url) else { return nil }
        let pages = tabs.compactMap { t -> (id: Int, title: String, page: Page, active: Bool)? in
            guard let id = t["id"]?.intValue, let p = t["url"]?.stringValue.flatMap(Page.init) else { return nil }
            return (id, t["title"]?.stringValue ?? "", p, t["active"]?.boolValue == true)
        }
        let same = pages.filter { target.path.isEmpty ? $0.page.host == target.host : $0.page.host == target.host && $0.page.path == target.path }
        guard let hit = same.first(where: \.active) ?? same.first else { return nil }
        return (hit.id, hit.title)
    }

    struct Page: Equatable {
        static let aliases = ["gmail.com": "mail.google.com", "m.youtube.com": "youtube.com", "youtu.be": "youtube.com"]
        var host: String, path: String
        init?(_ s: String) {
            guard let u = URL(string: s), let h = u.host?.lowercased(), u.scheme == "https" || u.scheme == "http" else { return nil }
            let bare = h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
            host = Self.aliases[bare] ?? bare
            path = u.path == "/" ? "" : u.path.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
    }

    /// A video title short enough to say: "Lahore (Official Video) | Guru Randhawa | T-Series" → "Lahore".
    public static func spokenTitle(_ title: String) -> String {
        var t = title
        for cut in [" | ", " (", " [", " - Official", " ft.", " feat."] {
            if let r = t.range(of: cut, options: .caseInsensitive), r.lowerBound > t.startIndex { t = String(t[..<r.lowerBound]) }
        }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { t = title }
        return t.count > 60 ? String(t.prefix(60)) + "…" : t
    }

    static func shortTitle(_ title: String) -> String {
        let t = title.components(separatedBy: " - ").first?.trimmingCharacters(in: .whitespaces) ?? title
        guard !t.isEmpty else { return "open" }
        return t.count > 40 ? String(t.prefix(40)) + "…" : t
    }

    public static func urlFor(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("http://") || t.hasPrefix("https://") { return t }
        if !t.contains(" "), t.contains("."), t.split(separator: ".").last.map({ $0.count >= 2 && $0.allSatisfy(\.isLetter) }) == true { return "https://\(t)" }
        let q = t.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? t
        return "https://www.google.com/search?q=\(q)"
    }

    static func fail(_ error: any Error) -> ToolResult {
        switch error as? BridgeError {
        case .notConnected?: .fail("Chrome isn't connected in that profile. Settings → Chrome.")
        case .timeout?: .fail("Chrome took too long to answer.")
        case .remote(let p)?: .fail(p.code == "BLOCKED" ? "Chrome doesn't let extensions read this page." : p.message)
        default: .fail("Chrome didn't respond.")
        }
    }
}
