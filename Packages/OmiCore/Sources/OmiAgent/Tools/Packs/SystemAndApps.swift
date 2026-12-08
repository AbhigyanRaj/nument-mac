import AppKit
import Foundation
import OmiFoundation
import OmiLLM
import OmiResolve
import OmiTools

/// System controls (Step 16.2).
enum SystemPack {
    static let all: [ToolDefinition] = [setVolume, changeVolume, getVolume, mute, battery, screenshot, darkMode, sleepDisplay, setBrightness, lockScreen, wifi, openSettings, now, timer, cancelTimer]

    static let getVolume = ToolDefinition(
        name: "system.get_volume", description: "The Mac's current output volume (0–100) and whether it's muted.",
        schema: .object([]), risk: .safe, timeout: .seconds(3), pack: .system
    ) { _, _ in
        guard let level = SystemTools.outputVolume() else { return .fail("I can't read the volume of this output device.") }
        let muted = SystemTools.isMuted() == true
        return .ok(muted ? "Volume is \(level), but sound is muted." : "Volume is \(level).",
                   data: ["level": .number(Double(level)), "muted": .bool(muted)])
    }

    static let openSettings = ToolDefinition(
        name: "system.open_settings",
        description: "Open a System Settings pane directly: wifi, bluetooth, sound, displays, battery, notifications, focus, "
            + "keyboard, privacy (or a permission: accessibility, screen recording, microphone), software update, storage, "
            + "login items, wallpaper, lock screen… Only opens it; the owner changes the setting.",
        schema: .object([.init("pane", .string(description: "The pane as the owner said it, e.g. 'bluetooth', 'screen recording'"))]),
        risk: .safe, timeout: .seconds(10), pack: .system, sideEffects: true
    ) { args, _ in
        let pane = try ToolKit.required(args, "pane")
        let link = SettingsLinks.url(for: pane)
        let target = link ?? URL(fileURLWithPath: "/System/Applications/System Settings.app")
        guard NSWorkspace.shared.open(target) else { return .fail("Couldn't open System Settings.") }
        for _ in 0..<30 {
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences" { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences"
        let name = SettingsLinks.spokenPane(pane)
        let summary = name.isEmpty ? "Opened System Settings."
            : link == nil ? "Opened System Settings. I don't know a \(name) page." : "Opened \(name) settings."
        return .ok(summary, verified: front && (link != nil || name.isEmpty))
    }

    static let setVolume = ToolDefinition(
        name: "system.set_volume", description: "Set the Mac's output volume (0–100).",
        schema: .object([.init("level", .integer(minimum: 0, maximum: 100))]), risk: .reversible, timeout: .seconds(5),
        pack: .system
    ) { args, _ in
        guard let level = args.int("level") else { throw ToolError.badArguments("level") }
        return SystemTools.setVolume(level)
    }

    static let changeVolume = ToolDefinition(
        name: "system.change_volume", description: "Turn the volume up or down by a step (e.g. 10 or -10).",
        schema: .object([.init("delta", .integer(minimum: -100, maximum: 100))]), risk: .reversible, timeout: .seconds(5),
        pack: .system
    ) { args, _ in
        guard let delta = args.int("delta") else { throw ToolError.badArguments("delta") }
        return SystemTools.changeVolume(by: delta)
    }

    static let mute = ToolDefinition(
        name: "system.mute", description: "Mute or unmute the Mac's sound.",
        schema: .object([.init("on", .boolean(description: "true = mute"))]), risk: .reversible, timeout: .seconds(5),
        pack: .system
    ) { args, _ in
        let on = args.bool("on") ?? true
        guard SystemTools.setMuted(on) else { return .fail("Couldn't change mute.") }
        return SystemTools.isMuted() == on ? .ok(on ? "Muted." : "Unmuted.")
            : .ok(on ? "I tried to mute, but the sound still shows on." : "I tried to unmute, but it still shows muted.", verified: false)
    }

    static let battery = ToolDefinition(
        name: "system.battery", description: "Battery level and charging state.", schema: .object([]), risk: .safe,
        timeout: .seconds(3), pack: .system
    ) { _, _ in SystemTools.battery() }

    static let screenshot = ToolDefinition(
        name: "system.screenshot", description: "Take a screenshot (saved to Desktop/Screenshots).",
        schema: .object([.init("mode", .string(enumValues: ["full", "window", "selection"]), required: false)]),
        risk: .reversible, timeout: .seconds(60), pack: .system
    ) { args, _ in
        let mode = args.string("mode") ?? args.string("area") ?? "full"
        return SystemTools.screenshot(mode: mode)
    }

    static let darkMode = ToolDefinition(
        name: "system.dark_mode", description: "Turn dark mode on or off.",
        schema: .object([.init("on", .boolean(description: "true = dark"))]), risk: .reversible, timeout: .seconds(8),
        pack: .system
    ) { args, _ in
        await SystemTools.setDarkMode(args.bool("on") ?? true)
    }

    static let sleepDisplay = ToolDefinition(
        name: "system.sleep_display", description: "Turn the display off now.", schema: .object([]), risk: .safe,
        timeout: .seconds(5), pack: .system, sideEffects: true
    ) { _, _ in SystemTools.sleepDisplay() }

    /// Rules-only (hidden from the model): "lock my mac", "wifi off".
    static let setBrightness = ToolDefinition(
        name: "system.set_brightness", description: "Set the screen brightness (level 0–100) or change it by a step (delta, e.g. 10 or -10).",
        schema: .object([.init("level", .integer(minimum: 0, maximum: 100), required: false),
                         .init("delta", .integer(minimum: -100, maximum: 100), required: false)]),
        risk: .reversible, timeout: .seconds(3), pack: .system, sideEffects: true
    ) { args, _ in
        if let level = args.int("level") { return SystemTools.setBrightness(level) }
        guard let delta = args.int("delta") else { throw ToolError.badArguments("level") }
        guard let now = SystemTools.brightness() else { return .fail("I can't read this display's brightness.") }
        return SystemTools.setBrightness(now + delta)
    }

    static let lockScreen = ToolDefinition(
        name: "system.lock_screen", description: "Lock the screen now.", schema: .object([]), risk: .safe,
        timeout: .seconds(3), pack: .hidden, sideEffects: true
    ) { _, _ in SystemTools.lockScreen() }

    static let wifi = ToolDefinition(
        name: "system.wifi", description: "Turn Wi-Fi on or off.", schema: .object([.init("on", .string(enumValues: ["on", "off"]))]),
        risk: .reversible, timeout: .seconds(8), pack: .hidden, sideEffects: true
    ) { args, _ in SystemTools.setWiFi(on: args.string("on") != "off") }

    /// Rules-only ("what time is it"): the model already has the time in "Now".
    /// Countdown timers that live in Omi: at zero they chime and show a notification.
    static let timers = Mutex<[String: Task<Void, Never>]>([:])

    static let timer = ToolDefinition(
        name: "system.timer", description: "Start a countdown timer (e.g. 'timer for 5 minutes'); chimes and notifies at zero.",
        schema: .object([.init("seconds", .integer(description: "Length in seconds")),
                         .init("label", .string(description: "What it's for, e.g. 'tea'"), required: false)]),
        risk: .safe, timeout: .seconds(2), pack: .system, sideEffects: true
    ) { args, _ in
        guard let secs = args.int("seconds"), secs > 0, secs <= 86_400 else { return .fail("How long should the timer be?") }
        let label = args.string("label") ?? "Timer"
        let task = Task.detached {
            try? await Task.sleep(for: .seconds(secs))
            guard !Task.isCancelled else { return }
            await MainActor.run { for i in 0..<3 { DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 1.2) { NSSound(named: "Glass")?.play() } } }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            let safe = label.replacingOccurrences(of: "\"", with: "'")
            p.arguments = ["-e", "display notification \"\(safe) is done\" with title \"Nument timer\""]
            try? p.run()
            _ = timers.withLock { $0.removeValue(forKey: label.lowercased()) }
        }
        timers.withLock { $0[label.lowercased()]?.cancel(); $0[label.lowercased()] = task }
        let m = secs / 60, sLeft = secs % 60
        let span = m > 0 ? "\(m) minute\(m == 1 ? "" : "s")\(sLeft > 0 ? " \(sLeft) seconds" : "")" : "\(secs) seconds"
        return .ok("Timer set for \(span).")
    }

