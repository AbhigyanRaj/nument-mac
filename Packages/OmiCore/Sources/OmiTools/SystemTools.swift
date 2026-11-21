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

    public func run(_ source: String) async -> Result<String, ScriptError> {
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
