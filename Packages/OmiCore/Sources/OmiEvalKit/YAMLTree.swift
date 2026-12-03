import Foundation
import Yams

/// A YAML value kept as text (no implicit yes/on → bool coercion), with typed accessors.
public indirect enum YTree: Sendable, Equatable {
    public struct Pair: Sendable, Equatable {
        public let key: String
        public let value: YTree
    }

    case scalar(String)
    case seq([YTree])
    case map([Pair])

    public static func parse(_ yaml: String) throws -> YTree? {
        guard let node = try Yams.compose(yaml: yaml) else { return nil }
        return from(node)
    }

    static func from(_ node: Node) -> YTree {
        switch node {
        case .scalar(let s): return .scalar(s.string)
        case .mapping(let m): return .map(m.map { Pair(key: $0.key.scalar?.string ?? "", value: from($0.value)) })
        case .sequence(let s): return .seq(s.map(from))
        case .alias: return .scalar("")
        }
    }

    public subscript(key: String) -> YTree? {
        guard case .map(let pairs) = self else { return nil }
        return pairs.first { $0.key == key }?.value
    }

    public var pairs: [Pair] {
        if case .map(let p) = self { return p }
        return []
    }

    public var items: [YTree] {
        switch self {
        case .seq(let s): return s
        case .scalar(let s) where s.isEmpty: return []
        default: return [self]
        }
    }

    public var string: String? {
        if case .scalar(let s) = self { return s }
        return nil
    }

    public var strings: [String] { items.compactMap(\.string) }

    public var int: Int? { string.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) } }
    public var double: Double? { string.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) } }

    public var bool: Bool? {
        switch string?.lowercased() {
        case "true", "yes", "on", "1": return true
        case "false", "no", "off", "0": return false
        default: return nil
        }
    }

    public var isMap: Bool { if case .map = self { return true } else { return false } }

    /// Layered merge: later maps override earlier keys; a `+key` appends to a list, a `^key` puts its items first
    /// (first-match lists such as shell rules).
    public func merging(_ other: YTree) -> YTree {
        guard case .map(var mine) = self, case .map(let theirs) = other else { return other }
        for pair in theirs {
            if pair.key.hasPrefix("+") || pair.key.hasPrefix("^") {
                let key = String(pair.key.dropFirst())
                let existing = mine.first { $0.key == key }?.value.items ?? []
                mine.removeAll { $0.key == key }
                let items = pair.key.hasPrefix("^") ? pair.value.items + existing : existing + pair.value.items
                mine.append(Pair(key: key, value: .seq(items)))
            } else {
                mine.removeAll { $0.key == pair.key }
                mine.append(pair)
            }
        }
        return .map(mine)
    }
}
