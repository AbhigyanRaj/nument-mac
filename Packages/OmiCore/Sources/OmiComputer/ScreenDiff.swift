import CoreGraphics
import Foundation

// UFO2-style perception helpers: stable element ids across snapshots, compact diffs for the planner, local batch
// preconditions and end-state verification. All pure (no AX calls), so they are unit tested directly.

// MARK: Stable ids

/// Gives the elements of a fresh snapshot the ids they had in the previous one, so ids the planner already saw keep
/// naming the same control after an action (AX ids are otherwise positional and shift when the tree changes).
public enum ElementMatcher {
    /// Frame bucket that tolerates sub-point jitter.
    static func cell(_ f: CGRect?) -> [Int]? {
        guard let f else { return nil }
        return [Int((f.minX / 3).rounded()), Int((f.minY / 3).rounded()), Int((f.width / 3).rounded()), Int((f.height / 3).rounded())]
    }

    struct Key: Hashable {
        var role: String
        var label: String
        var context: String
        var cell: [Int]?
    }

    static func key(_ e: UIElement, frame: Bool) -> Key {
        Key(role: e.role, label: TargetDescriptor.norm(e.label), context: TargetDescriptor.norm(e.context), cell: frame ? cell(e.frame) : nil)
    }

    /// Re-ids `new` against `previous`. Matching, strongest first: same role + label + context + frame; same role +
    /// label + context (moved); same role + frame (label changed, e.g. Calculator's "All Clear" → "Clear").
    /// Unmatched elements get fresh ids above every id already used. Returns the elements and old id → new id.
    public static func reconcile(_ new: [UIElement], previous: [UIElement], prefix: String = "a") -> (elements: [UIElement], renames: [String: String]) {
        var assigned = [String?](repeating: nil, count: new.count)
        var usedPrev = Set<Int>()

        func pass(_ makeKey: (UIElement) -> Key?) {
            var prevIndex: [Key: [Int]] = [:]
            for (j, p) in previous.enumerated() where !usedPrev.contains(j) {
                if let k = makeKey(p) { prevIndex[k, default: []].append(j) }
            }
            var newIndex: [Key: [Int]] = [:]
            for (i, e) in new.enumerated() where assigned[i] == nil {
                if let k = makeKey(e) { newIndex[k, default: []].append(i) }
            }
            for (k, newIs) in newIndex {
                guard let prevJs = prevIndex[k] else { continue }
                // Same multiplicity on both sides: pair in reading order. Otherwise only an unambiguous 1:1 pairs.
                guard prevJs.count == newIs.count else { continue }
                for (i, j) in zip(newIs, prevJs) {
                    assigned[i] = previous[j].id
                    usedPrev.insert(j)
                }
            }
        }
        pass { key($0, frame: true) }
        pass { key($0, frame: false) }
        pass { e in cell(e.frame).map { Key(role: e.role, label: "", context: "", cell: $0) } }

        var next = (previous.compactMap { numericSuffix($0.id, prefix: prefix) }.max() ?? 0) + 1
        var out = new
        var renames: [String: String] = [:]
        for i in out.indices {
            let id: String
            if let a = assigned[i] { id = a } else { id = "\(prefix)\(next)"; next += 1 }
            if out[i].id != id { renames[out[i].id] = id }
            out[i].id = id
        }
        return (out, renames)
    }

    static func numericSuffix(_ id: String, prefix: String) -> Int? {
        guard id.hasPrefix(prefix) else { return nil }
        return Int(id.dropFirst(prefix.count))
    }
}

// MARK: Diff

/// What changed between two snapshots of the same window (elements matched by id after `ElementMatcher`).
public struct ScreenDiff: Sendable, Equatable {
    public struct Change: Sendable, Equatable {
        public var before: UIElement
        public var after: UIElement
    }

    public var added: [UIElement] = []
    public var removed: [UIElement] = []
    public var changed: [Change] = []
    public var textsAdded: [String] = []
    public var textsRemoved: [String] = []
    /// App, window title or URL differ: the planner should get a full snapshot instead.
    public var windowChanged = false
    /// Elements in the new snapshot (to judge whether a diff is worth sending).
    public var total = 0

