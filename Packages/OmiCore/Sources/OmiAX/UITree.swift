import Foundation

/// Read-only view of a UI tree node, so app drivers can be tested against fake trees.
public protocol UITreeNode: Sendable {
    var role: String? { get }
    var subrole: String? { get }
    var title: String? { get }
    var desc: String? { get }
    var identifier: String? { get }
    var value: String? { get }
    var placeholder: String? { get }
    var nodeChildren: [any UITreeNode] { get }
    /// Action names, including custom ones ("Name:Read\nTarget:…" in Catalyst apps).
    var nodeActions: [String] { get }
}

extension AXNode: UITreeNode {
    public var placeholder: String? { attr("AXPlaceholderValue") }
    public var nodeChildren: [any UITreeNode] { children }
    public var nodeActions: [String] { actions }
}

public extension UITreeNode {
    /// All text in this subtree (titles, descriptions, values) in document order.
    func texts(maxNodes: Int = 200) -> [String] {
        var out: [String] = []
        var stack: [any UITreeNode] = [self]
        var seen = 0
        while let n = stack.popLast(), seen < maxNodes {
            seen += 1
            for t in [n.title, n.value, n.desc] { if let t, !t.isEmpty, !out.contains(t) { out.append(t) } }
            stack.append(contentsOf: n.nodeChildren.reversed())
        }
        return out
    }

    func first(maxNodes: Int = 5_000, where match: (any UITreeNode) -> Bool) -> (any UITreeNode)? {
        var stack: [any UITreeNode] = [self]
        var seen = 0
        while let n = stack.popLast(), seen < maxNodes {
            seen += 1
            if match(n) { return n }
            stack.append(contentsOf: n.nodeChildren.reversed())
        }
        return nil
    }

    func all(maxNodes: Int = 5_000, where match: (any UITreeNode) -> Bool) -> [any UITreeNode] {
        var out: [any UITreeNode] = []
        var stack: [any UITreeNode] = [self]
        var seen = 0
        while let n = stack.popLast(), seen < maxNodes {
            seen += 1
            if match(n) { out.append(n) }
            stack.append(contentsOf: n.nodeChildren.reversed())
        }
        return out
    }

    /// Case-insensitive "any of these words" check across title/desc/identifier/placeholder.
    func mentions(_ words: [String]) -> Bool {
        let hay = [title, desc, identifier, placeholder].compactMap { $0?.lowercased() }.joined(separator: " ")
        return words.contains { hay.contains($0.lowercased()) }
    }
}

/// In-memory tree for tests.
public struct FakeNode: UITreeNode {
    public var role: String?
    public var subrole: String?
    public var title: String?
    public var desc: String?
    public var identifier: String?
    public var value: String?
    public var placeholder: String?
    public var kids: [FakeNode]
    public var actions: [String]
    public var nodeChildren: [any UITreeNode] { kids }
    public var nodeActions: [String] { actions }
    public init(_ role: String, title: String? = nil, desc: String? = nil, id: String? = nil, value: String? = nil,
                placeholder: String? = nil, subrole: String? = nil, actions: [String] = [], _ kids: [FakeNode] = []) {
        self.role = role; self.title = title; self.desc = desc; self.identifier = id; self.value = value
        self.placeholder = placeholder; self.subrole = subrole; self.actions = actions; self.kids = kids
    }
}