    static let cancelTimer = ToolDefinition(
        name: "system.cancel_timer", description: "Stop a running timer (all, or the one with this label).",
        schema: .object([.init("label", .string(), required: false)]), risk: .safe, timeout: .seconds(2), pack: .system, sideEffects: true
    ) { args, _ in
        let n = timers.withLock { t -> Int in
            let keys = args.string("label").map { [$0.lowercased()] } ?? Array(t.keys)
            var c = 0
            for k in keys { if let task = t.removeValue(forKey: k) { task.cancel(); c += 1 } }
            return c
        }
        return n == 0 ? .fail("No timer is running.") : .ok("Stopped \(n == 1 ? "the timer" : "\(n) timers").")
    }

    static let now = ToolDefinition(
        name: "system.now", description: "Current time or date.",
        schema: .object([.init("what", .string(enumValues: ["time", "date"]), required: false)]), risk: .safe,
        timeout: .seconds(1), pack: .hidden
    ) { args, ctx in
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_IN")
        f.timeZone = TimeZone(identifier: "Asia/Kolkata")
        if args.string("what") == "date" {
            f.dateFormat = "EEEE, d MMMM"
            return .ok("It's \(f.string(from: ctx.clock.now)).")
        }
        f.dateFormat = "h:mm a"
        return .ok("It's \(f.string(from: ctx.clock.now)).")
    }
}

