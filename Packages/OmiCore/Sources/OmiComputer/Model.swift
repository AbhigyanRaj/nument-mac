import CoreGraphics
import Foundation

/// How the agent sees the target, cheapest first.
public enum PerceptionLayer: String, Codable, Sendable, CaseIterable, Comparable {
    /// Chrome tab through the Omi extension: DOM-derived elements with stable refs.
    case dom
    /// Native app: the Accessibility tree of the front window.
    case ax
    /// Window screenshot with a Set-of-Marks overlay, read by a cheap vision model.
    case vision
    /// Gemini computer-use model on raw screenshots (hard screens: canvas apps, no AX).
    case cua
    /// On-device text recognition (Apple Vision) on a window screenshot: `screen.read` only, free and private.
    case ocr

    var rank: Int { Self.allCases.firstIndex(of: self) ?? 0 }
    public static func < (a: PerceptionLayer, b: PerceptionLayer) -> Bool { a.rank < b.rank }
}

/// One element the planner can target. Frames are global screen points (top-left origin, CGEvent space).
public struct UIElement: Sendable, Equatable, Codable {
    public var id: String
    /// Normalized role: button, link, textbox, textarea, checkbox, radio, combobox, listbox, option, menuitem, tab,
    /// slider, switch, row, cell, text, heading, image, other.
    public var role: String
    public var label: String
    public var value: String?
    /// Question / group title the element belongs to ("Year of study").
    public var context: String?
    public var options: [String]?
    public var states: [String]
    public var frame: CGRect?
    public var inViewport: Bool
    /// Password, one-time code or card field: never typed into.
    public var secure: Bool
    /// The page itself flagged it (submit/pay/delete words).
    public var risky: Bool
    public var required: Bool
    /// Reading-order key (document y for DOM, frame minY for AX).
    public var order: Double

    public init(
        id: String, role: String, label: String, value: String? = nil, context: String? = nil, options: [String]? = nil,
        states: [String] = [], frame: CGRect? = nil, inViewport: Bool = true, secure: Bool = false, risky: Bool = false,
        required: Bool = false, order: Double = 0
    ) {
        self.id = id
        self.role = role
        self.label = label
        self.value = value
        self.context = context
        self.options = options
        self.states = states
        self.frame = frame
        self.inViewport = inViewport
        self.secure = secure
        self.risky = risky
        self.required = required
        self.order = order
    }

    public var isChecked: Bool { states.contains("checked") || states.contains("selected") }
    public var isEditable: Bool { ["textbox", "textarea", "combobox", "searchbox"].contains(role) }

    /// A selector that survives a reload (no ids, no coordinates): role + label + question context.
    public var descriptor: TargetDescriptor { TargetDescriptor(role: role, label: label, context: context) }
}

/// What a cached skill step targets (Step 5: selectors/labels, not coordinates).
public struct TargetDescriptor: Sendable, Equatable, Codable, Hashable {
    public var role: String
    public var label: String
    public var context: String?

    public init(role: String, label: String, context: String? = nil) {
        self.role = role
        self.label = label
        self.context = context
    }

