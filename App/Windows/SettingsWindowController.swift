import AppKit
import OmiFoundation
import OmiInput
import OmiUI
import SwiftUI

/// Hosts SettingsView in a normal Mac window and keeps it in sync with SettingsStore.
@MainActor
final class SettingsWindowController {
    let model = SettingsModel()
    private let store: SettingsStore
    private var window: NSWindow?
    var onSettingsChanged: (SettingsSnapshot) -> Void = { _ in }
    var onShow: (SettingsModel) -> Void = { _ in }

    private static let keyNames: [(GestureKey, String)] = [(.control, "Control"), (.rightOption, "Right Option"), (.rightCommand, "Right Command"), (.fn, "fn")]

    init(store: SettingsStore) {
        self.store = store
        load()
        model.onChange = { [weak self] m in self?.save(m) }
    }

    func show(page: SettingsPage? = nil) {
        if let page { model.page = page }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Omi Settings"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: SettingsView(model: model))
            w.center()
            window = w
        }
        refreshStatus()
        onShow(model)
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    private func load() {
        let s = store.snapshot
        model.ownerName = s.ownerName
        model.quietMode = s.quietMode
        model.speakReplies = s.replyStyle == .speakAndShow
        model.followUpSeconds = Double(s.followUpSeconds)
        model.heyOmi = s.wakeHeyEnabled
        model.plainOmi = s.wakePlainEnabled
        model.sensitivity = s.wakeHeySensitivity
        model.voiceID = s.voiceIDEnabled
        model.bargeIn = s.bargeIn
        model.earconVolume = s.earconVolume
        model.gestureKey = Self.keyNames.first { $0.0 == s.gestureKey }?.1 ?? "Control"
        model.fasterSingleTap = s.fasterSingleTap
        model.localOnly = s.privacyLocalOnly
        model.cloudSpeechFallback = s.asrCloudFallback
    }

    private func save(_ m: SettingsModel) {
        store.update { s in
            s.ownerName = m.ownerName
            s.quietMode = m.quietMode
            s.replyStyle = m.speakReplies ? .speakAndShow : .showOnly
            s.followUpSeconds = Int(m.followUpSeconds)
            s.wakeHeyEnabled = m.heyOmi
            s.wakePlainEnabled = m.plainOmi
            s.wakeHeySensitivity = m.sensitivity
            s.wakePlainSensitivity = m.sensitivity
            s.voiceIDEnabled = m.voiceID
            s.bargeIn = m.bargeIn
            s.earconVolume = m.earconVolume
            s.gestureKey = Self.keyNames.first { $0.1 == m.gestureKey }?.0 ?? .control
            s.fasterSingleTap = m.fasterSingleTap
            s.privacyLocalOnly = m.localOnly
            s.asrCloudFallback = m.cloudSpeechFallback
        }
        onSettingsChanged(store.snapshot)
    }

    /// Live permission rows for the Privacy page.
    func refreshStatus() {
        model.permissions = [
            ConnectionRow(id: "acc", title: "Accessibility", detail: "Typing dictation, pressing buttons in apps",
                          status: AXIsProcessTrusted() ? "Allowed" : "Off", ok: AXIsProcessTrusted()),
            ConnectionRow(id: "listen", title: "Input Monitoring", detail: "The Control-tap gesture",
                          status: GestureTap.hasPermission ? "Allowed" : "Off", ok: GestureTap.hasPermission),
        ]
    }
}
