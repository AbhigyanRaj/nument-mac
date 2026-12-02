import AppKit
import ApplicationServices
import Foundation
import OmiAX
import OmiFoundation

/// Result of one action.
public struct ActionOutcome: Sendable, Equatable {
    public var ok: Bool
    public var detail: String
    public init(ok: Bool, detail: String = "") {
        self.ok = ok
        self.detail = detail
    }
    static let done = ActionOutcome(ok: true)
    static func fail(_ s: String) -> ActionOutcome { ActionOutcome(ok: false, detail: s) }
}

/// Runs actions (Step 2): DOM ops through the content script (batched in one round trip), AX actions (press, set
/// value, focus) for native apps, CGEvent mouse/keyboard as the fallback, all verified where the platform allows.
public struct ActionExecutor: Sendable {
    public var channel: (any PageChannel)?
    public var handles: AXHandleTable
    public var target: TargetApp?

    public init(channel: (any PageChannel)?, handles: AXHandleTable, target: TargetApp?) {
        self.channel = channel
        self.handles = handles
        self.target = target
    }

    /// DOM ops the content script can do itself.
    static func domOp(_ a: ComputerAction, element: UIElement?) -> [String: Any]? {
        guard let id = element?.id ?? a.id, id.hasPrefix("e") else {
            if a.op == .scroll, a.id == nil { return ["op": "scroll", "direction": a.direction ?? "down"] }
            if a.op == .key, let k = a.keys, let named = domKey(k) { return ["op": "press", "key": named] }
            return nil
        }
        switch a.op {
        case .click: return ["op": "click", "ref": id]
        case .hover: return ["op": "hover", "ref": id]
        case .type:
            return ["op": "type", "ref": id, "text": a.text ?? "", "clear": true, "enter": a.enter ?? false]
        case .select: return ["op": "select", "ref": id, "option": a.option ?? ""]
        case .check: return ["op": "check", "ref": id, "checked": a.checked ?? true]
        case .scroll: return ["op": "scroll", "ref": id]
        case .key:
            guard let k = a.keys, let named = domKey(k) else { return nil }
            return ["op": "press", "key": named, "ref": id]
        default: return nil
        }
    }

    /// Plain keys the page can receive as DOM events; combos go through CGEvent.
    static func domKey(_ k: String) -> String? {
        switch k.lowercased() {
        case "enter", "return": "Enter"
        case "tab": "Tab"
        case "escape", "esc": "Escape"
        case "down": "ArrowDown"
        case "up": "ArrowUp"
        default: nil
        }
    }

    /// Runs a run of DOM-able actions in one `page.act` call. Returns one outcome per action (fewer if it stopped early).
    /// Sent in chunks of `chunk` actions so "stop" lands within a few field fills (each chunk is one round trip).
    public func runDOM(_ items: [(ComputerAction, UIElement?)], chunk: Int = 4) async throws -> [ActionOutcome] {
        try await Self.waitForOwner()
        for (a, el) in items where el?.frame != nil {
            await Self.showCursor(a, element: el, obs: Observation(layer: .dom, app: "Chrome"))
        }
        guard let channel else { throw ComputerError.notConnected }
        let ops = items.compactMap { Self.domOp($0.0, element: $0.1) }
        guard ops.count == items.count else { throw ComputerError.unsupported("not a DOM batch") }
        var all: [DOMActResult.Item] = []
        var start = 0
        while start < ops.count {
            try Task.checkCancellation()
            let part = Array(ops[start..<min(start + chunk, ops.count)])
            let args = try JSONSerialization.data(withJSONObject: ["mode": "agent", "actions": part])
            let data = try await channel.call("page.act", args: args, timeout: .seconds(Double(8 + 2 * part.count)))
            let r = try JSONDecoder().decode(DOMActResult.self, from: data)
            all += r.results
            if r.results.count < part.count || r.results.contains(where: { !$0.ok }) { break }
            start += chunk
        }
        return all.map { item in
            if item.ok {
                var d = ""
                if let v = item.value { d = "now \"\(v.prefix(60))\"" }
                if let c = item.checked { d = c ? "now checked" : "now unchecked" }
                return ActionOutcome(ok: true, detail: d)
            }
            return .fail(item.error ?? item.code ?? "failed")
        }
    }

