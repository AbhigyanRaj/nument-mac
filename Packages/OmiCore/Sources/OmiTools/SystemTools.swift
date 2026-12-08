import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import IOKit.ps
import OmiFoundation

/// System controls (Step 16.2). Each call verifies by reading state back where possible.
public enum SystemTools {
    // MARK: volume (Core Audio, default output device)

    public static func outputVolume() -> Int? {
        guard let dev = defaultOutputDevice() else { return nil }
        var vol = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                              mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &vol) == noErr else { return nil }
        return Int((vol * 100).rounded())
    }

    public static func setVolume(_ level: Int) -> ToolResult {
        let previous = outputVolume()
        let clamped = max(0, min(100, level))
        guard let dev = defaultOutputDevice() else { return .fail("No audio output device.") }
        var vol = Float32(clamped) / 100
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                              mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &vol)
        if clamped > 0 { _ = setMuted(false) }
        guard status == noErr else { return .fail("Couldn't change the volume.") }
        let now = outputVolume()
        let ok = now.map { abs($0 - clamped) <= 2 } ?? false
        return ToolResult(ok: true, summary: "Volume \(clamped).", data: ["level": .number(Double(clamped))],
                          verification: ok ? .verified : .unverified("read-back \(now ?? -1)"),
                          undo: previous.map { .setVolume($0) })
    }

    public static func changeVolume(by delta: Int) -> ToolResult { setVolume((outputVolume() ?? 50) + delta) }

    @discardableResult
    public static func setMuted(_ muted: Bool) -> Bool {
        guard let dev = defaultOutputDevice() else { return false }
        var value = UInt32(muted ? 1 : 0)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    /// Current mute state of the default output (nil = not readable).
    public static func isMuted() -> Bool? {
        guard let dev = defaultOutputDevice() else { return nil }
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    static func defaultOutputDevice() -> AudioDeviceID? {
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr, dev != 0 else { return nil }
        return dev
    }

    // MARK: battery

    public static func battery() -> ToolResult {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef],
              let first = list.first,
              let desc = IOPSGetPowerSourceDescription(info, first)?.takeUnretainedValue() as? [String: Any],
              let cap = desc[kIOPSCurrentCapacityKey] as? Int else { return .fail("No battery found.") }
        let charging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
        return .ok("Battery is at \(cap)%\(charging ? " and charging" : "").", data: ["percent": .number(Double(cap)), "charging": .bool(charging)])
    }

    // MARK: display / lock / screenshot

    /// Locks the screen at once (the login framework's SACLockScreenImmediate, what Ctrl-Cmd-Q calls). No dialogs.
    public static func lockScreen() -> ToolResult {
        guard let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let sym = dlsym(h, "SACLockScreenImmediate") else { return .fail("Couldn't lock the screen.") }
        typealias Lock = @convention(c) () -> Int32
        _ = unsafeBitCast(sym, to: Lock.self)()
        return .ok("Locked.", verified: false)
    }

    /// The Wi-Fi hardware port's device (usually en0).
    static func wifiDevice() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        p.arguments = ["-listallhardwareports"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let lines = out.components(separatedBy: "\n")
        guard let i = lines.firstIndex(where: { $0.contains("Wi-Fi") || $0.contains("AirPort") }), i + 1 < lines.count,
              lines[i + 1].hasPrefix("Device: ") else { return nil }
        return String(lines[i + 1].dropFirst("Device: ".count)).trimmingCharacters(in: .whitespaces)
    }

    public static func setWiFi(on: Bool) -> ToolResult {
        guard let dev = wifiDevice() else { return .fail("No Wi-Fi on this Mac.") }
        return run("/usr/sbin/networksetup", ["-setairportpower", dev, on ? "on" : "off"])
            ? .ok("Wi-Fi \(on ? "on" : "off").", verified: false) : .fail("Couldn't change Wi-Fi.")
    }

    /// The built-in display's brightness (0–100) through DisplayServices: no permission, no dialog. nil on Macs
    /// whose main display it can't drive (most external monitors).
    public static func brightness() -> Int? {
        guard let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
              let sym = dlsym(h, "DisplayServicesGetBrightness") else { return nil }
        typealias Get = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
        var value: Float = 0
        guard unsafeBitCast(sym, to: Get.self)(CGMainDisplayID(), &value) == 0 else { return nil }
        return Int((value * 100).rounded())
    }

    public static func setBrightness(_ level: Int) -> ToolResult {
        let clamped = max(0, min(100, level))
        guard let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
              let sym = dlsym(h, "DisplayServicesSetBrightness") else { return .fail("I can't change the brightness on this Mac.") }
        typealias Set = @convention(c) (UInt32, Float) -> Int32
        guard unsafeBitCast(sym, to: Set.self)(CGMainDisplayID(), Float(clamped) / 100) == 0 else {
            return .fail("I can't change this display's brightness.")
        }
        return .ok("Brightness \(clamped).", data: ["level": .number(Double(clamped))])
    }

    public static func sleepDisplay() -> ToolResult {
        run("/usr/bin/pmset", ["displaysleepnow"]) ? .ok("Display off.", verified: false) : .fail("Couldn't turn the display off.")
    }

    public static func screenshot(mode: String = "full", reveal: Bool = false) -> ToolResult {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/Screenshots")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = dir.appendingPathComponent("Screenshot \(f.string(from: Date())).png")
        let flag = mode == "window" ? "-w" : mode == "selection" ? "-i" : "-x"
        _ = run("/usr/sbin/screencapture", [flag, url.path])
        guard FileManager.default.fileExists(atPath: url.path) else { return .fail("Screenshot cancelled.") }
        if reveal { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        return .ok("Saved a screenshot to Desktop/Screenshots.", data: ["path": .string(url.path)], undo: .deletePaths([url.path]))
    }

    // MARK: appearance (System Events)

    public static func setDarkMode(_ dark: Bool) async -> ToolResult {
        let result = await AppleScriptRunner.shared.run("""
            tell application "System Events" to tell appearance preferences
                set prev to dark mode
                set dark mode to \(dark)
                return (prev as string) & "|" & (dark mode as string)
            end tell
            """)
        switch result {
        case .success(let s):
            let parts = s.split(separator: "|").map(String.init)
            let prev = parts.first ?? ""
            let now = parts.count > 1 ? parts[1] : ""
            guard now == String(dark) else {
                return ToolResult(ok: true, summary: "I asked for \(dark ? "dark" : "light") mode, but it didn't change.", data: .null,
                                  verification: .unverified("read-back \(now)"), undo: nil)
            }
            return .ok(dark ? "Dark mode on." : "Light mode on.", undo: .setAppearanceDark(prev == "true"))
        case .failure(let e): return .fail(e.localizedDescription)
        }
    }

    // MARK: helpers

    @discardableResult
    static func run(_ path: String, _ args: [String]) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        do { try p.run(); p.waitUntilExit(); return p.terminationStatus == 0 } catch { return false }
    }
}

