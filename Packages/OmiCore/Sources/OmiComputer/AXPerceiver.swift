import AppKit
import ApplicationServices
import Foundation
import OmiAX
import OmiFoundation

/// Live AX handles for the ids of the latest AX observation (the executor acts on these).
public final class AXHandleTable: @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: AXNode] = [:]
    public init() {}
    func set(_ m: [String: AXNode]) { lock.lock(); map = m; lock.unlock() }
    public func node(_ id: String) -> AXNode? { lock.lock(); defer { lock.unlock() }; return map[id] }
    /// Applies stable-id renames (old id → new id) from `ElementMatcher.reconcile`.
    func rename(_ renames: [String: String]) {
        guard !renames.isEmpty else { return }
        lock.lock()
        var next: [String: AXNode] = [:]
        for (id, node) in map { next[renames[id] ?? id] = node }
        map = next
        lock.unlock()
    }
}

/// The app a task targets.
public struct TargetApp: Sendable, Equatable {
    public var name: String
    public var bundleID: String?
    public var pid: pid_t

    public init(name: String, bundleID: String?, pid: pid_t) {
        self.name = name
        self.bundleID = bundleID
        self.pid = pid
    }

    public static let chromeBundleID = "com.google.Chrome"
    public var isChrome: Bool { bundleID == Self.chromeBundleID }
}

/// AX perception of an app's front window (Step 1b): pruned to visible interactive elements and short texts, read
/// with one batched attribute call per node, under a time budget (default 150 ms).
public struct AXPerceiver: Sendable {
    public var budget: Duration
    public var maxNodes: Int
    public var maxElements: Int

    public init(budget: Duration = .milliseconds(150), maxNodes: Int = 2_500, maxElements: Int = 220) {
        self.budget = budget
        self.maxNodes = maxNodes
        self.maxElements = maxElements
    }

