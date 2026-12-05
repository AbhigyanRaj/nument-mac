import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import OmiAX
import OmiFoundation

// Background control: act on a target app without moving the owner's pointer or taking their focus.
//
// Order, best first:
//   1. Accessibility actions on the resolved element (AXPress, AXSetValue, AXIncrement, AXShowMenu, AXFocused,
//      AXSelectedText insertion, scroll bar values). Never touches the pointer, works on background windows.
//   2. Per-process events: CGEvents stamped with the target pid and window number (+ window-local point) and posted
//      straight to that process: SkyLight's SLEventPostToPid for Chromium / Electron / Catalyst, the public
//      CGEventPostToPid for AppKit. The pointer never moves; the app is never raised.
//   3. Foreground CGEvents at the HID tap (the old path), only when the caller allows taking the screen.
//
// Private SkyLight calls are resolved with dlopen/dlsym once; any missing symbol just removes that rung.
// Studied from Peekaboo (MIT): BackgroundInputDriver, WindowRoutedPointerDriver, BackgroundWindowActivationDriver.

/// May Omi take the screen (move the pointer, bring the app to the front) when nothing gentler works?
public enum InputMode: String, Sendable, CaseIterable {
    /// Never move the owner's pointer or change the frontmost app: accessibility and per-process events only.
    case background
    /// Background paths first; the foreground CGEvent path is the last resort.
    case foregroundAllowed
}

/// Which path actually delivered an action.
public enum InputPath: String, Sendable, Equatable, CaseIterable {
    /// The page's content script (DOM op).
    case page
    /// An accessibility action or attribute write on the element.
    case accessibility
    /// Per-process event posting (planning step; delivery reports `skyLight` or `pidEvent`).
    case perProcess
    /// Per-process event posted through SkyLight's SLEventPostToPid.
    case skyLight
    /// Per-process event posted through the public CGEventPostToPid.
    case pidEvent
    /// Global CGEvent at the HID tap (moves the pointer briefly, may activate the app).
    case foreground

    /// True when the path left the owner's pointer and focus alone.
    public var isBackground: Bool { self != .foreground }
}

/// Outcome of one routed input call.
public struct InputReport: Sendable, Equatable {
    public var path: InputPath?
    public var ok: Bool
    public var detail: String
    public init(path: InputPath?, ok: Bool, detail: String = "") {
        self.path = path
        self.ok = ok
        self.detail = detail
    }
    static func via(_ p: InputPath, _ detail: String = "") -> InputReport { InputReport(path: p, ok: true, detail: detail) }
    static func fail(_ detail: String) -> InputReport { InputReport(path: nil, ok: false, detail: detail) }
}

/// Pure fallback order (unit-tested).
public enum InputPlan {
    /// The paths to try, in order.
    /// - `hasElement`: an accessibility element is resolved for the action.
    /// - `canPostToProcess`: the target pid is known and per-process posting is permitted.
    /// - `targetIsFrontmost`: the target already owns the screen (then foreground costs the owner nothing extra, and
    ///   in `foregroundAllowed` mode the proven foreground path is preferred over unverifiable per-process events).
    public static func order(mode: InputMode, hasElement: Bool, canPostToProcess: Bool, targetIsFrontmost: Bool) -> [InputPath] {
        var paths: [InputPath] = []
        if hasElement { paths.append(.accessibility) }
        switch mode {
        case .background:
            if canPostToProcess { paths.append(.perProcess) }
        case .foregroundAllowed:
            if canPostToProcess, !targetIsFrontmost { paths.append(.perProcess) }
            paths.append(.foreground)
        }
        return paths
    }