    public var isEmpty: Bool { added.isEmpty && removed.isEmpty && changed.isEmpty && textsAdded.isEmpty && textsRemoved.isEmpty }
    public var size: Int { added.count + removed.count + changed.count + textsAdded.count + textsRemoved.count }

    /// A diff pays off when the window is the same and less than half of it changed.
    public var worthSending: Bool { !windowChanged && size <= max(8, total / 2) }

    public static func between(_ old: Observation, _ new: Observation) -> ScreenDiff {
        var d = ScreenDiff()
        d.total = new.elements.count
        d.windowChanged = old.app != new.app || old.pid != new.pid || (old.windowTitle ?? "") != (new.windowTitle ?? "")
            || (old.url ?? "") != (new.url ?? "") || old.layer != new.layer
        let oldByID = Dictionary(old.elements.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let newIDs = Set(new.elements.map(\.id))
        for e in new.elements {
            guard let o = oldByID[e.id] else { d.added.append(e); continue }
            if o.role != e.role || o.label != e.label || (o.value ?? "") != (e.value ?? "") || stateSet(o) != stateSet(e) || o.options != e.options {
                d.changed.append(Change(before: o, after: e))
            }
        }
        d.removed = old.elements.filter { !newIDs.contains($0.id) }
        let oldTexts = Set(old.texts.map(\.text)), newTexts = Set(new.texts.map(\.text))
        var seen = Set<String>()
        d.textsAdded = new.texts.map(\.text).filter { !oldTexts.contains($0) && seen.insert($0).inserted }
        seen = []
        d.textsRemoved = old.texts.map(\.text).filter { !newTexts.contains($0) && seen.insert($0).inserted }
        return d
    }

    /// Focus moves on every click; it only matters for fields.
    static func stateSet(_ e: UIElement) -> Set<String> {
        var s = Set(e.states)
        if !e.isEditable { s.remove("focused") }
        return s
    }

    /// Compact text for the planner: header with the focused window, then one line per change.
    public func render(header obs: Observation, maxChars: Int = 6_000) -> String {
        var lines = [Self.header(obs)]
        if isEmpty {
            lines.append("No visible change since your last look.")
            return lines.joined(separator: "\n")
        }
        lines.append("Changes since your last look (ids you saw before still work):")
        var used = lines.reduce(0) { $0 + $1.count + 1 }
        var body: [String] = []
        for c in changed {
            var l = "~ " + Observation.renderElement(c.after, indent: false)
            var was: [String] = []
            if c.before.label != c.after.label { was.append("label \"\(c.before.label.prefix(60))\"") }
            if (c.before.value ?? "") != (c.after.value ?? "") { was.append("value \"\((c.before.value ?? "").prefix(60))\"") }
            let lost = Self.stateSet(c.before).subtracting(Self.stateSet(c.after))
            if !lost.isEmpty { was.append(lost.sorted().joined(separator: ",")) }
            if !was.isEmpty { l += " (was " + was.joined(separator: "; ") + ")" }
            body.append(l)
        }
        for e in added { body.append("+ " + Observation.renderElement(e, indent: false) + (e.context.map { " in \"\($0.prefix(50))\"" } ?? "")) }
        for e in removed { body.append("- \(e.id) \(e.role) \"\(e.label.prefix(60))\"") }
        for t in textsAdded { body.append("+ text \"\(t.prefix(160))\"") }
        for t in textsRemoved { body.append("- text \"\(t.prefix(80))\"") }
        for l in body {
            if used + l.count > maxChars { lines.append("… (more changes not shown)"); break }
            lines.append(l)
            used += l.count + 1
        }
        return lines.joined(separator: "\n")
    }

    static func header(_ obs: Observation) -> String {
        var head = "[\(obs.layer.rawValue)] \(obs.app)"
        if let t = obs.windowTitle, !t.isEmpty { head += " · window \"\(t.prefix(90))\"" }
        if let u = obs.url { head += " · \(u.prefix(120))" }
        if let focused = obs.elements.first(where: { $0.states.contains("focused") && $0.isEditable }) {
            head += " · focus \(focused.id)"
        }
        return head
    }
}

// MARK: Batch preconditions

/// Checked locally before each action of a multi-action batch once the screen may have changed: the target must
/// still be there with the same role and label, and the window must be the one the plan was made for.
public enum BatchGuard {
    public enum Verdict: Sendable, Equatable {
        /// Go ahead, acting on this (fresh) element; the action's id may have been rewritten to it.
        case proceed(ComputerAction, UIElement?)
        case stop(String)
    }

