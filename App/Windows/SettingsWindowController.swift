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
    /// Connected Chrome profiles (emails) from the bridge.
    var chromeProfiles: () -> [String] = { [] }
    var onReport: () -> Void = {}
    private static let meetingNames: [(MeetingsMode, String)] = [(.ask, "Ask each time"), (.always, "Always"), (.never, "Never")]

    static let keyNames: [(GestureKey, String)] = [(.option, "Option"), (.rightOption, "Right Option"), (.control, "Control"), (.rightCommand, "Right Command"), (.fn, "fn")]

    init(store: SettingsStore) {
        self.store = store
        load()
        model.onChange = { [weak self] m in self?.save(m) }
        model.onAction = { [weak self] action in
            switch action {
            case "openVoices":
                if let url = URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent") { NSWorkspace.shared.open(url) }
            case "chrome.connect":
                ChromeSetup.openExtensionsPage()
                ChromeSetup.revealExtension()
            case "report": self?.onReport()
            case "reports.open":
                try? FileManager.default.createDirectory(at: ProblemReporter.folder, withIntermediateDirectories: true)
                NSWorkspace.shared.open(ProblemReporter.folder)
            default: break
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
        model.meetingsMode = Self.meetingNames.first { $0.0 == s.meetingsMode }?.1 ?? "Ask each time"
        model.timelineEnabled = s.timelineEnabled
        model.clipboardEnabled = s.clipboardEnabled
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
            s.meetingsMode = Self.meetingNames.first { $0.1 == m.meetingsMode }?.0 ?? .ask
            s.timelineEnabled = m.timelineEnabled
            s.clipboardEnabled = m.clipboardEnabled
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
        let ws = NSWorkspace.shared
        func app(_ id: String) -> (installed: Bool, running: Bool) {
            (ws.urlForApplication(withBundleIdentifier: id) != nil, !NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty)
        }
        func row(_ id: String, _ title: String, _ detail: String, _ ok: Bool, _ good: String, _ bad: String) -> ConnectionRow {
            ConnectionRow(id: id, title: title, detail: detail, status: ok ? good : bad, ok: ok)
        }
        let wa = app("net.whatsapp.WhatsApp"), sp = app("com.spotify.client")
        let ax = AXIsProcessTrusted()
        let claude = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", NSHomeDirectory() + "/.local/bin/claude", NSHomeDirectory() + "/.claude/local/claude"]
            .contains { FileManager.default.isExecutableFile(atPath: $0) }
        model.pageStatus["whatsapp"] = [
            row("wa.app", "WhatsApp for Mac", "Needed to read and send messages", wa.installed, wa.running ? "Open" : "Installed", "Not installed"),
            row("wa.ax", "Accessibility", "Lets Omi read and press things in WhatsApp", ax, "Allowed", "Off"),
        ]
        model.pageStatus["spotify"] = [row("sp.app", "Spotify", "Play, pause, skip, search", sp.installed, sp.running ? "Open" : "Installed", "Not installed")]
        model.pageStatus["terminal"] = [
            row("t.app", "Terminal", "Runs commands and dev servers in tabs", true, "Ready", ""),
            row("t.claude", "Claude Code", "Coding tasks are handed to it", claude, "Found", "Not found (install Claude Code CLI)"),
        ]
        let info = Bundle.main.infoDictionary
        model.pageStatus["about"] = [
            row("v", "Version", "Omi \(info?["CFBundleShortVersionString"] as? String ?? "?")", true, "Beta", ""),
            row("asr", "Speech recognition", "Qwen3-ASR on this Mac", FileManager.default.fileExists(atPath: AppPaths.standard.models.appendingPathComponent("qwen3-asr-gguf").path), "Ready", "Using Apple fallback"),
            row("tts", "Voice", "Phonon on the Neural Engine", PhononSpeechEngine.isInstalled, "Ready", "Using Apple fallback"),
            row("mem", "Memory in use", "Omi's own footprint", true, "\(ProblemReporter.footprintMB()) MB", ""),
        ]
        model.chromeProfiles = chromeProfiles().map { ConnectionRow(id: $0, title: $0.isEmpty ? "Chrome profile" : $0, detail: "Extension connected", status: "Connected", ok: true) }
        model.permissions = [
            ConnectionRow(id: "acc", title: "Accessibility", detail: "Typing dictation, pressing buttons in apps",
                          status: AXIsProcessTrusted() ? "Allowed" : "Off", ok: AXIsProcessTrusted()),
            ConnectionRow(id: "listen", title: "Input Monitoring", detail: "Option and Control taps",
                          status: GestureTap.hasPermission ? "Allowed" : "Off", ok: GestureTap.hasPermission),
        ]
    }
}