    /// Which per-process transport an app needs: Chromium, Electron and Catalyst only consume SkyLight-routed
    /// pointer events; AppKit consumes the public pid route (sending both makes some AppKit controls double-click).
    public static func transport(bundleID: String?, principalClass: String?, isElectron: Bool, isCatalyst: Bool) -> InputPath {
        let id = bundleID?.lowercased() ?? ""
        let chromium = ["com.google.chrome", "org.chromium.chromium", "com.microsoft.edgemac", "com.brave.browser",
                        "com.vivaldi.vivaldi", "company.thebrowser.browser", "com.operasoftware.opera"]
        if chromium.contains(where: id.hasPrefix) { return .skyLight }
        if isElectron || principalClass?.lowercased().contains("atomapplication") == true { return .skyLight }
        if isCatalyst { return .skyLight }
        return .pidEvent
    }
}

// MARK: - SkyLight SPI (dlopen/dlsym, optional)

/// Private SkyLight entry points. Each is nil when the symbol is missing on this macOS build.
final class SkyLightSPI: @unchecked Sendable {
    typealias PostToPid = @convention(c) (pid_t, CGEvent) -> Void
    typealias SetWindowLocation = @convention(c) (CGEvent, CGFloat, CGFloat) -> Void
    typealias PostEventRecordTo = @convention(c) (UnsafeRawPointer, UnsafeRawPointer) -> Int32
    typealias GetProcessForPID = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32

    static let shared = SkyLightSPI()

    let postToPid: PostToPid?
    let setWindowLocation: SetWindowLocation?
    let postEventRecordTo: PostEventRecordTo?
    let getProcessForPID: GetProcessForPID?

    private init() {
        let sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_GLOBAL)
        let appServices = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        func sym(_ handle: UnsafeMutableRawPointer?, _ name: String) -> UnsafeMutableRawPointer? {
            guard let handle else { return nil }
            return dlsym(handle, name)
        }
        postToPid = sym(sky, "SLEventPostToPid").map { unsafeBitCast($0, to: PostToPid.self) }
        setWindowLocation = (sym(rtldDefault, "CGEventSetWindowLocation") ?? sym(sky, "CGEventSetWindowLocation"))
            .map { unsafeBitCast($0, to: SetWindowLocation.self) }
        postEventRecordTo = sym(sky, "SLPSPostEventRecordTo").map { unsafeBitCast($0, to: PostEventRecordTo.self) }
        getProcessForPID = sym(appServices, "GetProcessForPID").map { unsafeBitCast($0, to: GetProcessForPID.self) }
    }

    /// Which SkyLight calls resolved (for logs and the debug panel).
    var availability: [String: Bool] {
        ["SLEventPostToPid": postToPid != nil, "CGEventSetWindowLocation": setWindowLocation != nil,
         "SLPSPostEventRecordTo": postEventRecordTo != nil, "GetProcessForPID": getProcessForPID != nil]
    }
}

// MARK: - Per-process event posting

/// Low-level per-process input. Nothing here moves the pointer or activates an app.
public enum BackgroundInput {
    /// Which SkyLight symbols resolved on this Mac.
    public static var skyLightAvailability: [String: Bool] { SkyLightSPI.shared.availability }

    /// Omi may post events at all (Accessibility / "post events" permission).
    public static var canPostEvents: Bool { CGPreflightPostEventAccess() }