/// Apps and windows (Step 16.3). `apps.open` is core.
enum AppsPack {
    static let all: [ToolDefinition] = [open, quit, hide, arrange]

    static let open = ToolDefinition(
        name: "apps.open", description: "Open (or switch to) an app, optionally with a file.",
        schema: .object([
            .init("app", .string(description: "App name as the owner said it, or a bundle ID")),
            .init("file", .string(description: "Absolute path of a file or folder to open with it, or a project name"), required: false),
        ]),
        risk: .safe, timeout: .seconds(10), pack: .core, sideEffects: true
    ) { args, ctx in
        let query = try ToolKit.required(args, "app")
        // "open gmail": a website, opened (or switched to) in Chrome.
        if AppResolver.isWebService(query), args.string("file") == nil, let chrome = ctx.services.chrome {
            return await chrome.openOrSearch(query, profile: nil)
        }
        switch await ToolKit.bundleID(for: query, ctx) {
        case .failure(let f): return f.result
        case .success(let app):
            let file = await ProjectDiscovery.directory(args.string("file"), ctx).map { URL(fileURLWithPath: $0) }
            var result = await AppTools.open(bundleID: app.id, file: file)
            if result.ok {
                let what = file.map { "\($0.lastPathComponent) in \(app.name)" } ?? app.name
                result.summary = result.verification == .verified ? "Opened \(what)." : "I asked \(app.name) to open, but it isn't in front yet."
            }
            return result
        }
    }

    static let quit = ToolDefinition(
        name: "apps.quit", description: "Quit an app. force = force quit (asks first).",
        schema: .object([.init("app", .string()), .init("force", .boolean(), required: false)]), risk: .reversible,
        timeout: .seconds(5), pack: .apps,
        dynamicRisk: { args in args.bool("force") == true ? DynamicRisk(.risky, reason: "Force quit loses unsaved work") : nil },
        preview: { args in
            PreviewText(
                title: "Force quit \(args.string("app") ?? "app")", spoken: "Force quit \(args.string("app") ?? "it")?",
                spokenHinglish: "\(args.string("app") ?? "इसे") फ़ोर्स क्विट कर दूँ?")
        }
    ) { args, ctx in
        let query = try ToolKit.required(args, "app")
        switch await ToolKit.bundleID(for: query, ctx) {
        case .failure(let f): return f.result
        case .success(let app):
            let force = args.bool("force") ?? false
            var result = await AppTools.quit(bundleID: app.id, force: force)
            if result.ok, result.data["noop"]?.boolValue != true {
                result.summary = result.verification == .verified ? "Closed \(app.name)." : "I asked \(app.name) to quit, but it's still open. It may be asking to save."
            }
            return result
        }
    }

    static let hide = ToolDefinition(
        name: "apps.hide", description: "Hide an app's windows.", schema: .object([.init("app", .string())]), risk: .safe,
        timeout: .seconds(5), pack: .apps, sideEffects: true
    ) { args, ctx in
        let query = try ToolKit.required(args, "app")
        switch await ToolKit.bundleID(for: query, ctx) {
        case .failure(let f): return f.result
        case .success(let app): return await AppTools.hide(bundleID: app.id)
        }
    }

    static let arrange = ToolDefinition(
        name: "windows.arrange", description: "Move/resize an app's front window (frontmost app if none given).",
        schema: .object([
            .init("app", .string(), required: false),
            .init("layout", .string(enumValues: AppTools.Layout.allCases.map(\.rawValue))),
        ]),
        risk: .reversible, timeout: .seconds(5), pack: .apps
    ) { args, ctx in
        guard let layout = args.string("layout").flatMap(AppTools.Layout.init(rawValue:)) else {
            throw ToolError.badArguments("layout")
        }
        var bundle: String?
        if let query = args.string("app") {
            switch await ToolKit.bundleID(for: query, ctx) {
            case .failure(let f): return f.result
            case .success(let app): bundle = app.id
            }
        }
        let target = bundle
        return await AppTools.arrange(bundleID: target, layout: layout)
    }
}
