import Foundation

/// Fastest path first: everyday asks whose words carry a URL or free text the token rules can't hold
/// ("open nument.in in Chrome", "play lofi on YouTube", "google best biryani near me"). Matched with whole-utterance
/// regexes and run like a rule: no model call, ~0.2 s. Anything with a second clause ("and tell me…") is left to the agent.
enum FastPath {
    private static let browser = #"(?:\s+(?:in|on|using)\s+(?:google\s+)?(?:chrome|the\s+browser|browser))?"#
    private static let lead = #"^(?:(?:hey|ok|okay)\s+)?(?:omi[,\s]+)?(?:(?:please|can you|could you|just)\s+)?"#
    private static let tail = #"(?:\s+(?:please|for me|now))?[.!?]*$"#

    private static let rules: [(id: String, tool: String, slot: String, regex: NSRegularExpression)] = [
        ("fast.open_site", "web.open_or_search", "query",
         lead + #"(?:open|go to|visit|launch|load)\s+(?:up\s+)?(?:the\s+)?(?:website\s+|site\s+)?(?<v>(?:https?://)?[a-z0-9-]+(?:\.[a-z0-9-]+)*\.[a-z]{2,}(?:/\S*)?)"# + browser + tail),
        ("fast.youtube", "youtube.play", "query",
         lead + #"(?:play|put on)\s+(?<v>.{2,80}?)\s+on\s+youtube"# + tail),
        ("fast.search", "web.open_or_search", "query",
         lead + #"(?:google|search google for|search the web for|search for|look up)\s+(?<v>.{2,100}?)(?:\s+on\s+google)?"# + browser + tail),
    ].map { ($0.0, $0.1, $0.2, try! NSRegularExpression(pattern: $0.3, options: [.caseInsensitive])) }

    /// Clauses that turn a quick action into a task for the agent.
    private static let compound = try! NSRegularExpression(
        pattern: #"\b(?:and|then|tell me|what|which|how|who|why|summari[sz]e|read|send|reply|answer)\b"#, options: [.caseInsensitive])

    /// "open the OmiTest/r1 folder in Finder", "show my downloads folder": only when the folder really exists.
    private static let folderRule = try! NSRegularExpression(
        pattern: lead + #"(?:open|show|reveal)\s+(?:up\s+)?(?:the\s+|my\s+)?(?<v>[\w~./ -]{1,80}?)\s+folder(?:\s+in\s+(?:the\s+)?finder)?"# + tail,
        options: [.caseInsensitive])

    /// "open downloads", "show my desktop", "downloads kholo": the home folders everyone has, no "folder" needed.
    private static let homeFolderRule = try! NSRegularExpression(
        pattern: lead + #"(?:(?:open|show|reveal)\s+(?:up\s+)?(?:the\s+|my\s+)?(?<a>downloads|desktop|documents|pictures|home)(?:\s+folder)?(?:\s+in\s+(?:the\s+)?finder)?|(?:mera\s+|meri\s+)?(?<b>downloads|desktop|documents|pictures)(?:\s+folder)?\s+(?:kholo|khol\s+do|open\s+karo|open\s+kar\s+do|dikhao))"# + tail,
        options: [.caseInsensitive])

    static func folderPath(_ name: String, home: String = NSHomeDirectory()) -> String? {
        var n = name.trimmingCharacters(in: .whitespaces)
        if n.hasPrefix("~/") { n = String(n.dropFirst(2)) }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let candidates = n.hasPrefix("/") ? [n] : [n, "Desktop/" + n, "Documents/" + n, n.capitalized].map { (home as NSString).appendingPathComponent($0) }
        return candidates.first { fm.fileExists(atPath: $0, isDirectory: &isDir) && isDir.boolValue }
    }

    static func match(_ utterance: String) -> RuleMatch? {
        let text = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 140 else { return nil }
        let full = NSRange(location: 0, length: (text as NSString).length)
        if let m = folderRule.firstMatch(in: text, range: full),
           compound.firstMatch(in: text, range: full) == nil,
           let path = folderPath((text as NSString).substring(with: m.range(withName: "v"))) {
            return RuleMatch(ruleID: "fast.open_folder", tool: "files.open", args: ["path": path], reply: "Opened.", language: .en, slots: [:])
        }
        if let m = homeFolderRule.firstMatch(in: text, range: full) {
            let ns = text as NSString
            let r = m.range(withName: "a").location != NSNotFound ? m.range(withName: "a") : m.range(withName: "b")
            let name = ns.substring(with: r).lowercased()
            let path = name == "home" ? NSHomeDirectory() : (NSHomeDirectory() as NSString).appendingPathComponent(name.capitalized)
            return RuleMatch(ruleID: "fast.open_folder", tool: "files.open", args: ["path": path], reply: "Opened.", language: .en, slots: [:])
        }
        let ns = text as NSString
        for r in rules {
            guard let m = r.regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { continue }
            let v = ns.substring(with: m.range(withName: "v")).trimmingCharacters(in: .whitespaces)
            // A search or video query that hides a second request ("search X and tell me Y") is the agent's job.
            if r.id != "fast.open_site", compound.firstMatch(in: v, range: NSRange(location: 0, length: (v as NSString).length)) != nil { return nil }
            let reply = r.id == "fast.open_site" ? "Opened." : r.id == "fast.search" ? "Searched." : ""
            return RuleMatch(ruleID: r.id, tool: r.tool, args: [r.slot: v], reply: reply, language: .en, slots: [:])
        }
        return nil
    }
}
