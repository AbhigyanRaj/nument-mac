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

    private static let keyNames: [(GestureKey, String)] = [(.control, "Control"), (.rightOption, "Right Option"), (.rightCommand, "Right Command"), (.fn, "fn")]

    private let library = VoiceLibrary.shared

    init(store: SettingsStore) {
        self.store = store
        load()
        model.onChange = { [weak self] m in self?.save(m) }
        model.onVoiceLibrary = { [weak self] action, id in self?.voiceLibraryAction(action, voiceID: id) }
        Task { @MainActor [weak self, library] in
            for await e in library.events() {
                if case .downloading = e.status { self?.refreshLibraryRows() } else { self?.refreshVoices() }
            }
        }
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
        model.phononExpressiveness = s.voicePhononExpressiveness
        model.pocketExpressiveness = s.voicePocketExpressiveness
        model.supertonicSteps = s.voiceSupertonicSteps
        model.gestureKey = Self.keyNames.first { $0.0 == s.gestureKey }?.1 ?? "Control"
        model.fasterSingleTap = s.fasterSingleTap
        model.localOnly = s.privacyLocalOnly
        model.cloudSpeechFallback = s.asrCloudFallback
    }

    /// Installed voices, best first (re-read on every open and after each voice-library change).
    func refreshVoices() {
        // Phonon voices first (natural, instant), then downloaded library voices, then Apple's better voices;
        // robotic legacy ones are hidden.
        let phonon = PhononSpeechEngine().availableVoices()
        let downloaded = VoiceCatalog.packs.filter { $0.engine != .phonon && library.isReady($0.id) }.flatMap { p in
            p.voices.map { VoiceInfo(id: $0.id, name: $0.name, language: "en-US", quality: .premium, gender: $0.gender) }
        }
        let apple = VoicePicker(voices: AppleSpeechEngine.installedVoices().filter { !$0.isLowFidelity && !$0.isNovelty })
        func choice(_ v: VoiceInfo) -> VoiceChoice {
            if v.id.rawValue.hasPrefix("phonon:") {
                return VoiceChoice(id: v.id.rawValue, name: v.name, detail: v.id == PhononSpeechEngine.defaultVoice ? "Natural · default" : "Natural")
            }
            if let pack = VoiceCatalog.pack(for: v.id) {
                return VoiceChoice(id: v.id.rawValue, name: v.name, detail: "Natural · \(pack.name)")
            }
            let region = Locale(identifier: "en").localizedString(forRegionCode: v.language.split(separator: "-").last.map(String.init) ?? "") ?? v.language
            return VoiceChoice(id: v.id.rawValue, name: v.name, detail: "Apple \(v.quality.label) · \(region)")
        }
        model.englishVoices = (phonon + downloaded + apple.ranked(for: .english)).map(choice)
        model.hinglishVoices = (phonon + downloaded + apple.ranked(for: .hinglish)).map(choice)
        model.hasNaturalVoice = !phonon.isEmpty || !downloaded.isEmpty || apple.ranked(for: .english).contains { $0.quality >= .enhanced }
        refreshLibraryRows()
    }

    /// The English voice in use ("" = automatic: Juniper when installed).
    private var activeVoice: VoiceID? {
        if !model.voiceEnglish.isEmpty { return VoiceID(model.voiceEnglish) }
        return PhononSpeechEngine.isInstalled ? PhononSpeechEngine.defaultVoice : nil
    }

    /// Voice library rows in the owner's ranking, with download state and the voice in use.
    private func refreshLibraryRows() {
        let active = activeVoice
        model.voiceLibrary = VoiceCatalog.rankedVoices.map { pack, voice in
            let state: VoiceLibraryRow.State = switch library.status(pack.id) {
            case .builtIn: .builtIn
            case .missing: .missing
            case .notDownloaded: .notDownloaded
            case .downloading(let p): .downloading(p)
            case .ready: .ready
            case .failed(let m): .failed(m)
            case .comingSoon(let why): .comingSoon(why)
            }
            let size = pack.availability == .download ? "\(max(1, Int((Double(pack.size) / 1_000_000).rounded()))) MB" : ""
            return VoiceLibraryRow(
                id: voice.id.rawValue, packID: pack.id, name: voice.name, model: pack.name, badge: voice.badge,
                pros: voice.pros, cons: voice.cons, size: size, licence: pack.licence, attribution: pack.attribution,
                state: state, isActive: voice.id == active)
        }
        model.activeVoiceEngine = active.flatMap(VoiceEngineKind.of)?.rawValue ?? ""
        model.activeVoiceName = active.map { VoiceCatalog.voice($0)?.name ?? String($0.rawValue.drop { $0 != ":" }.dropFirst()) } ?? ""
    }

    /// Settings → Voice library buttons.
    private func voiceLibraryAction(_ action: String, voiceID: String) {
        guard let pack = VoiceCatalog.pack(for: VoiceID(voiceID)) else { return }
        switch action {
        case "download": library.download(pack.id)
        case "cancel": library.cancelDownload(pack.id)
        case "retry": library.retry(pack.id)
        case "delete":
            // A removed voice that was in use falls back to automatic (Juniper).
            if VoiceCatalog.pack(for: VoiceID(model.voiceEnglish))?.id == pack.id { model.voiceEnglish = "" }
            if VoiceCatalog.pack(for: VoiceID(model.voiceHinglish))?.id == pack.id { model.voiceHinglish = "" }
            Task { [library] in
                try? await library.delete(pack.id)
                self.refreshVoices()
            }
        case "preview": model.onPreviewVoice(voiceID, false)
        case "use":
            // One active voice: English, and Hinglish too unless the owner chose an Apple voice for it.
            model.voiceEnglish = voiceID
            if model.voiceHinglish.isEmpty || VoiceEngineKind.of(VoiceID(model.voiceHinglish)) != nil { model.voiceHinglish = voiceID }
            refreshLibraryRows()
        default: break
        }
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
            s.ttsVoiceEnglish = m.voiceEnglish
            s.ttsVoiceHinglish = m.voiceHinglish
            s.voiceRate = m.voiceRate
            s.voicePhononExpressiveness = m.phononExpressiveness
            s.voicePocketExpressiveness = m.pocketExpressiveness
            s.voiceSupertonicSteps = m.supertonicSteps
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
