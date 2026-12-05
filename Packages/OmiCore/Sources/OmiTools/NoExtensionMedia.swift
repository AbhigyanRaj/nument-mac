import AppKit
import Foundation

/// YouTube and media control without the Chrome extension: find the top video from YouTube's results page and open
/// its watch URL (YouTube autoplays it), and pause or resume through the system Play/Pause media key.
public enum NoExtensionMedia {
    public static func firstVideoID(inResultsHTML html: String) -> String? {
        guard let r = html.range(of: #""videoId":"([A-Za-z0-9_-]{11})""#, options: .regularExpression) else { return nil }
        return String(html[r].dropFirst(11).dropLast(1))
    }

    public static func playYouTube(_ query: String) async -> ToolResult {
        var c = URLComponents(string: "https://www.youtube.com/results")!
        c.queryItems = [URLQueryItem(name: "search_query", value: query)]
        guard let search = c.url else { return .fail("Couldn't build the YouTube search.") }
        var target = search
        var req = URLRequest(url: search, timeoutInterval: 6)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131 Safari/537.36",
                     forHTTPHeaderField: "User-Agent")
        req.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        if let (data, _) = try? await URLSession.shared.data(for: req), let html = String(data: data, encoding: .utf8),
           let id = firstVideoID(inResultsHTML: html) {
            target = URL(string: "https://www.youtube.com/watch?v=\(id)")!
        }
        let opened = await MainActor.run { () -> Bool in
            if let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
                NSWorkspace.shared.open([target], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
                return true
            }
            return NSWorkspace.shared.open(target)
        }
        guard opened else { return .fail("Couldn't open YouTube.") }
        return target == search
            ? .ok("Opened YouTube results for \(query).", verified: false)
            : .ok("Playing the top YouTube result for \(query).", verified: false)
    }

    /// Presses the system Play/Pause key (NX_KEYTYPE_PLAY = 16): the Mac's current media session toggles.
    @MainActor public static func pressPlayPause() -> ToolResult {
        func post(down: Bool) {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
            let data1 = (16 << 16) | ((down ? 0xa : 0xb) << 8)
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                               context: nil, subtype: 8, data1: data1, data2: -1)?.cgEvent?.post(tap: .cghidEventTap)
        }
        post(down: true); post(down: false)
        return .ok("Pressed play/pause.", verified: false)
    }
}
