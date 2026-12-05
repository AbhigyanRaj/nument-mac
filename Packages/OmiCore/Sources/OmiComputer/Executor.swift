import AppKit
import ApplicationServices
import Foundation
import OmiAX
import OmiFoundation

/// Result of one action.
public struct ActionOutcome: Sendable, Equatable {
    public var ok: Bool
    public var detail: String
    /// Which input path delivered it (nil when nothing was sent, e.g. a wait or a failure).
    public var path: InputPath?
    public init(ok: Bool, detail: String = "", path: InputPath? = nil) {
        self.ok = ok
        self.detail = detail
        self.path = path
    }
    static let done = ActionOutcome(ok: true)
    static func fail(_ s: String) -> ActionOutcome { ActionOutcome(ok: false, detail: s) }
    static func via(_ p: InputPath?, _ detail: String = "") -> ActionOutcome { ActionOutcome(ok: true, detail: detail, path: p) }
    init(_ r: InputReport) { self.init(ok: r.ok, detail: r.detail, path: r.path) }
}

/// Runs actions (Step 2): DOM ops through the content script (batched in one round trip), AX actions (press, set
/// value, focus, increment, show menu, selected-text insertion) for native apps, then per-process events to the target
/// (background: the owner's pointer and frontmost app are left alone), and the global CGEvent path only when `mode`
/// allows taking the screen. Verified where the platform allows; each outcome reports the path used.
public struct ActionExecutor: Sendable {
    public var channel: (any PageChannel)?
    public var handles: AXHandleTable
    public var target: TargetApp?
    /// May this executor take the screen when nothing gentler works?
    public var mode: InputMode
    /// The visible cursor's session id (parallel tasks each get their own cursor).
    public var cursor: String

    /// Process-wide default for executors built without an explicit mode (settings can flip it to `.background`).
    public static var defaultMode: InputMode {
        get { defaultModeStore.load(ordering: .relaxed) }
        set { defaultModeStore.store(newValue, ordering: .relaxed) }
    }
    private static let defaultModeStore = Atomic<InputMode>(.foregroundAllowed)

    public init(channel: (any PageChannel)?, handles: AXHandleTable, target: TargetApp?, mode: InputMode? = nil,
                cursor: String = OmiCursor.main) {
        self.channel = channel
        self.handles = handles
        self.target = target
        self.mode = mode ?? Self.defaultMode
        self.cursor = cursor
    }