    public func navigate(_ url: String) async throws -> ActionOutcome {
        guard let channel else { throw ComputerError.notConnected }
        let args = try JSONSerialization.data(withJSONObject: ["url": url])
        _ = try await channel.call("tabs.navigate", args: args, timeout: .seconds(15))
        return ActionOutcome(ok: true, detail: "opened \(url.prefix(60))")
    }

    // MARK: Omi cursor and the owner

    /// The owner is using the mouse or keyboard: wait until they stop (Omi never fights them for the Mac).
    static func waitForOwner() async throws {
        guard OwnerInput.secondsSinceActivity() < 0.8 else { return }
        guard await OwnerInput.waitUntilIdle() else {
            throw ComputerError.unsupported("You're using the Mac, so I paused. Tell me when to carry on.")
        }
    }

    /// Glides the visible Omi cursor to the action's target before it runs.
    static func showCursor(_ a: ComputerAction, element: UIElement?, obs: Observation) async {
        let kind: CursorAction
        switch a.op {
        case .click, .doubleClick, .rightClick, .check, .select, .clickPoint: kind = .click
        case .type: kind = .type
        case .scroll: kind = .scroll
        case .hover: kind = .point
        default: return
        }
        var point = element?.frame.map(Geometry.center)
        if a.op == .clickPoint, let x = a.x, let y = a.y, let frame = obs.screenshot?.frame ?? obs.windowFrame {
            point = Geometry.screenPoint(normalizedX: x, y: y, in: frame)
        }
        if point == nil, kind == .scroll { point = obs.windowFrame.map(Geometry.center) }
        await OmiCursor.show(kind, at: point, label: element.map { String($0.label.prefix(28)) } ?? "Omi")
    }

    // MARK: AX + CGEvent

    func ensureFront() async {
        guard let target else { return }
        try? await AppTargeting.activate(target)
    }

