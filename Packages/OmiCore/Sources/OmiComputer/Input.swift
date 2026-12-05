import AppKit
import CoreGraphics
import Foundation
import OmiFoundation

/// Synthetic mouse and keyboard at the HID tap: the foreground last resort (moves the pointer briefly, needs the app in
/// front). Background input goes through `InputRouter` / `BackgroundInput` first. Needs Accessibility. Points are
/// global, top-left origin.
public enum InputSynth {
    static var source: CGEventSource? {
        let s = CGEventSource(stateID: .hidSystemState)
        s?.userData = OmiEventTag.value   // Omi's own event: the gesture tap ignores it
        return s
    }

    /// Posts an event tagged as Omi's (see `OmiEventTag`).
    static func post(_ e: CGEvent?) {
        guard let e else { return }
        e.setIntegerValueField(.eventSourceUserData, value: OmiEventTag.value)
        e.post(tap: .cghidEventTap)
    }

    /// Where the owner's pointer is now (global, top-left origin).
    static var pointer: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    /// Puts the owner's pointer back where it was after a synthetic click, without generating a move event.
    static func restorePointer(_ p: CGPoint) {
        CGWarpMouseCursorPosition(p)
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    public static func move(to p: CGPoint) {
        post(CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left))
    }

    /// Clicks at `p`, then returns the owner's pointer to where it was (the visible Omi cursor shows the click).
    public static func click(at p: CGPoint, button: CGMouseButton = .left, count: Int = 1) async {
        let (down, up): (CGEventType, CGEventType) = button == .right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        let home = pointer
        move(to: p)
        try? await Task.sleep(for: .milliseconds(25))
        for i in 1...max(1, count) {
            let d = CGEvent(mouseEventSource: source, mouseType: down, mouseCursorPosition: p, mouseButton: button)
            d?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            post(d)
            let u = CGEvent(mouseEventSource: source, mouseType: up, mouseCursorPosition: p, mouseButton: button)
            u?.setIntegerValueField(.mouseEventClickState, value: Int64(i))
            post(u)
            if i < count { try? await Task.sleep(for: .milliseconds(40)) }
        }
        try? await Task.sleep(for: .milliseconds(20))
        restorePointer(home)
    }

    public static func drag(from a: CGPoint, to b: CGPoint) async {
        let home = pointer
        move(to: a)
        post(CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: a, mouseButton: .left))
        for i in 1...12 {
            let t = Double(i) / 12
            let p = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            post(CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left))
            try? await Task.sleep(for: .milliseconds(12))
        }
        post(CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: b, mouseButton: .left))
        restorePointer(home)
    }

    /// Scrolls by `lines` (positive = down) with the pointer at `p`, then puts the owner's pointer back.
    public static func scroll(at p: CGPoint, lines: Int32, horizontal: Int32 = 0) {
        let home = pointer
        move(to: p)
        post(CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2, wheel1: -lines, wheel2: -horizontal, wheel3: 0))
        restorePointer(home)
    }

    /// Types text as Unicode in small chunks (checks cancellation between chunks so "stop" interrupts long text).
    public static func type(_ text: String) async throws {
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            try Task.checkCancellation()
            let chunk = Array(units[i..<min(i + 16, units.count)])
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                e?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
                post(e)
            }
            i += 16
            try await Task.sleep(for: .milliseconds(8))
        }
    }

    /// Presses a combo like "cmd+shift+t", "enter", "escape", "cmd+a".
    public static func key(_ combo: String) throws {
        guard let parsed = parse(combo) else { throw ComputerError.unsupported("Unknown key \(combo).") }
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: source, virtualKey: parsed.code, keyDown: down)
            e?.flags = parsed.flags
            post(e)
        }
    }

    static let named: [String: CGKeyCode] = [
        "enter": 36, "return": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
        "forwarddelete": 117, "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125,
        "up": 126, "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109,
        "f11": 103, "f12": 111,
    ]
    static let letters: [Character: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
        "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
        "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    ]

    /// "cmd+shift+t" → (keycode, flags). Accepts cmd/command/⌘, ctrl/control, alt/opt/option, shift, fn.
    public static func parse(_ combo: String) -> (code: CGKeyCode, flags: CGEventFlags)? {
        let parts = combo.lowercased().replacingOccurrences(of: " ", with: "").split(separator: "+").map(String.init)
        guard var keyName = parts.last, !keyName.isEmpty else { return nil }
        keyName = keyName.replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
        let aliases = ["arrowdown": "down", "arrowup": "up", "arrowleft": "left", "arrowright": "right", "pgdn": "pagedown",
                       "pgup": "pageup", "backspace": "delete", "del": "forwarddelete", "ret": "return", "spacebar": "space"]
        keyName = aliases[keyName] ?? keyName
        var flags: CGEventFlags = []
        for m in parts.dropLast() {
            switch m {
            case "cmd", "command", "⌘", "meta": flags.insert(.maskCommand)
            case "ctrl", "control", "⌃": flags.insert(.maskControl)
            case "alt", "opt", "option", "⌥": flags.insert(.maskAlternate)
            case "shift", "⇧": flags.insert(.maskShift)
            case "fn": flags.insert(.maskSecondaryFn)
            default: return nil
            }
        }
        if let c = named[keyName] { return (c, flags) }
        if keyName.count == 1, let ch = keyName.first, let c = letters[ch] { return (c, flags) }
        return nil
    }
}