    static let attrs: [String] = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
                                  kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute, kAXEnabledAttribute, kAXFocusedAttribute,
                                  kAXHelpAttribute, "AXPlaceholderValue", kAXSelectedAttribute, kAXTitleUIElementAttribute]

    static let interactiveRoles: [String: String] = [
        "AXButton": "button", "AXCheckBox": "checkbox", "AXRadioButton": "radio", "AXTextField": "textbox", "AXTextArea": "textarea",
        "AXComboBox": "combobox", "AXPopUpButton": "combobox", "AXMenuButton": "button", "AXSlider": "slider", "AXLink": "link",
        "AXMenuItem": "menuitem", "AXRow": "row", "AXDisclosureTriangle": "button", "AXIncrementor": "other", "AXSearchField": "textbox",
        "AXCell": "cell", "AXTab": "tab", "AXMenuBarItem": "menuitem", "AXDockItem": "button", "AXSwitch": "switch",
    ]

    /// Makes Chromium / Electron apps expose their web content (harmless elsewhere).
    public static func enableAccessibility(pid: pid_t, bundleID: String? = nil) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        // Chromium browsers build the web content tree only for "enhanced UI" clients.
        if let b = bundleID, chromiumBrowsers.contains(b) {
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        }
    }

    /// Traffic-light buttons: present in every window, so they don't count toward "the AX tree shows something".
    static let windowControlSubroles: Set<String> = ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"]

    static let chromiumBrowsers: Set<String> = ["com.google.Chrome", "com.google.Chrome.canary", "com.brave.Browser",
                                                "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi"]

    public static func window(of pid: pid_t) -> AXNode? {
        let app = AXNode.app(pid: pid)
        if let w: AXUIElement = app.attr(kAXFocusedWindowAttribute) { return AXNode(w) }
        if let w: AXUIElement = app.attr(kAXMainWindowAttribute) { return AXNode(w) }
        if let ws: [AXUIElement] = app.attr(kAXWindowsAttribute), let w = ws.first { return AXNode(w) }
        return nil
    }

    struct Raw {
        var role: String?, subrole: String?, title: String?, desc: String?, value: String?, frame: CGRect?
        var children: [AXUIElement], enabled: Bool?, focused: Bool?, help: String?, placeholder: String?, selected: Bool?
        var titleElement: AXUIElement?
    }

    static func read(_ e: AXUIElement) -> Raw? {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, attrs as CFArray, [], &values) == .success, let arr = values as? [AnyObject] else {
            return nil
        }
        func val(_ i: Int) -> AnyObject? {
            guard i < arr.count else { return nil }
            let v = arr[i]
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(unsafeDowncast(v, to: AXValue.self)) == .axError { return nil }
            return v
        }
        func s(_ i: Int) -> String? {
            if let x = val(i) as? String { return x.isEmpty ? nil : x }
            if let n = val(i) as? NSNumber { return n.stringValue }
            return nil
        }
        var frame: CGRect?
        if let p = val(5), let z = val(6), CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(z) == AXValueGetTypeID() {
            var pt = CGPoint.zero, sz = CGSize.zero
            AXValueGetValue(unsafeDowncast(p, to: AXValue.self), .cgPoint, &pt)
            AXValueGetValue(unsafeDowncast(z, to: AXValue.self), .cgSize, &sz)
            frame = CGRect(origin: pt, size: sz)
        }
        let kids = (val(7) as? [AXUIElement]) ?? []
        var titleEl: AXUIElement?
        if let t = val(13), CFGetTypeID(t) == AXUIElementGetTypeID() { titleEl = unsafeDowncast(t, to: AXUIElement.self) }
        return Raw(role: s(0), subrole: s(1), title: s(2), desc: s(3), value: s(4), frame: frame, children: kids,
                   enabled: (val(8) as? NSNumber)?.boolValue, focused: (val(9) as? NSNumber)?.boolValue, help: s(10),
                   placeholder: s(11), selected: (val(12) as? NSNumber)?.boolValue, titleElement: titleEl)
    }

    /// Perceives the front window of `target`. Fills `handles` with the id → AX element map.
    public func perceive(_ target: TargetApp, handles: AXHandleTable) throws -> Observation {
        // Chrome builds its page tree only after the first accessibility request: the first look at a page (the New
        // Tab shortcuts, a site) sees an empty web area. Give it a moment and look again.
        let chromium = target.bundleID.map(Self.chromiumBrowsers.contains) ?? false
        let warm = Self.warmBrowsers.withLock { $0.contains(target.pid) }
        var attempt = 0
        while true {
            let (obs, webReady) = try perceiveOnce(target, handles: handles)
            attempt += 1
            if webReady, chromium { Self.warmBrowsers.withLock { _ = $0.insert(target.pid) } }
            if !chromium || warm || webReady || attempt >= 4 { return obs }
            usleep(250_000)
        }
    }

    /// Browsers whose page tree has already been built once (no settle wait needed again).
    static let warmBrowsers = Mutex<Set<pid_t>>([])

    func perceiveOnce(_ target: TargetApp, handles: AXHandleTable) throws -> (Observation, webReady: Bool) {
        let t0 = ContinuousClock.now
        guard AXIsProcessTrusted() else { throw ComputerError.permission("Accessibility") }
        Self.enableAccessibility(pid: target.pid, bundleID: target.bundleID)
        var webReady = false
        guard let window = Self.window(of: target.pid) else {
            throw ComputerError.noWindow(target.name)
        }
        let winFrame = window.frame ?? .zero
        let windowTitle: String? = window.title
        let deadline = t0 + budget
        var elements: [UIElement] = [], texts: [ScreenText] = [], map: [String: AXNode] = [:]
        var seen = 0, next = 1, truncated = false
        // Iterative DFS keeping the nearest group title as context and the last static text as a label fallback.
        struct Frame { var el: AXUIElement; var depth: Int; var context: String? }
        var stack: [Frame] = [Frame(el: window.element, depth: 0, context: nil)]
        var lastText: String?
        while let f = stack.popLast() {
            if seen >= maxNodes || ContinuousClock.now > deadline { truncated = true; break }
            seen += 1
            guard let r = Self.read(f.el) else { continue }
            let role = r.role ?? ""
            // Prune subtrees that are fully outside the window (scrolled-away rows) or zero-sized.
            if let fr = r.frame, f.depth > 0 {
                if fr.width < 1 || fr.height < 1 { if role != "AXGroup" && role != "AXScrollArea" && role != "AXWebArea" { continue } }
                if !fr.intersects(winFrame.insetBy(dx: -2, dy: -2)) { continue }
            }
            if role == "AXWebArea", !r.children.isEmpty { webReady = true }
            var context = f.context
            if role == "AXRadioGroup" || role == "AXGroup" || role == "AXTabGroup" || role == "AXList" {
                if let t = r.title ?? r.desc, t.count < 80, t != windowTitle { context = t }
            }
            if role == "AXStaticText" || role == "AXHeading" {
                if let t = (r.value ?? r.title ?? r.desc)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                    lastText = String(t.prefix(200))
                    if texts.count < 90 {
                        texts.append(ScreenText(String(t.prefix(200)), heading: role == "AXHeading", order: (r.frame?.minY ?? 0) * 10_000 + (r.frame?.minX ?? 0)))
                    }
                }
                if role == "AXStaticText" { continue }
            }
            var mapped = Self.interactiveRoles[role]
            if r.subrole == "AXSwitch" { mapped = "switch" }
            if role == "AXRadioButton", r.subrole == "AXTabButton" { mapped = "tab" }
            if mapped == nil, role == "AXGroup" || role == "AXImage", r.title != nil || r.desc != nil {
                // Clickable groups/images (Electron, web) count when they expose AXPress.
                if AXNode(f.el).actions.contains(kAXPressAction as String) { mapped = role == "AXImage" ? "image" : "button" }
            }
            if let mapped, elements.count < maxElements, let fr = r.frame, fr.width >= 2, fr.height >= 2 {
                var label = r.title ?? r.desc ?? r.help ?? r.placeholder ?? ""
                if label.isEmpty, let te = r.titleElement, let t = Self.read(te) { label = t.value ?? t.title ?? "" }
                if label.isEmpty, mapped == "row" || mapped == "cell" || mapped == "button" || mapped == "menuitem" {
                    label = Self.childTexts(r.children, limit: 3).joined(separator: " · ")
                }
                if label.isEmpty, ["textbox", "textarea", "combobox"].contains(mapped), let lt = lastText { label = lt }
                if label.isEmpty, mapped == "menuitem" || mapped == "row" || mapped == "cell", let v = r.value { label = v }
                let secure = r.subrole == "AXSecureTextField"
                var states: [String] = []
                if r.enabled == false { states.append("disabled") }
                if r.focused == true { states.append("focused") }
                if r.selected == true { states.append("selected") }
                if let sub = r.subrole, Self.windowControlSubroles.contains(sub) { states.append("window-control") }
                var value: String? = nil
                if ["checkbox", "radio", "switch", "tab"].contains(mapped) {
                    if r.value == "1" { states.append("checked") }
                } else if !secure {
                    value = r.value.map { String($0.prefix(300)) }
                } else if r.value?.isEmpty == false {
                    value = "••••"
                }
                let id = "a\(next)"
                next += 1
                map[id] = AXNode(f.el)
                elements.append(UIElement(
                    id: id, role: mapped, label: String(label.prefix(140)), value: value, context: context == label ? nil : context,
                    states: states, frame: fr, inViewport: fr.intersects(winFrame), secure: secure, order: fr.minY * 10_000 + fr.minX))
                // Rows/cells/menu items: keep descending only a little (their texts are already in the label).
                if mapped == "row" || mapped == "cell" || mapped == "button" || mapped == "link" || mapped == "menuitem" { continue }
            }
            guard f.depth < 40 else { continue }
            for c in r.children.reversed() { stack.append(Frame(el: c, depth: f.depth + 1, context: context)) }
        }
        handles.set(map)
        var obs = Observation(layer: .ax, app: target.name, bundleID: target.bundleID, pid: target.pid, windowTitle: windowTitle,
                              windowFrame: winFrame, elements: elements, texts: texts, truncated: truncated)
        obs.perceiveMs = Int((ContinuousClock.now - t0).milliseconds)
        return (obs, webReady)
    }

    static func childTexts(_ kids: [AXUIElement], limit: Int) -> [String] {
        var out: [String] = []
        var stack = kids.reversed().map { ($0, 0) }
        var n = 0
        while let (e, d) = stack.popLast(), out.count < limit, n < 40 {
            n += 1
            guard let r = read(e) else { continue }
            if r.role == "AXStaticText" || r.role == "AXTextField", let t = r.value ?? r.title, !t.isEmpty {
                out.append(String(t.prefix(80)))
            } else if d < 3 {
                stack.append(contentsOf: r.children.reversed().map { ($0, d + 1) })
            }
        }
        return out
    }
}