    /// `planned` is the target as the planner saw it; `planObs` the observation it planned on; `now` a fresh look.
    public static func check(_ action: ComputerAction, planned: UIElement?, planObs: Observation, now: Observation) -> Verdict {
        if planObs.layer != now.layer { return .stop("the view changed") }
        if planObs.app != now.app || (planObs.pid != nil && now.pid != nil && planObs.pid != now.pid) {
            return .stop("another app came to the front")
        }
        if (planObs.windowTitle ?? "") != (now.windowTitle ?? "") {
            return .stop("the window changed to \"\((now.windowTitle ?? "untitled").prefix(50))\"")
        }
        if let u = planObs.url, let v = now.url, u != v { return .stop("the page changed") }
        guard let planned, let id = action.id else { return .proceed(action, nil) }
        var fresh = now.element(id)
        if let f = fresh, !sameControl(planned, f) { fresh = nil }
        if fresh == nil, let resolved = planned.descriptor.resolve(in: now.elements) { fresh = resolved }
        guard let el = fresh else { return .stop("\(planned.role) \"\(planned.label.prefix(40))\" is no longer on screen") }
        if el.states.contains("disabled"), !planned.states.contains("disabled") {
            return .stop("\(el.role) \"\(el.label.prefix(40))\" is now disabled")
        }
        var a = action
        a.id = el.id
        return .proceed(a, el)
    }

    static func sameControl(_ a: UIElement, _ b: UIElement) -> Bool {
        a.role == b.role && TargetDescriptor.norm(a.label) == TargetDescriptor.norm(b.label)
    }

    /// After this action the next one needs a fresh look (and a precondition check) before it runs.
    public static func needsRecheck(_ a: ComputerAction, _ el: UIElement?) -> Bool { ComputerAgent.endsBatch(a, el) }

    /// Actions after which the rest of the batch is dropped even if preconditions would hold: the screen is
    /// different in kind (another app or page, a context menu) or coordinates went stale.
    public static func hardStop(_ a: ComputerAction) -> Bool {
        switch a.op {
        case .openApp, .openURL, .clickPoint, .rightClick, .doubleClick, .menu: return true
        default: return false
        }
    }
}

// MARK: Verification

/// What the planner expects on screen after its batch ("the display shows 42").
public struct PlanExpectation: Sendable, Equatable, Codable {
    /// Element whose value or label should hold `text` (nil → anywhere on screen).
    public var id: String?
    public var text: String

    public init(id: String? = nil, text: String) {
        self.id = id
        self.text = text
    }
}

public struct VerificationResult: Sendable, Equatable {
    public var ok: Bool
    /// What the screen actually shows there (the element's value or label, or the matching text line).
    public var observed: String?
    public var source: String

    public init(ok: Bool, observed: String?, source: String) {
        self.ok = ok
        self.observed = observed
        self.source = source
    }

    /// History line for the planner.
    public var line: String {
        if ok { return "verified: \(source) shows \"\((observed ?? "").prefix(80))\"" }
        if let observed { return "expected result not seen: \(source) shows \"\(observed.prefix(80))\"" }
        return "expected result not seen on screen"
    }
}

public enum Verifier {
    static let invisibles: [String] = ["\u{200E}", "\u{200F}", "\u{202A}", "\u{202C}", "\u{2066}", "\u{2069}"]

    /// Drops invisible direction marks (Calculator wraps its display in them), thousands separators and Unicode minus.
    static func strip(_ s: String) -> String {
        var t = s.lowercased()
        for ch in invisibles + [",", "\u{00A0}"] { t = t.replacingOccurrences(of: ch, with: ch == "\u{00A0}" ? " " : "") }
        return t.replacingOccurrences(of: "\u{2212}", with: "-")
    }