    var router: InputRouter { InputRouter(mode: mode, target: target) }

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
        try await waitForOwnerIfNeeded()
        for (a, el) in items where el?.frame != nil {
            await Self.showCursor(a, element: el, obs: Observation(layer: .dom, app: "Chrome"), cursor: cursor)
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
                return ActionOutcome(ok: true, detail: d, path: .page)
            }
            return .fail(item.error ?? item.code ?? "failed")
        }
    }

    public func navigate(_ url: String) async throws -> ActionOutcome {
        guard let channel else { throw ComputerError.notConnected }
        let args = try JSONSerialization.data(withJSONObject: ["url": url])
        _ = try await channel.call("tabs.navigate", args: args, timeout: .seconds(15))
        return ActionOutcome(ok: true, detail: "opened \(url.prefix(60))", path: .page)
    }

    // MARK: Omi cursor and the owner

    /// The owner is using the mouse or keyboard: wait until they stop (Omi never fights them for the Mac).
    static func waitForOwner() async throws {
        guard OwnerInput.secondsSinceActivity() < 0.8 else { return }
        guard await OwnerInput.waitUntilIdle() else {
            throw ComputerError.unsupported("You're using the Mac, so I paused. Tell me when to carry on.")
        }
    }

    /// Only a run that may take the screen has to wait for the owner; background input leaves their pointer and focus
    /// alone, so it carries on while they work.
    func waitForOwnerIfNeeded() async throws {
        if mode == .foregroundAllowed { try await Self.waitForOwner() }
    }

    /// Where the visible cursor goes for an action, and what it shows.
    static func cursorTarget(_ a: ComputerAction, element: UIElement?, obs: Observation) -> (CursorAction, CGPoint?)? {
        let kind: CursorAction
        switch a.op {
        case .click, .doubleClick, .rightClick, .check, .select, .clickPoint: kind = .click
        case .type: kind = .type
        case .scroll: kind = .scroll
        case .hover: kind = .point
        default: return nil
        }
        var point = element?.frame.map(Geometry.center)
        if a.op == .clickPoint, let x = a.x, let y = a.y, let frame = obs.screenshot?.frame ?? obs.windowFrame {
            point = Geometry.screenPoint(normalizedX: x, y: y, in: frame)
        }
        if point == nil, kind == .scroll { point = obs.windowFrame.map(Geometry.center) }
        return (kind, point)
    }

    static func cursorLabel(_ element: UIElement?) -> String { element.map { String($0.label.prefix(28)) } ?? "Omi" }

    /// Starts the visible cursor gliding as soon as the target is known (returns at once).
    static func aimCursor(_ a: ComputerAction, element: UIElement?, obs: Observation, cursor: String = OmiCursor.main) async {
        guard let t = cursorTarget(a, element: element, obs: obs) else { return }
        await OmiCursor.aim(session: cursor, at: t.1, label: cursorLabel(element))
    }

    /// Glides the visible Omi cursor to the action's target before it runs (returns once it has arrived).
    static func showCursor(_ a: ComputerAction, element: UIElement?, obs: Observation, cursor: String = OmiCursor.main) async {
        guard let t = cursorTarget(a, element: element, obs: obs) else { return }
        await OmiCursor.show(t.0, at: t.1, label: cursorLabel(element), cursor: cursor)
    }

    // MARK: AX, per-process events, foreground CGEvent

    /// One action without the DOM: AX first, then per-process events, then (if allowed) foreground CGEvents.
    public func runNative(_ a: ComputerAction, element: UIElement?, obs: Observation) async throws -> ActionOutcome {
        try Task.checkCancellation()
        await Self.aimCursor(a, element: element, obs: obs, cursor: cursor)   // glide while we wait for the owner
        try await waitForOwnerIfNeeded()
        let node = element.flatMap { handles.node($0.id) }
        await Self.showCursor(a, element: element, obs: obs, cursor: cursor)
        let input = router
        switch a.op {
        case .wait:
            try await Task.sleep(for: .milliseconds(min(max(a.ms ?? 500, 50), 5_000)))
            return .done
        case .openApp:
            let app = try await AppTargeting.open(a.name ?? "")
            return ActionOutcome(ok: true, detail: "\(app.name) is in front", path: .foreground)
        case .menu:
            guard let target else { return .fail("no app") }
            var r = MenuBar.press(path: a.text ?? "", in: AXNode.app(pid: target.pid))
            if r.ok { r.path = .accessibility }
            return r
        case .openURL:
            if channel != nil { return try await navigate(a.url ?? "") }
            guard let u = a.url.flatMap(URL.init(string:)) else { return .fail("bad url") }
            NSWorkspace.shared.open(u)
            return ActionOutcome(ok: true, detail: "opened")
        case .key:
            do { return ActionOutcome(try await input.key(a.keys ?? "")) } catch { return .fail("unknown key \(a.keys ?? "")") }
        case .clickPoint:
            guard let x = a.x, let y = a.y, let frame = obs.screenshot?.frame ?? obs.windowFrame else { return .fail("no screenshot to map the point") }
            return ActionOutcome(await input.click(at: Geometry.screenPoint(normalizedX: x, y: y, in: frame)))
        case .scroll:
            let anchor = element?.frame.map(Geometry.center) ?? obs.windowFrame.map(Geometry.center) ?? .zero
            if let node, a.direction == nil {
                if AXUIElementPerformAction(node.element, "AXScrollToVisible" as CFString) == .success { return .via(.accessibility) }
            }
            let down = a.direction != "up"
            if let node, AXActions.scroll(node, by: down ? 0.12 : -0.12) { return .via(.accessibility) }
            return ActionOutcome(await input.scroll(at: anchor, lines: down ? 8 : -8))
        case .click, .doubleClick, .rightClick, .hover:
            if let node {
                switch a.op {
                case .click:
                    if AXActions.press(node) { return .via(.accessibility) }
                    if element?.role == "row" || element?.role == "cell", AXActions.select(node) { return .via(.accessibility) }
                case .rightClick:
                    if AXActions.showMenu(node) { return .via(.accessibility) }
                default: break
                }
            }
            guard let f = element?.frame else { return .fail("no position for \(a.id ?? "target")") }
            let p = Geometry.center(f)
            switch a.op {
            case .hover: return ActionOutcome(await input.hover(at: p))
            case .doubleClick: return ActionOutcome(await input.click(at: p, count: 2))
            case .rightClick: return ActionOutcome(await input.click(at: p, button: .right))
            default: return ActionOutcome(await input.click(at: p))
            }
        case .type:
            return try await type(a, element: element, node: node, input: input)
        case .check:
            guard let node else { return try await runNative(ComputerAction(op: .click, id: a.id), element: element, obs: obs) }
            let isOn = node.value == "1"
            var path: InputPath? = .accessibility
            if isOn != (a.checked ?? true) {
                if !AXActions.press(node) {
                    guard let f = element?.frame else { return .fail("couldn't toggle it") }
                    let r = await input.click(at: Geometry.center(f))
                    guard r.ok else { return ActionOutcome(r) }
                    path = r.path
                }
                try await Task.sleep(for: .milliseconds(120))
            }
            let now = node.value == "1"
            return now == (a.checked ?? true) ? ActionOutcome(ok: true, detail: now ? "now checked" : "now unchecked", path: path) : .fail("didn't change")
        case .select:
            return try await select(a, node: node, input: input)
        }
    }

    /// Typing: AX value write, AX selected-text insertion, then key events (per-process, then foreground).
    func type(_ a: ComputerAction, element: UIElement?, node: AXNode?, input: InputRouter) async throws -> ActionOutcome {
        let text = a.text ?? ""
        func finishEnter(_ path: InputPath?) async throws -> ActionOutcome {
            var path = path
            if a.enter == true {
                let r = try await input.key("enter")
                if !r.ok { return ActionOutcome(ok: false, detail: "typed, but " + r.detail, path: path) }
                if r.path == .foreground { path = .foreground }
            }
            return ActionOutcome(ok: true, detail: "now \"\(text.prefix(60))\"", path: path)
        }
        if let node {
            _ = AXActions.focus(node)
            if AXActions.setValue(node, text) || AXActions.replaceText(node, with: text) {
                return try await finishEnter(.accessibility)
            }
        }
        // Key events: focus the field (a click through the router, else AX focus), select all, type.
        var focused = false
        if let f = element?.frame {
            let r = await input.click(at: Geometry.center(f))
            if !r.ok, node == nil { return ActionOutcome(r) }
            focused = r.ok
            if focused { try await Task.sleep(for: .milliseconds(60)) }
        }
        if !focused, let node { focused = AXActions.focus(node) }
        if focused { _ = try await input.key("cmd+a") }
        let r = try await input.type(text)
        guard r.ok else { return ActionOutcome(r) }
        if let node, let v = node.value, !text.isEmpty, !v.contains(String(text.prefix(30))) {
            return .fail("typed, but the field shows \"\(v.prefix(40))\"")
        }
        return try await finishEnter(r.path)
    }

    /// Pop-up / combo selection: AX value, AX menu items, then type-ahead through the router.
    func select(_ a: ComputerAction, node: AXNode?, input: InputRouter) async throws -> ActionOutcome {
        let want = (a.option ?? "").lowercased()
        let done = ActionOutcome(ok: true, detail: "now \"\(a.option ?? "")\"", path: .accessibility)
        if let node, node.role == "AXComboBox", node.setValue(a.option ?? "") { return done }
        guard let node else { return .fail("no element") }
        guard AXActions.press(node) || AXActions.showMenu(node) || node.focus() else { return .fail("couldn't open the menu") }
        // The menu appears as an AXMenu of the popup or of the app; web selects label items by value.
        func label(_ n: AXNode) -> String { (n.title ?? n.value ?? n.desc ?? "").lowercased() }
        for _ in 0..<8 {
            try await Task.sleep(for: .milliseconds(60))
            let scope = target.map { AXNode.app(pid: $0.pid) } ?? node
            let items = scope.findAll(maxNodes: 2_000) { $0.role == "AXMenuItem" }
            if let item = items.first(where: { label($0) == want }) ?? items.first(where: { label($0).hasPrefix(want) }) {
                var path: InputPath? = .accessibility
                if !item.press(), let f = item.frame { path = await input.click(at: Geometry.center(f)).path }
                try await Task.sleep(for: .milliseconds(150))
                if (node.value ?? node.title ?? "").lowercased().contains(want) {
                    return ActionOutcome(ok: true, detail: done.detail, path: path)
                }
                break
            }
            if !items.isEmpty { break }
        }
        // Type-ahead works in native menus even when items are not exposed.
        let typed = try await input.type(a.option ?? "")
        guard typed.ok else { return ActionOutcome(typed) }
        _ = try? await input.key("enter")
        try await Task.sleep(for: .milliseconds(120))
        if (node.value ?? node.title ?? "").lowercased().contains(want) {
            return ActionOutcome(ok: true, detail: done.detail, path: typed.path)
        }
        _ = try? await input.key("escape")
        return .fail("no option \(a.option ?? "")")
    }
}