/// Finds, launches and focuses apps.
public enum AppTargeting {
    /// The app the owner is looking at: the frontmost regular app that isn't Omi itself (Omi's panel never steals the
    /// target), falling back to the topmost on-screen window's owner.
    public static func frontmost(excluding ownBundle: String? = Bundle.main.bundleIdentifier) -> TargetApp? {
        let own = ProcessInfo.processInfo.processIdentifier
        if let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != own, app.bundleIdentifier != ownBundle,
           app.bundleIdentifier != OmiIdentifiers.bundleID {
            return TargetApp(name: app.localizedName ?? "App", bundleID: app.bundleIdentifier, pid: app.processIdentifier)
        }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for w in list where (w[kCGWindowLayer as String] as? Int) == 0 {
            guard let pid = w[kCGWindowOwnerPID as String] as? pid_t, pid != own,
                  let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier != OmiIdentifiers.bundleID else { continue }
            return TargetApp(name: app.localizedName ?? "App", bundleID: app.bundleIdentifier, pid: pid)
        }
        return nil
    }

    /// A running app whose name matches (case-insensitive, prefix or contains).
    public static func running(named name: String) -> TargetApp? {
        let q = name.lowercased().trimmingCharacters(in: .whitespaces)
        let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let pick = apps.first { $0.localizedName?.lowercased() == q || $0.bundleIdentifier?.lowercased() == q }
            ?? apps.first { $0.localizedName?.lowercased().hasPrefix(q) == true }
            ?? apps.first { $0.localizedName?.lowercased().contains(q) == true }
        return pick.map { TargetApp(name: $0.localizedName ?? name, bundleID: $0.bundleIdentifier, pid: $0.processIdentifier) }
    }