    static func norm(_ s: String?) -> String {
        (s ?? "").lowercased().replacingOccurrences(of: "*", with: "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Finds the element this descriptor names in a new observation (role and label must match; context breaks ties).
    public func resolve(in elements: [UIElement]) -> UIElement? {
        let label = Self.norm(label), ctx = Self.norm(context)
        let sameRole = elements.filter { $0.role == role && Self.norm($0.label) == label }
        if sameRole.count == 1 { return sameRole[0] }
        if let exact = sameRole.first(where: { Self.norm($0.context) == ctx }) { return exact }
        return sameRole.isEmpty ? nil : (ctx.isEmpty ? sameRole[0] : nil)
    }
}

/// A non-interactive text line on screen (question titles, errors, confirmations).
public struct ScreenText: Sendable, Equatable, Codable {
    public var text: String
    public var heading: Bool
    public var alert: Bool
    public var inViewport: Bool
    public var order: Double

    public init(_ text: String, heading: Bool = false, alert: Bool = false, inViewport: Bool = true, order: Double = 0) {
        self.text = text
        self.heading = heading
        self.alert = alert
        self.inViewport = inViewport
        self.order = order
    }
}

/// A captured window image (JPEG/PNG bytes) and where it sits on screen.
public struct Screenshot: Sendable, Equatable {
    public var data: Data
    public var mimeType: String
    /// Image size in pixels.
    public var pixelSize: CGSize
    /// The captured window's frame in screen points.
    public var frame: CGRect

    public init(data: Data, mimeType: String, pixelSize: CGSize, frame: CGRect) {
        self.data = data
        self.mimeType = mimeType
        self.pixelSize = pixelSize
        self.frame = frame
    }
}

/// One perception of the target.
public struct Observation: Sendable {
    public var layer: PerceptionLayer
    public var app: String
    public var bundleID: String?
    public var pid: pid_t?
    public var windowTitle: String?
    public var url: String?
    public var windowFrame: CGRect?
    public var elements: [UIElement]
    public var texts: [ScreenText]
    public var screenshot: Screenshot?
    /// Set-of-Marks: mark id → the element it boxes (vision layer).
    public var marks: [String: UIElement]
    public var perceiveMs: Int
    public var truncated: Bool
    /// Page scroll position and height (DOM), for "more below" hints.
    public var scroll: (y: Double, height: Double, viewport: Double)?

    public init(
        layer: PerceptionLayer, app: String, bundleID: String? = nil, pid: pid_t? = nil, windowTitle: String? = nil, url: String? = nil,
        windowFrame: CGRect? = nil, elements: [UIElement] = [], texts: [ScreenText] = [], screenshot: Screenshot? = nil,
        marks: [String: UIElement] = [:], perceiveMs: Int = 0, truncated: Bool = false
    ) {
        self.layer = layer
        self.app = app
        self.bundleID = bundleID
        self.pid = pid
        self.windowTitle = windowTitle
        self.url = url
        self.windowFrame = windowFrame
        self.elements = elements
        self.texts = texts
        self.screenshot = screenshot
        self.marks = marks
        self.perceiveMs = perceiveMs
        self.truncated = truncated
    }

    public func element(_ id: String) -> UIElement? { elements.first { $0.id == id } ?? marks[id] }

    /// Cheap change detector: did anything the planner can see change?
    public var signature: Int {
        var h = Hasher()
        h.combine(url)
        h.combine(windowTitle)
        for e in elements {
            h.combine(e.id)
            h.combine(e.label)
            h.combine(e.value)
            h.combine(e.states)
        }
        for t in texts { h.combine(t.text) }
        return h.finalize()
    }

    /// The compact text the planner reads: header, then elements and text lines in reading order, grouped under their
    /// question context. ~25 tokens per element.
    public func render(maxChars: Int = 14_000) -> String {
        var lines: [String] = []
        var head = "[\(layer.rawValue)] \(app)"
        if let windowTitle, !windowTitle.isEmpty { head += " · \(windowTitle.prefix(90))" }
        if let url { head += " · \(url.prefix(120))" }
        lines.append(head)
        if let s = scroll, s.height > s.viewport + 4 {
            let below = max(0, s.height - s.y - s.viewport)
            lines.append("(page scrolled \(Int(s.y)) of \(Int(s.height)) px; \(Int(below)) px more below. All fields are listed, offscreen ones too.)")
        }
        enum Item { case el(UIElement), text(ScreenText) }
        var items: [(Double, Int, Item)] = []
        for (i, e) in elements.enumerated() { items.append((e.order, i, .el(e))) }
        for (i, t) in texts.enumerated() { items.append((t.order, elements.count + i, .text(t))) }
        items.sort { ($0.0, $0.1) < ($1.0, $1.1) }
        var used = head.count
        var lastContext: String?
        var shownTexts = Set<String>()
        for (_, _, item) in items {
            var line: String
            switch item {
            case .text(let t):
                guard !shownTexts.contains(t.text) else { continue }
                // A question title is printed once as the group header of its inputs.
                if elements.contains(where: { $0.context == t.text }) { continue }
                shownTexts.insert(t.text)
                line = (t.alert ? "! " : t.heading ? "# " : "") + t.text
            case .el(let e):
                if let c = e.context, c != lastContext {
                    let req = elements.contains { $0.context == c && $0.required } ? " *required" : ""
                    let l = "## \(c)\(req)"
                    lines.append(l)
                    used += l.count + 1
                    shownTexts.insert(c)
                }
                lastContext = e.context
                line = Self.renderElement(e, indent: e.context != nil)
            }
            if used + line.count > maxChars {
                lines.append("… (more elements not shown)")
                break
            }
            lines.append(line)
            used += line.count + 1
        }
        return lines.joined(separator: "\n")
    }

    static func renderElement(_ e: UIElement, indent: Bool) -> String {
        var s = (indent ? "  " : "") + "\(e.id) \(e.role) \"\(e.label.prefix(100))\""
        if let v = e.value, !v.isEmpty { s += " = \"\(v.prefix(120))\"" } else if e.isEditable { s += " = \"\"" }
        let flags = e.states.filter { $0 != "focused" || e.isEditable }
        if !flags.isEmpty { s += " (\(flags.joined(separator: ",")))" }
        if e.required && e.context == nil { s += " *required" }
        if let o = e.options, !o.isEmpty { s += " options: " + o.prefix(25).joined(separator: " | ") }
        if e.secure { s += " [SECRET: never type]" }
        if e.risky { s += " [final action]" }
        if !e.inViewport { s += " (offscreen)" }
        return s
    }
}

/// One action the planner asks for. `id` names an element of the current observation.
public struct ComputerAction: Sendable, Equatable, Codable {
    public enum Op: String, Sendable, Codable, CaseIterable {
        case click, doubleClick = "double_click", rightClick = "right_click", type, select, check, scroll, key, wait
        case openApp = "open_app", openURL = "open_url", clickPoint = "click_point", hover
        /// A menu-bar command by path in `text`: "File > Export > PDF" (pressed through accessibility, no clicking).
        case menu
    }

    public var op: Op
    public var id: String?
    public var text: String?
    public var option: String?
    public var checked: Bool?
    public var direction: String?
    public var keys: String?
    public var enter: Bool?
    public var name: String?
    public var url: String?
    /// Normalized 0...1000 coordinates in the screenshot (vision `click_point`, CUA).
    public var x: Double?
    public var y: Double?
    public var ms: Int?

    public init(
        op: Op, id: String? = nil, text: String? = nil, option: String? = nil, checked: Bool? = nil, direction: String? = nil,
        keys: String? = nil, enter: Bool? = nil, name: String? = nil, url: String? = nil, x: Double? = nil, y: Double? = nil,
        ms: Int? = nil
    ) {
        self.op = op
        self.id = id
        self.text = text
        self.option = option
        self.checked = checked
        self.direction = direction
        self.keys = keys
        self.enter = enter
        self.name = name
        self.url = url
        self.x = x
        self.y = y
        self.ms = ms
    }

    /// Short line for history / audit ("type e12 \"Aarav\"").
    public var brief: String {
        var s = op.rawValue
        if let id { s += " \(id)" }
        if let text { s += " \"\(text.prefix(60))\"" }
        if let option { s += " → \(option)" }
        if let checked { s += checked ? " on" : " off" }
        if let direction { s += " \(direction)" }
        if let keys { s += " \(keys)" }
        if let name { s += " \(name)" }
        if let url { s += " \(url.prefix(80))" }
        if let x, let y { s += " @\(Int(x)),\(Int(y))" }
        if enter == true { s += " ⏎" }
        return s
    }

    /// True for actions that usually change what is on screen (the batch stops after them).
    public var changesScreen: Bool {
        switch op {
        case .click, .doubleClick, .rightClick, .openApp, .openURL, .clickPoint, .key, .menu: return true
        case .type: return enter == true
        default: return false
        }
    }
}

/// The planner's reply.
public struct PlannerOutput: Sendable, Equatable, Codable {
    public enum Status: String, Sendable, Codable {
        case `continue`, done, blocked
        case askOwner = "ask_owner"
        case needVision = "need_vision"
    }

    public var progress: String
    public var actions: [ComputerAction]
    public var status: Status
    public var message: String
    /// What the screen should show once the batch ran (checked locally, no model call).
    public var expect: PlanExpectation?

    public init(progress: String = "", actions: [ComputerAction] = [], status: Status = .continue, message: String = "",
                expect: PlanExpectation? = nil) {
        self.progress = progress
        self.actions = actions
        self.status = status
        self.message = message
        self.expect = expect
    }
}

/// Limits per `computer.do` task (defaults from the owner: 40 steps / 3 min / ₹2).
public struct ComputerLimits: Sendable, Equatable {
    public var maxSteps: Int
    public var maxDuration: Duration
    public var maxCostINR: Double
    /// Actions in one planner batch.
    public var maxBatch: Int
    /// Screen-changing actions (clicks, keys) chained in one batch, each after a local precondition check.
    public var maxChained: Int
    /// Owner confirmation window.
    public var confirmTimeout: Duration

    public init(maxSteps: Int = 40, maxDuration: Duration = .seconds(180), maxCostINR: Double = 2, maxBatch: Int = 12,
                confirmTimeout: Duration = .seconds(45), maxChained: Int = 5) {
        self.maxChained = maxChained
        self.maxSteps = maxSteps
        self.maxDuration = maxDuration
        self.maxCostINR = maxCostINR
        self.maxBatch = maxBatch
        self.confirmTimeout = confirmTimeout
    }
}

/// How a task ended.
public struct ComputerRunResult: Sendable, Equatable {
    public enum Status: String, Sendable, Equatable {
        case done, blocked, askOwner = "ask_owner", declined, cancelled, limit, failed
    }

    public var status: Status
    public var message: String
    public var steps: Int
    public var actions: Int
    public var costINR: Double
    public var wallMs: Int
    /// Highest layer used.
    public var layer: PerceptionLayer
    public var usedSkill: Bool
    /// Per-layer timings (perceive ms, plan ms) for the latency report.
    public var timings: [StepTiming]
    /// The end state read back from the screen after the last batch (e.g. Calculator's display "42"); nil when the
    /// run never checked one. Already folded into `message` for `.done`.
    public var verified: String?

    public init(status: Status, message: String, steps: Int = 0, actions: Int = 0, costINR: Double = 0, wallMs: Int = 0,
                layer: PerceptionLayer = .dom, usedSkill: Bool = false, timings: [StepTiming] = [], verified: String? = nil) {
        self.verified = verified
        self.status = status
        self.message = message
        self.steps = steps
        self.actions = actions
        self.costINR = costINR
        self.wallMs = wallMs
        self.layer = layer
        self.usedSkill = usedSkill
        self.timings = timings
    }
}

/// One planner round's timings.
public struct StepTiming: Sendable, Equatable, Codable {
    public var layer: PerceptionLayer
    public var perceiveMs: Int
    public var planMs: Int
    public var actMs: Int
    public var actions: Int
    public var costINR: Double
    public var model: String?

    public init(layer: PerceptionLayer, perceiveMs: Int, planMs: Int, actMs: Int, actions: Int, costINR: Double, model: String?) {
        self.layer = layer
        self.perceiveMs = perceiveMs
        self.planMs = planMs
        self.actMs = actMs
        self.actions = actions
        self.costINR = costINR
        self.model = model
    }
}

/// Which Chrome profile to drive (resolved by the tool layer from "college" / "personal").
public struct ChromeTarget: Sendable, Equatable {
    public var directory: String
    public var email: String
    public var name: String

    public init(directory: String, email: String, name: String) {
        self.directory = directory
        self.email = email
        self.name = name
    }
}
