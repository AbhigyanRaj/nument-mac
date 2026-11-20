import CoreGraphics
import Foundation
import OmiFoundation
import Synchronization

/// Listen-only CGEventTap on its own thread/run loop → GestureRecognizer → gestures on an AsyncStream.
/// Needs Input Monitoring permission (`CGPreflightListenEventAccess`). Also reports Esc and ⌘. presses.
public final class GestureTap: Sendable {
    public enum Signal: Sendable, Equatable { case gesture(Gesture), escape, stop }

    public let signals: AsyncStream<Signal>
    private let sink: AsyncStream<Signal>.Continuation
    private let recognizer: Mutex<GestureRecognizer>
    /// CF objects are only touched from the tap thread or under this lock.
    private final class CFBox: @unchecked Sendable { var tap: CFMachPort?; var runLoop: CFRunLoop? }
    private let cf = Mutex(CFBox())

    public init(recognizer: GestureRecognizer = .init()) {
        self.recognizer = Mutex(recognizer)
        (signals, sink) = AsyncStream.makeStream(of: Signal.self)
    }

    public static var hasPermission: Bool { CGPreflightListenEventAccess() }
    @discardableResult public static func requestPermission() -> Bool { CGRequestListenEventAccess() }

    public func update(_ change: @Sendable (inout GestureRecognizer) -> Void) { recognizer.withLock { change(&$0) } }

    /// Starts the tap. Returns false if permission is missing or the tap couldn't be created.
    public func start() -> Bool {
        guard Self.hasPermission else { return false }
        let ready = DispatchSemaphore(value: 0)
        let ok = Mutex(false)
        let thread = Thread { [self] in
            let mask: CGEventMask = [CGEventType.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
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
        let out = recognizer.withLock { $0.pendingDeadline == nil ? [] : $0.tick(now: Self.nowMs) }
        for g in out { sink.yield(.gesture(g)) }
    }

    fileprivate func handle(type: CGEventType, event: CGEvent) {
        let now = Self.nowMs
        let key = recognizer.withLock { $0.key }
        let flags = event.flags
        var input: InputEvent?
        switch type {
        case .flagsChanged:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let changed = Self.modifier(forKeycode: code)
            let isDown = Self.isDown(changed, flags: flags)
            var others = flags.intersection([.maskShift, .maskAlternate, .maskCommand, .maskControl, .maskSecondaryFn])
            others.remove(Self.flag(for: key))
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
        let out = recognizer.withLock { $0.handle(input) }
        for g in out { sink.yield(.gesture(g)) }
    }

    static func modifier(forKeycode code: Int64) -> ModifierKey {
        switch code {
        case 59, 62: .control
        case 61: .rightOption
        case 54: .rightCommand
        case 63, 179: .function
        default: .other
        }
    }
    static func flag(for key: ModifierKey) -> CGEventFlags {
        switch key {
        case .control: .maskControl
        case .rightOption: .maskAlternate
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
