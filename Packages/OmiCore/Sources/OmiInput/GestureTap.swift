import CoreGraphics
import Foundation
import OmiFoundation
import Synchronization

/// Listen-only CGEventTap on its own thread/run loop → GestureRecognizer → gestures on an AsyncStream.
/// Needs Input Monitoring permission (`CGPreflightListenEventAccess`). Also reports Esc and ⌘. presses.
public final class GestureTap: Sendable {
    public enum Signal: Sendable, Equatable { case gesture(Gesture, key: ModifierKey), escape, stop }

    public let signals: AsyncStream<Signal>
    private let sink: AsyncStream<Signal>.Continuation
    private let recognizers: Mutex<[GestureRecognizer]>
    /// CF objects are only touched from the tap thread or under this lock.
    private final class CFBox: @unchecked Sendable { var tap: CFMachPort?; var runLoop: CFRunLoop? }
    private let cf = Mutex(CFBox())

    /// One recognizer per gesture key (default: Control = dictation, Option = Omi; both single-tap).
    public init(recognizers: [GestureRecognizer] = [.init(key: .control, fasterSingleTap: true), .init(key: .option, fasterSingleTap: true)]) {
        self.recognizers = Mutex(recognizers)
        (signals, sink) = AsyncStream.makeStream(of: Signal.self)
    }

    public static var hasPermission: Bool { CGPreflightListenEventAccess() }
    @discardableResult public static func requestPermission() -> Bool { CGRequestListenEventAccess() }

    public func update(_ change: @Sendable (inout [GestureRecognizer]) -> Void) { recognizers.withLock { change(&$0) } }

    /// Starts the tap. Returns false if permission is missing or the tap couldn't be created.
    public func start() -> Bool {
        guard Self.hasPermission else { return false }
        let ready = DispatchSemaphore(value: 0)
        let ok = Mutex(false)
        let thread = Thread { [self] in
            let mask: CGEventMask = [CGEventType.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
                                     .mouseMoved, .leftMouseDragged]
                .reduce(0) { $0 | (1 << $1.rawValue) }
            let info = Unmanaged.passUnretained(self).toOpaque()
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                              eventsOfInterest: mask, callback: gestureTapCallback, userInfo: info) else {
                ready.signal(); return
            }
            let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
            let rl = CFRunLoopGetCurrent()
            CFRunLoopAddSource(rl, source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            cf.withLock { $0.tap = tap; $0.runLoop = rl }
            ok.withLock { $0 = true }
            ready.signal()
            // Timer to flush the double-tap window even without further events.
            let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent(), 0.02, 0, 0) { [weak self] _ in
                self?.tick()
            }
            CFRunLoopAddTimer(rl, timer, .commonModes)
            CFRunLoopRun()
        }
        thread.name = "omi.input.tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        return ok.withLock { $0 }
    }

    public func stop() {
        cf.withLock { box in
            if let tap = box.tap { CGEvent.tapEnable(tap: tap, enable: false) }
            if let rl = box.runLoop { CFRunLoopStop(rl) }
        }
    }

    fileprivate func reenable() {
        cf.withLock { box in if let tap = box.tap { CGEvent.tapEnable(tap: tap, enable: true) } }
        Log.app.info("event tap re-enabled")
    }

    private static var nowMs: Int64 { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

    fileprivate func tick() {
        let out = recognizers.withLock { rs -> [(Gesture, ModifierKey)] in
            var o: [(Gesture, ModifierKey)] = []
            for i in rs.indices where rs[i].pendingDeadline != nil { o += rs[i].tick(now: Self.nowMs).map { ($0, rs[i].key) } }
            return o
        }
        for (g, k) in out { sink.yield(.gesture(g, key: k)) }
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) {
        // Omi's own synthetic events: not the owner, never a shortcut (its Esc in a menu must not cancel Omi).
        if event.getIntegerValueField(.eventSourceUserData) == OmiEventTag.value { return }
        OwnerInput.noteActivity()
        if type == .mouseMoved || type == .leftMouseDragged { return }
        let now = Self.nowMs
        let keys = recognizers.withLock { $0.map(\.key) }
        let flags = event.flags
        var input: InputEvent?
        switch type {
        case .flagsChanged:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            var changed = Self.modifier(forKeycode: code)
            if changed == .rightOption, keys.contains(.option), !keys.contains(.rightOption) { changed = .option }
            let isDown = Self.isDown(changed, flags: flags)
            var others = flags.intersection([.maskShift, .maskAlternate, .maskCommand, .maskControl, .maskSecondaryFn])
            others.remove(Self.flag(for: changed))
            input = .init(.modifier(key: changed, isDown: isDown, otherModifiersDown: !others.isEmpty), at: now)
        case .keyDown:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            if code == 53 { sink.yield(.escape) }                                        // Esc
            if code == 47 && flags.contains(.maskCommand) { sink.yield(.stop) }         // ⌘.
            input = .init(.keyDown, at: now)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: input = .init(.mouseDown, at: now)
        case .scrollWheel: input = .init(.scroll, at: now)
        default: break
        }
        guard let input else { return }
        let out = recognizers.withLock { rs -> [(Gesture, ModifierKey)] in
            var o: [(Gesture, ModifierKey)] = []
            for i in rs.indices { o += rs[i].handle(input).map { ($0, rs[i].key) } }
            return o
        }
        for (g, k) in out { sink.yield(.gesture(g, key: k)) }
    }

    static func modifier(forKeycode code: Int64) -> ModifierKey {
        switch code {
        case 59, 62: .control
        case 58: .option
        case 61: .rightOption
        case 54: .rightCommand
        case 63, 179: .function
        default: .other
        }
    }
    static func flag(for key: ModifierKey) -> CGEventFlags {
        switch key {
        case .control: .maskControl
        case .option, .rightOption: .maskAlternate
        case .rightCommand: .maskCommand
        case .function: .maskSecondaryFn
        case .other: []
        }
    }
    static func isDown(_ key: ModifierKey, flags: CGEventFlags) -> Bool {
        key == .other ? !flags.intersection([.maskShift, .maskAlternate, .maskCommand, .maskControl]).isEmpty
                      : flags.contains(flag(for: key))
    }
}

private func gestureTapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, info: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    guard let info else { return Unmanaged.passUnretained(event) }
    let tap = Unmanaged<GestureTap>.fromOpaque(info).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { tap.reenable() }
    else { tap.handle(type: type, event: event) }
    return Unmanaged.passUnretained(event)
}
