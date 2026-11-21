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
        if !demo { poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        } }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    /// OMI_DEMO_STATE=tour-onboarding: the real flow with faked permission results, advancing on click. Loops.
    private(set) var demo = false
    func startDemo() {
        demo = true
        let m = model
        func later(_ s: Double, _ f: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { f() } }
        }
        m.requestMic = { later(0.8) { m.micAllowed = true } }
        m.requestInputMonitoring = { later(1.0) { m.inputMonitoringAllowed = true } }
        m.openAccessibility = { later(1.0) { m.accessibilityAllowed = true } }
        m.requestScreen = { later(1.0) { m.screenAllowed = true } }
        m.voices = [
            .init(id: "juniper", name: "Juniper", detail: "Warm and natural"),
            .init(id: "harper", name: "Harper", detail: "Bright and friendly"),
            .init(id: "miles", name: "Miles", detail: "Calm, lower voice"),
        ]
        m.chosenVoice = "juniper"
        m.enrollAvailable = true
        m.recordPhrase = { i in
            m.recordingIndex = i
            later(1.4) { m.enrolled[i] = true; m.recordingIndex = nil }
        }
        m.chrome.chromeInstalled = true
        m.chrome.profiles = [
            ChromeProfileRow(id: "Default", name: "Personal", email: "me@gmail.com", connected: false),
            ChromeProfileRow(id: "Profile 1", name: "Work", email: "me@company.com", connected: false),
        ]
        m.chrome.onSetUp = { id in
            later(1.6) {
                if let i = m.chrome.profiles.firstIndex(where: { $0.id == id }) { m.chrome.profiles[i].connected = true }
                m.chrome.settingUp = nil
            }
        }
        m.chrome.onCopyPath = {}
        m.finish = { _ in
            // Loop back to the start with everything un-granted.
            m.micAllowed = false; m.inputMonitoringAllowed = false; m.accessibilityAllowed = false; m.screenAllowed = false
            m.enrolled = [false, false, false]; m.name = ""; m.triedIt = false
            for i in m.chrome.profiles.indices { m.chrome.profiles[i].connected = false }
            m.step = .welcome
        }
        show()
    }

    func close() {
        poll?.invalidate()
        poll = nil
        window?.close()
    }

    func markTried() { model.triedIt = true }

    private func refresh() {
        guard !demo else { return }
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
