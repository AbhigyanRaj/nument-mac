import AppKit
import ApplicationServices
import Foundation

/// Thin, safe helpers over the Accessibility API (implementation.md Step 16/20, OmiAX).
public struct AXNode: @unchecked Sendable {
    public let element: AXUIElement
    public init(_ e: AXUIElement) { element = e }

    public static func app(pid: pid_t) -> AXNode { AXNode(AXUIElementCreateApplication(pid)) }
    public static func app(bundleID: String) -> AXNode? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first.map { app(pid: $0.processIdentifier) }
    }
    public static var systemWide: AXNode { AXNode(AXUIElementCreateSystemWide()) }

    public func attr<T>(_ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &v) == .success else { return nil }
        return v as? T
    }
    public var role: String? { attr(kAXRoleAttribute) }
    public var subrole: String? { attr(kAXSubroleAttribute) }
    public var title: String? { attr(kAXTitleAttribute) }
    public var desc: String? { attr(kAXDescriptionAttribute) }
    public var identifier: String? { attr(kAXIdentifierAttribute) }
    public var value: String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &v) == .success, let v else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }
    public var children: [AXNode] { (attr(kAXChildrenAttribute) as [AXUIElement]?)?.map(AXNode.init) ?? [] }
    public var actions: [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }
    public var frame: CGRect? {
        guard let p: AXValue = attr(kAXPositionAttribute), let s: AXValue = attr(kAXSizeAttribute) else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        AXValueGetValue(p, .cgPoint, &pt); AXValueGetValue(s, .cgSize, &sz)
        return CGRect(origin: pt, size: sz)
    }

    @discardableResult public func press() -> Bool { AXUIElementPerformAction(element, kAXPressAction as CFString) == .success }
    @discardableResult public func setValue(_ s: String) -> Bool {
        AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, s as CFString) == .success
    }
    @discardableResult public func focus() -> Bool {
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
    }

    /// Depth-first search with a node budget.
    public func find(maxNodes: Int = 4_000, where match: (AXNode) -> Bool) -> AXNode? {
        var stack = [self], seen = 0
        while let n = stack.popLast(), seen < maxNodes {
            seen += 1
            if match(n) { return n }
            stack.append(contentsOf: n.children.reversed())
        }
        return nil
    }
    public func findAll(maxNodes: Int = 4_000, where match: (AXNode) -> Bool) -> [AXNode] {
        var out: [AXNode] = [], stack = [self], seen = 0
        while let n = stack.popLast(), seen < maxNodes {
            seen += 1
            if match(n) { out.append(n) }
            stack.append(contentsOf: n.children.reversed())
        }
        return out
    }

    /// Polls until a match appears (UI updates are async).
    public func waitFor(timeout: Duration = .seconds(3), where match: @escaping (AXNode) -> Bool) async -> AXNode? {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let n = find(where: match) { return n }
            try? await Task.sleep(for: .milliseconds(120))
        }
        return nil
    }
}

public enum AXDump {
    /// Text dump of an app's AX tree. Values are truncated to `maxValue` characters so personal content isn't captured.
    public static func dump(_ root: AXNode, maxDepth: Int = 25, maxNodes: Int = 3_000, maxValue: Int = 20) -> String {
        var lines: [String] = [], count = 0
        func clip(_ s: String?) -> String? {
            guard let s, !s.isEmpty else { return nil }
            let one = s.replacingOccurrences(of: "\n", with: " ")
            return one.count > maxValue ? String(one.prefix(maxValue)) + "…" : one
        }
        func walk(_ n: AXNode, _ depth: Int) {
            guard depth <= maxDepth, count < maxNodes else { return }
            count += 1
            var parts = [n.role ?? "?"]
            if let s = n.subrole { parts.append("sub=\(s)") }
            if let i = n.identifier { parts.append("id=\(i)") }
            if let t = clip(n.title) { parts.append("title=\"\(t)\"") }
            if let d = clip(n.desc) { parts.append("desc=\"\(d)\"") }
            if let v = clip(n.value) { parts.append("value=\"\(v)\"") }
            let acts = n.actions.filter { $0 != "AXShowMenu" && $0 != "AXScrollToVisible" }
            if !acts.isEmpty { parts.append("actions=\(acts.joined(separator: ","))") }
            if let f = n.frame { parts.append("frame=\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width))x\(Int(f.height))") }
            lines.append(String(repeating: "  ", count: depth) + parts.joined(separator: " "))
            for c in n.children { walk(c, depth + 1) }
        }
        walk(root, 0)
        return lines.joined(separator: "\n")
    }
}