    /// Normalizes for comparison: `strip` plus no spaces.
    static func norm(_ s: String) -> String { strip(s).replacingOccurrences(of: " ", with: "") }

    static func holds(_ shown: String, _ want: String) -> Bool {
        let s = norm(shown), w = norm(want)
        guard !w.isEmpty else { return !s.isEmpty }
        if s == w { return true }
        // Numbers must match whole ("42" is not "142"); words may be contained.
        if let wn = Double(w) {
            if let sn = Double(s) { return abs(sn - wn) < 1e-9 }
            // "Result: 42" → the number tokens of the line.
            let tokens = strip(shown).split { !($0.isNumber || $0 == "." || $0 == "-") }
            return tokens.contains { Double($0).map { abs($0 - wn) < 1e-9 } ?? false }
        }
        return s.contains(w)
    }

    /// Controls whose label is their name, not a result (Calculator's "1" key must not verify "1").
    static let controlRoles: Set<String> = ["button", "menuitem", "tab", "checkbox", "radio", "switch", "link", "slider"]

    public static func check(_ e: PlanExpectation, in obs: Observation, ocr: [String] = []) -> VerificationResult {
        if let id = e.id, let el = obs.element(id) {
            let shown = [el.value, controlRoles.contains(el.role) ? nil : el.label].compactMap { $0 }.filter { !$0.isEmpty }
            if let hit = shown.first(where: { holds($0, e.text) }) { return VerificationResult(ok: true, observed: hit, source: "\(el.role) \(el.id)") }
            // A display that exposes its number as a child text (Calculator) is not an element: search the texts too.
            if let t = obs.texts.first(where: { holds($0.text, e.text) }) { return VerificationResult(ok: true, observed: t.text, source: "screen") }
            if let line = ocr.first(where: { holds($0, e.text) }) { return VerificationResult(ok: true, observed: line, source: "screen (read from pixels)") }
            return VerificationResult(ok: false, observed: shown.first ?? "", source: "\(el.role) \(el.id)")
        }
        for el in obs.elements {
            if let v = el.value, holds(v, e.text) { return VerificationResult(ok: true, observed: v, source: "\(el.role) \(el.id)") }
        }
        if let t = obs.texts.first(where: { holds($0.text, e.text) }) { return VerificationResult(ok: true, observed: t.text, source: "screen") }
        for el in obs.elements where !controlRoles.contains(el.role) && holds(el.label, e.text) { return VerificationResult(ok: true, observed: el.label, source: "\(el.role) \(el.id)") }
        if let line = ocr.first(where: { holds($0, e.text) }) { return VerificationResult(ok: true, observed: line, source: "screen (read from pixels)") }
        return VerificationResult(ok: false, observed: nil, source: "screen")
    }

    /// The owner-facing done line, with the value the screen really shows when the planner's line doesn't say it.
    public static func doneMessage(_ planned: String, verified: VerificationResult?) -> String {
        let base = planned.isEmpty ? "Done." : planned
        guard let v = verified, v.ok, let shown = v.observed?.trimmingCharacters(in: .whitespacesAndNewlines), !shown.isEmpty else { return base }
        let clean = shown.filter { !invisibles.contains(String($0)) }
        if norm(base).contains(norm(clean)) { return base }
        let sep = base.hasSuffix(".") || base.hasSuffix("!") ? " " : ". "
        return base + sep + "The screen shows \(clean.prefix(80))."
    }
}

// MARK: Thin AX trees

extension Observation {
    /// Interactive elements that are not window controls (close / minimize / zoom / full screen).
    public var contentElementCount: Int { elements.filter { !$0.states.contains("window-control") }.count }

    /// The accessibility view shows too little to act on (canvas, game, custom-drawn or Electron-without-AX apps):
    /// only then is a screenshot worth its cost.
    public var isThinAX: Bool {
        guard layer == .ax else { return false }
        let content = contentElementCount
        if content < 3 { return true }
        // A big window with a handful of controls and no text is almost always custom drawn.
        if let f = windowFrame, f.width * f.height > 600 * 400, content < 6, texts.count < 2 { return true }
        return false
    }
}