/// Serial AppleScript execution (NSAppleScript is not thread-safe). Scripts are compiled once and cached.
public actor AppleScriptRunner {
    public static let shared = AppleScriptRunner()
    private var cache: [String: NSAppleScript] = [:]

    public enum ScriptError: LocalizedError, Equatable {
        case failed(String, Int)
        public var errorDescription: String? {
            if case .failed(let m, let code) = self {
                return code == -1743 ? "Omi isn't allowed to control that app yet. Allow it in System Settings → Privacy → Automation." : m
            }
            return nil
        }
    }

    private var warmed = false
    /// NSAppleScript isn't thread-safe: one script runs in-process at a time. A second one arriving meanwhile (parallel
    /// tool calls, a slow Reminders script) runs in its own osascript process instead of queueing behind it, so Notes no
    /// longer times out waiting on Reminders and two apps can be driven at once.
    private static let inProcessBusy = Mutex(false)

    public init() {}

    public nonisolated func run(_ source: String) async -> Result<String, ScriptError> {
        let mine = Self.inProcessBusy.withLock { b -> Bool in if b { return false }; b = true; return true }
        guard mine else { return await Self.runOutOfProcess(source) }
        defer { Self.inProcessBusy.withLock { $0 = false } }
        return await runInProcess(source)
    }

    static func runOutOfProcess(_ source: String, timeout: Duration = .seconds(30)) async -> Result<String, ScriptError> {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", source]
        let out = Pipe(), err = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return .failure(.failed(error.localizedDescription, -1)) }
        let deadline = ContinuousClock.now + timeout
        while p.isRunning {
            if ContinuousClock.now > deadline || Task.isCancelled { p.terminate(); return .failure(.failed("The script took too long.", -1)) }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let o = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let e = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        if p.terminationStatus == 0 { return .success(o) }
        let code = e.range(of: #"\((-?\d+)\)\s*$"#, options: .regularExpression).flatMap { Int(e[$0].filter { $0 == "-" || $0.isNumber }) } ?? -1
        return .failure(.failed(e.trimmingCharacters(in: .whitespacesAndNewlines), code))
    }

    private func runInProcess(_ source: String) async -> Result<String, ScriptError> {
        // The first NSAppleScript use must happen on the main thread (it loads the OSA component there); off-main it
        // can block forever, which looked like "Spotify didn't answer" or a tool timeout.
        if !warmed {
            warmed = true
            await MainActor.run {
                var e: NSDictionary?
                _ = NSAppleScript(source: "return 1")?.executeAndReturnError(&e)
            }
        }
        let script: NSAppleScript
        if let cached = cache[source] { script = cached } else {
            guard let s = NSAppleScript(source: source) else { return .failure(.failed("Bad script", -1)) }
            var err: NSDictionary?
            s.compileAndReturnError(&err)
            cache[source] = s
            script = s
        }
        var err: NSDictionary?
        let out = script.executeAndReturnError(&err)
        if let err {
            return .failure(.failed(err[NSAppleScript.errorMessage] as? String ?? "AppleScript error",
                                    err[NSAppleScript.errorNumber] as? Int ?? -1))
        }
        return .success(out.stringValue ?? "")
    }
}

// MARK: - System Settings deep links

/// Spoken pane names → `x-apple.systempreferences:` URLs (macOS 13+ pane identifiers). Pure, so it is unit-tested.
public enum SettingsLinks {
    /// The pane as it reads in "Opened X settings": filler like "settings", "system", "mac ki", "kholo" removed;
    /// "" when nothing specific is left (open System Settings itself).
    public static func spokenPane(_ pane: String) -> String {
        let filler: Set<String> = ["settings", "setting", "system", "preferences", "prefs", "mac", "macos", "my", "the", "ki", "ka",
                                   "ke", "kholo", "khol", "do", "open", "app", "page", "pane"]
        let words = pane.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "-" }.map(String.init).filter { !filler.contains($0) }
        return words.joined(separator: " ")
    }

    static let base = "x-apple.systempreferences:"
    static let privacy = "com.apple.settings.PrivacySecurity.extension"
    /// Most specific first: "screen recording" must win over "screen".
    static let panes: [(words: [String], id: String)] = [
        (["accessibility permission", "accessibility access"], "\(privacy)?Privacy_Accessibility"),
        (["screen recording", "screen capture"], "\(privacy)?Privacy_ScreenCapture"),
        (["microphone permission", "microphone access", "mic permission"], "\(privacy)?Privacy_Microphone"),
        (["camera permission", "camera access"], "\(privacy)?Privacy_Camera"),
        (["automation"], "\(privacy)?Privacy_Automation"),
        (["full disk access", "full disk"], "\(privacy)?Privacy_AllFiles"),
        (["input monitoring"], "\(privacy)?Privacy_ListenEvent"),
        (["location services", "location"], "\(privacy)?Privacy_LocationServices"),
        (["privacy", "security"], privacy),
        (["wi-fi", "wifi", "wi fi", "wireless"], "com.apple.wifi-settings-extension"),
        (["bluetooth"], "com.apple.BluetoothSettings"),
        (["network", "vpn"], "com.apple.Network-Settings.extension"),
        (["sound", "audio", "volume", "output", "input"], "com.apple.Sound-Settings.extension"),
        (["display", "displays", "monitor", "night shift", "resolution"], "com.apple.Displays-Settings.extension"),
        (["battery", "power", "energy"], "com.apple.Battery-Settings.extension"),
        (["notifications", "notification"], "com.apple.Notifications-Settings.extension"),
        (["focus", "do not disturb", "dnd"], "com.apple.Focus-Settings.extension"),
        (["keyboard", "dictation"], "com.apple.Keyboard-Settings.extension"),
        (["trackpad"], "com.apple.Trackpad-Settings.extension"),
        (["mouse"], "com.apple.Mouse-Settings.extension"),
        (["software update", "update", "updates", "macos update"], "com.apple.Software-Update-Settings.extension"),
        (["storage", "disk space"], "com.apple.settings.Storage"),
        (["login items", "startup apps", "open at login"], "com.apple.LoginItems-Settings.extension"),
        (["appearance", "dark mode", "light mode", "accent color"], "com.apple.Appearance-Settings.extension"),
        (["wallpaper", "background", "desktop picture"], "com.apple.Wallpaper-Settings.extension"),
        (["screen saver", "screensaver"], "com.apple.ScreenSaver-Settings.extension"),
        (["lock screen", "screen lock", "password after sleep"], "com.apple.Lock-Screen-Settings.extension"),
        (["control center", "control centre", "menu bar"], "com.apple.ControlCenter-Settings.extension"),
        (["desktop & dock", "desktop and dock", "dock", "mission control", "hot corners"], "com.apple.Desktop-Settings.extension"),
        (["date & time", "date and time", "time zone", "timezone", "clock"], "com.apple.Date-Time-Settings.extension"),
        (["language", "region", "language & region"], "com.apple.Localization-Settings.extension"),
        (["users", "user accounts", "groups"], "com.apple.Users-Groups-Settings.extension"),
        (["touch id", "fingerprint", "passwords"], "com.apple.Touch-ID-Settings.extension"),
        (["accessibility"], "com.apple.Accessibility-Settings.extension"),
        (["sharing", "airdrop", "screen sharing", "file sharing"], "com.apple.Sharing-Settings.extension"),
        (["time machine", "backup"], "com.apple.Time-Machine-Settings.extension"),
        (["general", "about", "about this mac"], "com.apple.SystemProfiler.AboutExtension"),
        (["siri", "apple intelligence"], "com.apple.Siri-Settings.extension"),
        (["printers", "printer", "scanners"], "com.apple.Print-Scan-Settings.extension"),
        (["internet accounts", "accounts", "mail accounts"], "com.apple.Internet-Accounts-Settings.extension"),
        (["screen time"], "com.apple.Screen-Time-Settings.extension"),
    ]

    /// The deep link for a spoken pane name; nil when nothing matches (open System Settings itself).
    public static func url(for pane: String) -> URL? {
        let q = " " + pane.lowercased().replacingOccurrences(of: "settings", with: " ").split(whereSeparator: { $0 == " " || $0 == "," })
            .joined(separator: " ") + " "
        let best = panes.flatMap { p in p.words.map { (word: $0, id: p.id) } }
            .filter { q.contains(" \($0.word) ") }
            .max { $0.word.count < $1.word.count }
        return best.flatMap { URL(string: base + $0.id) }
    }
}
