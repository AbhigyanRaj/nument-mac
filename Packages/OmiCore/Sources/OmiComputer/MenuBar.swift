import ApplicationServices
import Foundation
import OmiAX

/// Menu-bar commands through accessibility: "File > Export > PDF" is pressed directly, without opening menus or
/// moving any pointer. Works in the background for most native apps.
enum MenuBar {
    static func press(path: String, in app: AXNode) -> ActionOutcome {
        let parts = path.split(separator: ">").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !parts.isEmpty else { return .fail("menu needs a path like \"File > New\"") }
        guard let bar: AXUIElement = app.attr(kAXMenuBarAttribute) else { return .fail("this app has no menu bar") }
        var level = AXNode(bar).children
        var leaf: AXNode?
        for (i, part) in parts.enumerated() {
            guard let hit = match(part, in: level) else {
                let names = level.compactMap(\.title).filter { !$0.isEmpty && $0 != "Apple" }.prefix(30).joined(separator: ", ")
                return .fail("no menu item \"\(part)\"; this menu has: \(names)")
            }
            leaf = hit
            if i < parts.count - 1 { level = items(under: hit) }
        }
        guard let leaf else { return .fail("no menu item") }
        if let enabled: Bool = leaf.attr(kAXEnabledAttribute), !enabled { return .fail("\(parts.last ?? path) is greyed out right now") }
        return leaf.press() ? ActionOutcome(ok: true, detail: "chose \(parts.joined(separator: " > "))") : .fail("couldn't choose \(path)")
    }

    /// The items inside a menu-bar item or a submenu (its AXMenu's children).
    static func items(under node: AXNode) -> [AXNode] {
        node.children.flatMap { $0.role == "AXMenu" ? $0.children : [$0] }
    }

    /// Exact title, then prefix, then contains; ignores case, "…" and trailing dots.
    static func match(_ want: String, in nodes: [AXNode]) -> AXNode? {
        let titled = nodes.compactMap { n in n.title.map { (n, normalize($0)) } }.filter { !$0.1.isEmpty }
        let w = normalize(want)
        return titled.first { $0.1 == w }?.0 ?? titled.first { $0.1.hasPrefix(w) }?.0 ?? titled.first { $0.1.contains(w) }?.0
    }

    static func normalize(_ s: String) -> String {
        s.lowercased().replacingOccurrences(of: "…", with: "").replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespaces)
    }
}