    /// Opens (or switches to) an app by name and waits until it is frontmost with a window. A running app without a
    /// window (Finder, Terminal and Chrome keep running with none) gets one through `ensureWindow`.
    public static func open(_ name: String, chromeProfile: String? = nil, timeout: Duration = .seconds(6)) async throws -> TargetApp {
        if let app = running(named: name) {
            try await activate(app)
            return try await ensureWindow(app, chromeProfile: chromeProfile, timeout: timeout)
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-a", name]
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw ComputerError.appNotFound(name) }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let app = running(named: name), AXPerceiver.window(of: app.pid) != nil {
                try await activate(app)
                return app
            }
            try await Task.sleep(for: .milliseconds(120))
        }
        if let app = running(named: name) { return try await ensureWindow(app, chromeProfile: chromeProfile, timeout: .seconds(4)) }
        throw ComputerError.appNotFound(name)
    }

    // MARK: Windows

    /// What brings up a window for an app that is running without one.
    public enum WindowRecipe: Sendable, Equatable {
        /// The Dock-click "reopen" event: Finder, Terminal and most apps open a window on it.
        case reopen
        /// Chrome: `open -na "Google Chrome" --args --new-window [--profile-directory=X]`.
        case chromeNewWindow(profileDirectory: String?)
    }

    public static func windowRecipe(bundleID: String?, chromeProfile: String? = nil) -> WindowRecipe {
        bundleID == TargetApp.chromeBundleID ? .chromeNewWindow(profileDirectory: chromeProfile) : .reopen
    }

    /// `/usr/bin/open` arguments for a new Chrome window, optionally in a profile ("Default", "Profile 1").
    public static func chromeNewWindowArguments(profileDirectory: String?) -> [String] {
        var args = ["-na", "Google Chrome", "--args", "--new-window"]
        if let dir = profileDirectory?.trimmingCharacters(in: .whitespaces), !dir.isEmpty { args.append("--profile-directory=\(dir)") }
        return args
    }

    /// AppleScript that opens a window when the reopen event wasn't enough (nil: nothing app-specific).
    public static func newWindowScript(bundleID: String?) -> String? {
        switch bundleID {
        case "com.apple.finder": "tell application \"Finder\" to make new Finder window"
        case "com.apple.Terminal": "tell application \"Terminal\" to do script \"\""
        default: nil
        }
    }

    /// The app has a usable (not minimized) AX window.
    public static func hasWindow(_ app: TargetApp) -> Bool {
        guard let w = AXPerceiver.window(of: app.pid) else { return false }
        let minimized: Bool? = w.attr(kAXMinimizedAttribute)
        return minimized != true
    }

    /// Makes sure `app` shows a window: un-minimizes one, else sends the reopen event (Chrome: a new window in the
    /// requested profile), then polls up to `timeout`. Throws `noWindow` only when nothing appeared.
    @discardableResult
    public static func ensureWindow(_ app: TargetApp, chromeProfile: String? = nil, timeout: Duration = .seconds(6)) async throws -> TargetApp {
        if hasWindow(app) { return app }
        if let w = AXPerceiver.window(of: app.pid) {
            AXUIElementSetAttributeValue(w.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            try await Task.sleep(for: .milliseconds(250))
            if hasWindow(app) { try? await activate(app); return app }
        }
        switch windowRecipe(bundleID: app.bundleID, chromeProfile: chromeProfile) {
        case .chromeNewWindow(let dir): runOpen(chromeNewWindowArguments(profileDirectory: dir))
        case .reopen: await reopen(app)
        }
        let deadline = ContinuousClock.now + timeout
        var nudged = false
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let current = refreshed(app)
            if hasWindow(current) {
                try? await activate(current)
                return current
            }
            if !nudged, ContinuousClock.now - (deadline - timeout) > .seconds(2) {
                nudged = true
                if let script = newWindowScript(bundleID: current.bundleID) { runOsascript(script) }
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw ComputerError.noWindow(app.name)
    }

    /// The same app after a relaunch (pid may change); the original when it can't be found.
    static func refreshed(_ app: TargetApp) -> TargetApp {
        if NSRunningApplication(processIdentifier: app.pid)?.isTerminated == false { return app }
        if let b = app.bundleID, let r = NSRunningApplication.runningApplications(withBundleIdentifier: b).first {
            return TargetApp(name: r.localizedName ?? app.name, bundleID: b, pid: r.processIdentifier)
        }
        return running(named: app.name) ?? app
    }

    /// Dock-click semantics: `openApplication` on a running app sends it the reopen Apple event.
    static func reopen(_ app: TargetApp) async {
        if let b = app.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        } else {
            runOpen(["-a", app.name])
        }
    }

    static func runOpen(_ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = args
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    static func runOsascript(_ script: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    /// Brings an app to the front (activation can be refused for background agents, so AX `AXFrontmost` and
    /// `open -a` are the fallbacks).
    public static func activate(_ app: TargetApp) async throws {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid { return }
        NSRunningApplication(processIdentifier: app.pid)?.activate()
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(60))
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid { return }
        }
        AXUIElementSetAttributeValue(AXUIElementCreateApplication(app.pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(60))
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.pid { return }
        }
        // `open -b` is ambiguous when two instances share a bundle (a second Chrome): raise the window instead.
        if let w = AXPerceiver.window(of: app.pid) { AXUIElementPerformAction(w.element, kAXRaiseAction as CFString) }
        let instances = app.bundleID.map { NSRunningApplication.runningApplications(withBundleIdentifier: $0).count } ?? 0
        if let bundle = app.bundleID, instances == 1 {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["-b", bundle]
            try? p.run()
            p.waitUntilExit()
            try await Task.sleep(for: .milliseconds(200))
        }
    }
}

public enum ComputerError: Error, Equatable, Sendable {
    case permission(String)
    case noWindow(String)
    case appNotFound(String)
    case notConnected
    case unsupported(String)

    public var message: String {
        switch self {
        case .permission(let p): "Omi needs \(p) permission for this. Turn it on in System Settings, Privacy and Security, \(p)."
        case .noWindow(let a): "\(a) has no open window."
        case .appNotFound(let a): "I couldn't find an app called \(a)."
        case .notConnected: "Chrome isn't connected to Omi."
        case .unsupported(let s): s
        }
    }
}