    /// The target's on-screen window under `point` (front to back), else its frontmost normal window.
    public static func window(pid: pid_t, at point: CGPoint?) -> (id: CGWindowID, bounds: CGRect)? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return nil }
        var first: (CGWindowID, CGRect)?
        for w in list {
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let num = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: b as CFDictionary) else { continue }
            if let point, bounds.contains(point) { return (num, bounds) }
            if first == nil { first = (num, bounds) }
        }
        return first.map { (id: $0.0, bounds: $0.1) }
    }

    /// The per-process transport this app needs (SkyLight for Chromium / Electron / Catalyst).
    public static func transport(for pid: pid_t) -> InputPath {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return .pidEvent }
        let info = app.bundleURL.flatMap(Bundle.init(url:))?.infoDictionary ?? [:]
        return InputPlan.transport(bundleID: app.bundleIdentifier, principalClass: info["NSPrincipalClass"] as? String,
                                   isElectron: info["ElectronAsarIntegrity"] != nil,
                                   isCatalyst: info["UIApplicationSceneManifest"] != nil || info["UIDeviceFamily"] != nil)
    }

    /// Posts one event to `pid` and returns the transport used. SkyLight when preferred and present, else public.
    @discardableResult
    static func post(_ e: CGEvent, to pid: pid_t, prefer: InputPath) -> InputPath {
        e.setIntegerValueField(.eventSourceUserData, value: OmiEventTag.value)
        e.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        if prefer == .skyLight, let post = SkyLightSPI.shared.postToPid {
            post(pid, e)
            return .skyLight
        }
        e.postToPid(pid)
        return .pidEvent
    }

    private static func setRaw(_ e: CGEvent, _ raw: UInt32, _ v: Int64) {
        if let f = CGEventField(rawValue: raw) { e.setIntegerValueField(f, value: v) }
    }

    /// Stamps the window routing fields WindowServer uses for a pointer event aimed at one window.
    static func stampPointer(_ e: CGEvent, window: CGWindowID, bounds: CGRect, screen p: CGPoint, clickState: Int64,
                             button: Int64, group: Int64) {
        e.flags = []   // never borrow modifiers the owner is physically holding
        setRaw(e, 1, clickState)          // kCGMouseEventClickState
        setRaw(e, 3, button)              // kCGMouseEventButtonNumber
        setRaw(e, 7, 3)                   // kCGMouseEventSubtype: tablet-free "default" subtype used by routed clicks
        setRaw(e, 51, Int64(window))      // kCGMouseEventWindowUnderMousePointer
        setRaw(e, 58, group)              // click group: down/up pair identity
        setRaw(e, 91, Int64(window))      // window under pointer that can handle this event
        setRaw(e, 92, Int64(window))
        SkyLightSPI.shared.setWindowLocation?(e, p.x - bounds.minX, p.y - bounds.minY)
    }

    private static let clickGroup = Atomic<Int64>(Int64(Date().timeIntervalSince1970) & 0xFFFF)

    /// Makes `window` the target app's key window without raising it or touching the frontmost app
    /// (SLPSPostEventRecordTo with a target-only activation record). Returns false when unavailable.
    @discardableResult
    public static func focusWithoutRaise(pid: pid_t, window: CGWindowID) -> Bool {
        let spi = SkyLightSPI.shared
        guard let getPSN = spi.getProcessForPID, let postRecord = spi.postEventRecordTo else { return false }
        var psn = [UInt32](repeating: 0, count: 2)
        guard psn.withUnsafeMutableBytes({ getPSN(pid, $0.baseAddress!) }) == 0 else { return false }
        var record = [UInt8](repeating: 0, count: 0xF8)
        record[0x04] = 0xF8
        record[0x08] = 0x0D
        record[0x8A] = 0x01
        for b in 0..<4 { record[0x3C + b] = UInt8(truncatingIfNeeded: window >> (b * 8)) }
        let r = psn.withUnsafeBytes { p in record.withUnsafeBytes { r in postRecord(p.baseAddress!, r.baseAddress!) } }
        return r == 0
    }

    /// Clicks `p` (global, top-left) inside the target's window by per-process events. Nil when it can't route.
    public static func click(at p: CGPoint, pid: pid_t, button: CGMouseButton = .left, count: Int = 1) async -> InputPath? {
        guard pid > 0, canPostEvents, let win = window(pid: pid, at: p), win.bounds.contains(p) else { return nil }
        let route = transport(for: pid)
        if route == .skyLight {
            // Chromium drops clicks on a window that isn't key in its own process.
            focusWithoutRaise(pid: pid, window: win.id)
        }
        let src = InputSynth.source
        let (down, up): (CGEventType, CGEventType) = button == .right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        let buttonNumber: Int64 = button == .right ? 1 : 0
        let group = clickGroup.add(1, ordering: .relaxed).newValue
        var used: InputPath = route
        if let m = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left) {
            stampPointer(m, window: win.id, bounds: win.bounds, screen: p, clickState: 0, button: 0, group: group)
            used = post(m, to: pid, prefer: route)
        }
        try? await Task.sleep(for: .milliseconds(12))
        for i in 1...max(1, count) {
            for type in [down, up] {
                guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return nil }
                stampPointer(e, window: win.id, bounds: win.bounds, screen: p, clickState: Int64(i), button: buttonNumber, group: group)
                used = post(e, to: pid, prefer: route)
                if type == down { try? await Task.sleep(for: .milliseconds(28)) }
            }
            if i < count { try? await Task.sleep(for: .milliseconds(40)) }
        }
        return used
    }

    /// Moves the target's idea of the pointer to `p` (hover) without moving the real one.
    public static func hover(at p: CGPoint, pid: pid_t) -> InputPath? {
        guard pid > 0, canPostEvents, let win = window(pid: pid, at: p),
              let m = CGEvent(mouseEventSource: InputSynth.source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)
        else { return nil }
        stampPointer(m, window: win.id, bounds: win.bounds, screen: p, clickState: 0, button: 0, group: 0)
        return post(m, to: pid, prefer: transport(for: pid))
    }

    /// Drags from `a` to `b` inside the target's window.
    public static func drag(from a: CGPoint, to b: CGPoint, pid: pid_t) async -> InputPath? {
        guard pid > 0, canPostEvents, let win = window(pid: pid, at: a) else { return nil }
        let route = transport(for: pid)
        let src = InputSynth.source
        let group = clickGroup.add(1, ordering: .relaxed).newValue
        var used: InputPath = route
        func send(_ t: CGEventType, _ p: CGPoint, _ state: Int64) {
            guard let e = CGEvent(mouseEventSource: src, mouseType: t, mouseCursorPosition: p, mouseButton: .left) else { return }
            stampPointer(e, window: win.id, bounds: win.bounds, screen: p, clickState: state, button: 0, group: group)
            used = post(e, to: pid, prefer: route)
        }
        send(.leftMouseDown, a, 1)
        for i in 1...12 {
            let t = Double(i) / 12
            send(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), 1)
            try? await Task.sleep(for: .milliseconds(12))
        }
        send(.leftMouseUp, b, 1)
        return used
    }

    /// Scrolls `lines` (positive = down) at `p` inside the target's window.
    public static func scroll(at p: CGPoint, lines: Int32, horizontal: Int32 = 0, pid: pid_t) -> InputPath? {
        guard pid > 0, canPostEvents, let win = window(pid: pid, at: p),
              let e = CGEvent(scrollWheelEvent2Source: InputSynth.source, units: .line, wheelCount: 2,
                              wheel1: -lines, wheel2: -horizontal, wheel3: 0) else { return nil }
        e.location = p
        e.flags = []
        setRaw(e, 51, Int64(win.id))
        setRaw(e, 91, Int64(win.id))
        setRaw(e, 92, Int64(win.id))
        SkyLightSPI.shared.setWindowLocation?(e, p.x - win.bounds.minX, p.y - win.bounds.minY)
        return post(e, to: pid, prefer: transport(for: pid))
    }

    /// Presses a combo ("cmd+a", "enter") in the target process. Keyboard goes SkyLight first, else public.
    public static func key(_ combo: String, pid: pid_t) throws -> InputPath? {
        guard let parsed = InputSynth.parse(combo) else { throw ComputerError.unsupported("Unknown key \(combo).") }
        guard pid > 0, canPostEvents else { return nil }
        var used: InputPath?
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: InputSynth.source, virtualKey: parsed.code, keyDown: down) else { return nil }
            e.flags = parsed.flags
            used = post(e, to: pid, prefer: .skyLight)
        }
        return used
    }

    /// Types `text` as Unicode key events in the target process (16 UTF-16 units per event pair).
    public static func type(_ text: String, pid: pid_t) async throws -> InputPath? {
        guard pid > 0, canPostEvents else { return nil }
        let units = Array(text.utf16)
        var used: InputPath = SkyLightSPI.shared.postToPid != nil ? .skyLight : .pidEvent
        var i = 0
        while i < units.count {
            try Task.checkCancellation()
            let chunk = Array(units[i..<min(i + 16, units.count)])
            for down in [true, false] {
                guard let e = CGEvent(keyboardEventSource: InputSynth.source, virtualKey: 0, keyDown: down) else { return nil }
                e.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                e.flags = []   // literal text must not become a shortcut
                used = post(e, to: pid, prefer: .skyLight)
            }
            i += 16
            try await Task.sleep(for: .milliseconds(8))
        }
        return used
    }
}

