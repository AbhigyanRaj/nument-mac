import AppKit
import AVFoundation
import OmiFoundation
import OmiInput
import OmiUI
import SwiftUI

/// Shows onboarding on first run and polls permission state while it is visible (Step 3.8 / 29.1).
@MainActor
final class OnboardingWindowController {
    let model = OnboardingModel()
    private var window: NSWindow?
    private var poll: Timer?
    var onFinished: (String) -> Void = { _ in }

    static var isComplete: Bool {
        OmiIdentifiers.defaults.bool(forKey: "onboarding.completed")
    }

    init() {
        ChromeSetup.wire(model.chrome)
        model.requestMic = { [weak self] in
            AVCaptureDevice.requestAccess(for: .audio) { _ in Task { @MainActor in self?.refresh() } }
        }
        model.requestInputMonitoring = {
            if !GestureTap.requestPermission() { Self.openPane("Privacy_ListenEvent") }
        }
        model.openAccessibility = {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            Self.openPane("Privacy_Accessibility")
        }
        model.requestScreen = {
            if !ComputerSetup.requestScreenRecording() { Self.openPane("Privacy_ScreenCapture") }
        }
        model.finish = { [weak self] name in
            OmiIdentifiers.defaults.set(true, forKey: "onboarding.completed")
            self?.close()
            self?.onFinished(name)
        }
    }

    func show() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false
            let host = NSHostingView(rootView: OnboardingView(model: model))
            host.sizingOptions = []
            w.contentView = host
            w.setContentSize(NSSize(width: 900, height: 600))
            w.center()
            window = w
        }
        refresh()
        poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func close() {
        poll?.invalidate()
        poll = nil
        window?.close()
    }

    func markTried() { model.triedIt = true }

    private func refresh() {
        model.micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        model.inputMonitoringAllowed = GestureTap.hasPermission
        model.accessibilityAllowed = AXIsProcessTrusted()
        model.screenAllowed = ComputerSetup.screenRecordingGranted
        if model.step == .chrome { ChromeSetup.refresh(model.chrome) }
    }

    static func openPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
