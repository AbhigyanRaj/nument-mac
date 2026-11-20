import AppKit
import Foundation
import OmiBridge
import OmiFoundation

/// Chrome tools over the extension bridge (implementation.md Step 18.6–18.8).
public struct ChromeProfile: Sendable, Equatable {
    public var directory: String   // "Default", "Profile 1"
    public var name: String        // "Abhigyan", "Abhigyan (iiitd.ac.in)"
    public var email: String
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
        do {
            let opened = try await bridge.request("tabs.open", args: ["url": .string("https://www.youtube.com/results?search_query=\(q)")], profile: profile)
            let tab = opened["tabId"]?.intValue
            let tabArg: JSONValue = tab.map { .number(Double($0)) } ?? .null
            _ = try? await bridge.request("page.wait", args: ["tabId": tabArg, "selector": "ytd-video-renderer a#video-title", "timeoutMs": 8000], profile: profile)
            let snap = try await bridge.request("page.snapshot", args: ["tabId": tabArg, "maxElements": 120], profile: profile)
            let link = snap["elements"]?.arrayValue?.first { e in
                e["role"]?.stringValue == "link" && (e["name"]?.stringValue?.count ?? 0) > 12
                    && !(e["name"]?.stringValue?.lowercased().contains("sponsored") ?? false) && e["inViewport"]?.boolValue == true
            }
            guard let ref = link?["ref"]?.stringValue else { return .ok("Opened YouTube results for “\(query)”.", verified: false) }
            _ = try await bridge.request("page.act", args: ["tabId": tabArg, "actions": [["op": "click", "ref": .string(ref)]]], profile: profile)
            try? await Task.sleep(for: .seconds(2))
            let state = try? await bridge.request("media.control", args: ["tabId": tabArg, "op": "state"], profile: profile)
            let playing = state?["paused"]?.boolValue == false
            return .ok("Playing “\(link?["name"]?.stringValue ?? query)”.", verified: playing)
        } catch { return Self.fail(error) }
    }

    public func media(_ op: String, value: Double? = nil, profile: String? = nil) async -> ToolResult {
        var args: [String: JSONValue] = ["op": .string(op)]
        if let value { args["value"] = .number(value) }
        do { return .ok(op == "pause" ? "Paused." : "Done.", data: try await bridge.request("media.control", args: .object(args), profile: profile)) }
        catch { return Self.fail(error) }
    }

    static func urlFor(_ text: String) -> String {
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
