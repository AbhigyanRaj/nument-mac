import AppKit
import OmiFoundation
import OmiInput
import OmiTTS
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

    static let keyNames: [(GestureKey, String)] = [(.option, "Option"), (.rightOption, "Right Option"), (.control, "Control"), (.rightCommand, "Right Command"), (.fn, "fn")]

    init(store: SettingsStore) {
        self.store = store
        load()
        model.onChange = { [weak self] m in self?.save(m) }
        model.onAction = { action in
            if action == "openVoices", let url = URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent") {
                NSWorkspace.shared.open(url)
            }
        }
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
        refreshVoices()
        onShow(model)
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    private func load() {
        let s = store.snapshot
        model.ownerName = s.ownerName
        model.quietMode = s.quietMode
        model.launchAtLogin = s.launchAtLogin
        model.speakReplies = s.replyStyle == .speakAndShow
        model.followUpSeconds = Double(s.followUpSeconds)
        model.heyOmi = s.wakeHeyEnabled
        model.plainOmi = s.wakePlainEnabled
        model.sensitivity = s.wakeHeySensitivity
        model.voiceID = s.voiceIDEnabled
        model.bargeIn = s.bargeIn
        model.earconVolume = s.earconVolume
        model.voiceEnglish = s.ttsVoiceEnglish
        model.voiceHinglish = s.ttsVoiceHinglish
        model.voiceRate = s.voiceRate
        model.gestureKey = Self.keyNames.first { $0.0 == s.gestureKey }?.1 ?? "Control"
        model.omiKey = Self.keyNames.first { $0.0 == s.omiKey }?.1 ?? "Option"
        model.fasterSingleTap = s.fasterSingleTap
        model.localOnly = s.privacyLocalOnly
        model.cloudSpeechFallback = s.asrCloudFallback
    }

    /// Installed voices, best first (re-read on every open so new downloads show up).
    func refreshVoices() {
        // Phonon voices first (natural, instant), then Apple's better voices; robotic legacy ones are hidden.
        let phonon = PhononSpeechEngine().availableVoices()
        let apple = VoicePicker(voices: AppleSpeechEngine.installedVoices().filter { !$0.isLowFidelity && !$0.isNovelty })
        func choice(_ v: VoiceInfo) -> VoiceChoice {
            if v.id.rawValue.hasPrefix("phonon:") {
                return VoiceChoice(id: v.id.rawValue, name: v.name, detail: v.id == PhononSpeechEngine.defaultVoice ? "Natural · default" : "Natural")
            }
            let region = Locale(identifier: "en").localizedString(forRegionCode: v.language.split(separator: "-").last.map(String.init) ?? "") ?? v.language
            return VoiceChoice(id: v.id.rawValue, name: v.name, detail: "Apple \(v.quality.label) · \(region)")
        }
        model.englishVoices = (phonon + apple.ranked(for: .english)).map(choice)
        model.hinglishVoices = (phonon + apple.ranked(for: .hinglish)).map(choice)
        model.hasNaturalVoice = !phonon.isEmpty || apple.ranked(for: .english).contains { $0.quality >= .enhanced }
    }

    private func save(_ m: SettingsModel) {
        store.update { s in
            s.ownerName = m.ownerName
            s.quietMode = m.quietMode
            s.launchAtLogin = m.launchAtLogin
            s.replyStyle = m.speakReplies ? .speakAndShow : .showOnly
            s.followUpSeconds = Int(m.followUpSeconds)
            s.wakeHeyEnabled = m.heyOmi
            s.wakePlainEnabled = m.plainOmi
            s.wakeHeySensitivity = m.sensitivity
            s.wakePlainSensitivity = m.sensitivity
            s.voiceIDEnabled = m.voiceID
            s.bargeIn = m.bargeIn
            s.earconVolume = m.earconVolume
            s.ttsVoiceEnglish = m.voiceEnglish
            s.ttsVoiceHinglish = m.voiceHinglish
            s.voiceRate = m.voiceRate
            s.gestureKey = Self.keyNames.first { $0.1 == m.gestureKey }?.0 ?? .control
            s.omiKey = Self.keyNames.first { $0.1 == m.omiKey }?.0 ?? .option
            // One key can't do both: the one just changed wins, the other goes back to its default.
            if s.omiKey == s.gestureKey { s.gestureKey = s.omiKey == .control ? .option : .control }
            s.fasterSingleTap = m.fasterSingleTap
            s.privacyLocalOnly = m.localOnly
            s.asrCloudFallback = m.cloudSpeechFallback
        }
        let snap = store.snapshot
        let dictName = Self.keyNames.first { $0.0 == snap.gestureKey }?.1 ?? "Control"
        if m.gestureKey != dictName { m.gestureKey = dictName }
        onSettingsChanged(snap)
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