    /// One action without the DOM: AX first, CGEvent fallback.
    public func runNative(_ a: ComputerAction, element: UIElement?, obs: Observation) async throws -> ActionOutcome {
        try Task.checkCancellation()
        try await Self.waitForOwner()
        let node = element.flatMap { handles.node($0.id) }
        await Self.showCursor(a, element: element, obs: obs)
        switch a.op {
        case .wait:
            try await Task.sleep(for: .milliseconds(min(max(a.ms ?? 500, 50), 5_000)))
            return .done
        case .openApp:
            let app = try await AppTargeting.open(a.name ?? "")
            return ActionOutcome(ok: true, detail: "\(app.name) is in front")
        case .menu:
            guard let target else { return .fail("no app") }
            return MenuBar.press(path: a.text ?? "", in: AXNode.app(pid: target.pid))
        case .openURL:
            if channel != nil { return try await navigate(a.url ?? "") }
            guard let u = a.url.flatMap(URL.init(string:)) else { return .fail("bad url") }
            NSWorkspace.shared.open(u)
            return ActionOutcome(ok: true, detail: "opened")
        case .key:
            await ensureFront()
            do { try InputSynth.key(a.keys ?? "") } catch { return .fail("unknown key \(a.keys ?? "")") }
            return .done
        case .clickPoint:
            guard let x = a.x, let y = a.y, let frame = obs.screenshot?.frame ?? obs.windowFrame else { return .fail("no screenshot to map the point") }
            await ensureFront()
            await InputSynth.click(at: Geometry.screenPoint(normalizedX: x, y: y, in: frame))
            return .done
        case .scroll:
            await ensureFront()
            let anchor = element?.frame.map(Geometry.center) ?? obs.windowFrame.map(Geometry.center) ?? .zero
            if let node, a.direction == nil {
                AXUIElementPerformAction(node.element, "AXScrollToVisible" as CFString)
                return .done
            }
            InputSynth.scroll(at: anchor, lines: a.direction == "up" ? -8 : 8)
            return .done
        case .click, .doubleClick, .rightClick, .hover:
            if a.op == .click, let node, node.actions.contains(kAXPressAction as String), node.press() { return .done }
            if a.op == .click, let node, element?.role == "row" || element?.role == "cell",
               AXUIElementSetAttributeValue(node.element, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success {
                return .done
            }
            guard let f = element?.frame else { return .fail("no position for \(a.id ?? "target")") }
            await ensureFront()
            let p = Geometry.center(f)
            switch a.op {
            case .hover: InputSynth.move(to: p)
            case .doubleClick: await InputSynth.click(at: p, count: 2)
            case .rightClick: await InputSynth.click(at: p, button: .right)
            default: await InputSynth.click(at: p)
            }
            return .done
        case .type:
            let text = a.text ?? ""
            if let node {
                node.focus()
                if node.setValue(text), (node.value ?? "") == text {
                    if a.enter == true { await ensureFront(); try InputSynth.key("enter") }
                    return ActionOutcome(ok: true, detail: "now \"\(text.prefix(60))\"")
                }
            }
            await ensureFront()
            if let f = element?.frame {
                await InputSynth.click(at: Geometry.center(f))
                try await Task.sleep(for: .milliseconds(60))
                try InputSynth.key("cmd+a")
            }
            try await InputSynth.type(text)
            if a.enter == true { try InputSynth.key("enter") }
            if let node, let v = node.value, !text.isEmpty, !v.contains(String(text.prefix(30))) {
                return .fail("typed, but the field shows \"\(v.prefix(40))\"")
            }
            return .done
        case .check:
            guard let node else { return try await runNative(ComputerAction(op: .click, id: a.id), element: element, obs: obs) }
            let isOn = node.value == "1"
            if isOn != (a.checked ?? true) {
                if !node.press(), let f = element?.frame { await ensureFront(); await InputSynth.click(at: Geometry.center(f)) }
                try await Task.sleep(for: .milliseconds(120))
            }
            let now = node.value == "1"
            return now == (a.checked ?? true) ? ActionOutcome(ok: true, detail: now ? "now checked" : "now unchecked") : .fail("didn't change")
        case .select:
            let want = (a.option ?? "").lowercased()
            if let node, node.role == "AXComboBox", node.setValue(a.option ?? "") { return .done }
            guard let node else { return .fail("no element") }
            guard node.press() || node.focus() else { return .fail("couldn't open the menu") }
            // The menu appears as an AXMenu of the popup or of the app; web selects label items by value.
            func label(_ n: AXNode) -> String { (n.title ?? n.value ?? n.desc ?? "").lowercased() }
            for _ in 0..<8 {
                try await Task.sleep(for: .milliseconds(60))
                let scope = target.map { AXNode.app(pid: $0.pid) } ?? node
                let items = scope.findAll(maxNodes: 2_000) { $0.role == "AXMenuItem" }
                if let item = items.first(where: { label($0) == want }) ?? items.first(where: { label($0).hasPrefix(want) }) {
                    if !item.press() { await ensureFront(); if let f = item.frame { await InputSynth.click(at: Geometry.center(f)) } }
                    try await Task.sleep(for: .milliseconds(150))
                    if (node.value ?? node.title ?? "").lowercased().contains(want) { return ActionOutcome(ok: true, detail: "now \"\(a.option ?? "")\"") }
                    break
                }
                if !items.isEmpty { break }
            }
            // Type-ahead works in native menus even when items are not exposed.
            await ensureFront()
            try await InputSynth.type(a.option ?? "")
            try? InputSynth.key("enter")
            try await Task.sleep(for: .milliseconds(120))
            if (node.value ?? node.title ?? "").lowercased().contains(want) { return ActionOutcome(ok: true, detail: "now \"\(a.option ?? "")\"") }
            try? InputSynth.key("escape")
            return .fail("no option \(a.option ?? "")")
        }
    }
}