// MARK: - Accessibility actions

/// Accessibility-only actions (rung 1). All are background-safe.
public enum AXActions {
    static func perform(_ node: AXNode, _ action: String) -> Bool {
        node.actions.contains(action) && AXUIElementPerformAction(node.element, action as CFString) == .success
    }

    public static func press(_ node: AXNode) -> Bool { perform(node, kAXPressAction as String) }
    public static func showMenu(_ node: AXNode) -> Bool { perform(node, kAXShowMenuAction as String) }
    public static func increment(_ node: AXNode) -> Bool { perform(node, kAXIncrementAction as String) }
    public static func decrement(_ node: AXNode) -> Bool { perform(node, kAXDecrementAction as String) }
    public static func focus(_ node: AXNode) -> Bool { node.focus() }

    public static func select(_ node: AXNode) -> Bool {
        AXUIElementSetAttributeValue(node.element, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success
    }

    /// Sets the value and checks it took.
    public static func setValue(_ node: AXNode, _ text: String) -> Bool {
        node.setValue(text) && (node.value ?? "") == text
    }

    /// Replaces the field's whole text through the selection (works in many fields whose AXValue is read-only):
    /// focus, select all via AXSelectedTextRange, write AXSelectedText.
    public static func replaceText(_ node: AXNode, with text: String) -> Bool {
        _ = node.focus()
        let length = (node.value ?? "").utf16.count
        var range = CFRange(location: 0, length: length)
        if let r = AXValueCreate(.cfRange, &range) {
            AXUIElementSetAttributeValue(node.element, kAXSelectedTextRangeAttribute as CFString, r)
        }
        guard AXUIElementSetAttributeValue(node.element, kAXSelectedTextAttribute as CFString, text as CFString) == .success
        else { return false }
        return text.isEmpty || (node.value ?? "").contains(String(text.prefix(30)))
    }

    /// Scrolls the nearest scroll area by nudging its scroll bar (fraction of the range, positive = down / right).
    public static func scroll(_ node: AXNode, by fraction: Double, horizontal: Bool = false) -> Bool {
        var cur: AXNode? = node
        for _ in 0..<12 {
            guard let n = cur else { return false }
            if n.role == (kAXScrollAreaRole as String) {
                let barAttr = horizontal ? kAXHorizontalScrollBarAttribute : kAXVerticalScrollBarAttribute
                guard let bar: AXUIElement = n.attr(barAttr as String) else { return false }
                var v: CFTypeRef?
                guard AXUIElementCopyAttributeValue(bar, kAXValueAttribute as CFString, &v) == .success,
                      let now = (v as? NSNumber)?.doubleValue else { return false }
                let next = min(1, max(0, now + fraction))
                if next == now { return false }
                return AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next)) == .success
            }
            cur = (n.attr(kAXParentAttribute as String) as AXUIElement?).map(AXNode.init)
        }
        return false
    }
}

// MARK: - Router

/// Routes pointer and keyboard actions for one target app through the fallback order, reporting the path used.
public struct InputRouter: Sendable {
    public var mode: InputMode
    public var target: TargetApp?

    public init(mode: InputMode, target: TargetApp?) {
        self.mode = mode
        self.target = target
    }

    var pid: pid_t? { target.map(\.pid).flatMap { $0 > 0 ? $0 : nil } }

    var targetIsFrontmost: Bool {
        guard let pid else { return true }   // no target: whatever is in front is the target
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    /// The fallback order for an action without an AX element (the AX rung is tried by the caller).
    func eventOrder() -> [InputPath] {
        InputPlan.order(mode: mode, hasElement: false, canPostToProcess: pid != nil && BackgroundInput.canPostEvents,
                        targetIsFrontmost: targetIsFrontmost)
    }

    func ensureFront() async {
        guard let target else { return }
        try? await AppTargeting.activate(target)
    }

    private func refused(_ what: String) -> InputReport {
        .fail("\(what) needs the screen, and I'm working in the background. Say if I can take over the screen.")
    }

    public func click(at p: CGPoint, button: CGMouseButton = .left, count: Int = 1) async -> InputReport {
        for path in eventOrder() {
            switch path {
            case .perProcess:
                if let pid, let used = await BackgroundInput.click(at: p, pid: pid, button: button, count: count) { return .via(used) }
            case .foreground:
                await ensureFront()
                await InputSynth.click(at: p, button: button, count: count)
                return .via(.foreground)
            default: continue
            }
        }
        return refused("That click")
    }

    public func hover(at p: CGPoint) async -> InputReport {
        for path in eventOrder() {
            switch path {
            case .perProcess:
                if let pid, let used = BackgroundInput.hover(at: p, pid: pid) { return .via(used) }
            case .foreground:
                InputSynth.move(to: p)
                return .via(.foreground)
            default: continue
            }
        }
        return refused("Hovering")
    }

    public func drag(from a: CGPoint, to b: CGPoint) async -> InputReport {
        for path in eventOrder() {
            switch path {
            case .perProcess:
                if let pid, let used = await BackgroundInput.drag(from: a, to: b, pid: pid) { return .via(used) }
            case .foreground:
                await ensureFront()
                await InputSynth.drag(from: a, to: b)
                return .via(.foreground)
            default: continue
            }
        }
        return refused("Dragging")
    }

    public func scroll(at p: CGPoint, lines: Int32, horizontal: Int32 = 0) async -> InputReport {
        for path in eventOrder() {
            switch path {
            case .perProcess:
                if let pid, let used = BackgroundInput.scroll(at: p, lines: lines, horizontal: horizontal, pid: pid) { return .via(used) }
            case .foreground:
                await ensureFront()
                InputSynth.scroll(at: p, lines: lines, horizontal: horizontal)
                return .via(.foreground)
            default: continue
            }
        }
        return refused("Scrolling")
    }

    public func key(_ combo: String) async throws -> InputReport {
        guard InputSynth.parse(combo) != nil else { throw ComputerError.unsupported("Unknown key \(combo).") }
        for path in eventOrder() {
            switch path {
            case .perProcess:
                if let pid, let used = try BackgroundInput.key(combo, pid: pid) { return .via(used) }
            case .foreground:
                await ensureFront()
                try InputSynth.key(combo)
                return .via(.foreground)
            default: continue
            }
        }
        return refused("Pressing \(combo)")
    }

    public func type(_ text: String) async throws -> InputReport {
        for path in eventOrder() {
            switch path {
            case .perProcess:
                if let pid, let used = try await BackgroundInput.type(text, pid: pid) { return .via(used) }
            case .foreground:
                await ensureFront()
                try await InputSynth.type(text)
                return .via(.foreground)
            default: continue
            }
        }
        return refused("Typing")
    }
}
