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
    var onOpenMeetings: () -> Void = {}
    var onStartMeetingNotes: () -> Void = {}
    var onShow: (SettingsModel) -> Void = { _ in }
    /// Connected Chrome profiles (emails) from the bridge. Shared with onboarding through `ChromeSetup`.
    var chromeProfiles: () -> [String] = { [] } {
        didSet { ChromeSetup.connectedEmails = chromeProfiles }
    }
    private var chromePoll: Timer?
    var onReport: () -> Void = {}
    var onExportErrorReports: () -> Void = {}
    var onReteachVoice: () -> Void = {}
    private static let meetingNames: [(MeetingsMode, String)] = [(.ask, "Ask each time"), (.always, "Always"), (.never, "Never")]
    private static let listeningNames: [(ListeningMode, String)] = [(.smart, "Smart"), (.always, "Always"), (.keyOnly, "Key only")]

    static let keyNames: [(GestureKey, String)] = [(.option, "Option"), (.rightOption, "Right Option"), (.control, "Control"), (.rightCommand, "Right Command"), (.fn, "fn")]

    private let library = VoiceLibrary.shared
    /// Set when the owner deletes a default pack (Supertonic) so launch doesn't download it again.
    static let removedDefaultPacksKey = "voice.library.removedDefaults"

    init(store: SettingsStore) {
        self.store = store
        load()
        ChromeSetup.wire(model.chrome)
        ensureVoicePacks()
        model.onChange = { [weak self] m in self?.save(m) }
        model.onVoiceLibrary = { [weak self] action, id in self?.voiceLibraryAction(action, voiceID: id) }
        Task { @MainActor [weak self, library] in
            for await e in library.events() {
                if case .downloading = e.status { self?.refreshLibraryRows() } else { self?.refreshVoices() }
            }
        }
        model.onAction = { [weak self] action in
            switch action {
            case "openVoices":
                if let url = URL(string: "x-apple.systempreferences:com.apple.Accessibility-Settings.extension?SpokenContent") { NSWorkspace.shared.open(url) }
            case "chrome.connect":
                ChromeSetup.openExtensionsPage()
                ChromeSetup.copyExtensionPath()
            case "meetings.open": self?.onOpenMeetings()
            case "meetings.start": self?.onStartMeetingNotes()
            case "report": self?.onReport()
            case "voiceid.reteach": self?.onReteachVoice()
            case "errorReports.export": self?.onExportErrorReports()
            case "reports.open":
                try? FileManager.default.createDirectory(at: ProblemReporter.folder, withIntermediateDirectories: true)
                NSWorkspace.shared.open(ProblemReporter.folder)
            default: break
            }
        }
    }

    /// `activate: false` brings the window up without taking focus (during a call).
    var isVisible: Bool { window?.isVisible == true }

    func show(page: SettingsPage? = nil, activate: Bool = true) {
        if let page { model.page = page }
        // Values can change while the window is closed (setup, voice commands): always open on the current settings.
        if window?.isVisible != true { load() }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Nument"
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.minSize = NSSize(width: 880, height: 600)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: SettingsView(model: model))
            w.center()
            window = w
        }
        refreshStatus()
        refreshVoices()
        onShow(model)
        if ProcessInfo.processInfo.environment["OMI_DEMO_STATE"] != nil || !activate {
            window?.orderFrontRegardless()      // mock / check runs and calls never take focus
        } else {
            NSApp.activate()
            window?.makeKeyAndOrderFront(nil)
        }
        startChromePoll()
    }

    /// Settings → Chrome shows connections live: re-read profiles and bridge sessions while that page is open.
    private func startChromePoll() {
        guard chromePoll == nil else { return }
        chromePoll = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.window?.isVisible == true else {
                    self.chromePoll?.invalidate()
                    self.chromePoll = nil
                    return
                }
                if self.model.page == .chrome { ChromeSetup.refresh(self.model.chrome) }
            }
        }
    }

    /// App launch: install the Hindi voice (Supertonic F1/M1) in the background if it's missing, and bring
    /// outdated packs up to date (fetching only new files). Never blocks the UI.
    func ensureVoicePacks() {
        let removed = Set(OmiIdentifiers.defaults.stringArray(forKey: Self.removedDefaultPacksKey) ?? [])
        library.ensureInstalled(skip: removed)
    }

    private func load() {
        let s = store.snapshot
        model.ownerName = s.ownerName
        model.assistantName = s.assistantDisplayName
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
        // The old "Hinglish voice" is now the Hindi voice: an English-only pick shows as Automatic (F1 when installed).
        model.voiceHinglish = Self.isHindiChoice(s.ttsVoiceHinglish) ? s.ttsVoiceHinglish : ""
        model.voiceRate = s.voiceRate
        model.phononExpressiveness = s.voicePhononExpressiveness
        model.pocketExpressiveness = s.voicePocketExpressiveness
        model.supertonicSteps = s.voiceSupertonicSteps
        model.gestureKey = Self.keyNames.first { $0.0 == s.gestureKey }?.1 ?? "Control"
        model.omiKey = Self.keyNames.first { $0.0 == s.omiKey }?.1 ?? "Option"
        model.fasterSingleTap = s.fasterSingleTap
        model.localOnly = s.privacyLocalOnly
        model.cloudSpeechFallback = s.asrCloudFallback
        model.listeningMode = Self.listeningNames.first { $0.0 == s.listeningMode }?.1 ?? "Smart"
        model.voiceLab = s.voiceLabEnabled
        model.echoCancellation = s.echoCancellation
        model.dictationLevel = s.effectiveDictationLevel.rawValue.capitalized
        model.dictationTone = s.dictationTone.rawValue.capitalized
        model.labsComputerControl = s.labsComputerControl
        model.labsShellAndCode = s.labsShellAndCode
        model.labsWhatsAppSend = s.labsWhatsAppSend
        model.labsGmail = s.labsGmail
        model.labsFileDelete = s.labsFileDelete
        model.labsProactive = s.labsProactive
        model.labsSpeakerBargeIn = s.labsSpeakerBargeIn
        model.codingEngine = s.devCodingEngine.displayName
        model.errorReports = s.privacyErrorReports
        loadProactive(s)
    }

    /// Settings → Proactive. Quiet hours "off" is stored as start == end.
    private func loadProactive(_ s: SettingsSnapshot) {
        model.briefEnabled = s.proactiveBriefEnabled
        model.briefMinutes = s.proactiveBriefMinutes
        model.proactiveSpeak = s.proactiveSpeak
        model.nudgesEnabled = s.proactiveNudges
        model.maxNudgesPerHour = s.proactiveMaxNudgesPerHour
        model.memoryReview = s.proactiveMemoryReview
        model.quietHours = s.proactiveQuietStart != s.proactiveQuietEnd
        model.quietStart = s.proactiveQuietStart
        model.quietEnd = model.quietHours ? s.proactiveQuietEnd : SettingsSnapshot.defaults.proactiveQuietEnd
    }

    private static func saveProactive(_ m: SettingsModel, into s: inout SettingsSnapshot) {
        s.proactiveBriefEnabled = m.briefEnabled
        s.proactiveBriefMinutes = m.briefMinutes
        s.proactiveSpeak = m.proactiveSpeak
        s.proactiveNudges = m.nudgesEnabled
        s.proactiveMaxNudgesPerHour = m.maxNudgesPerHour
        s.proactiveMemoryReview = m.memoryReview
        s.proactiveQuietStart = m.quietStart
        s.proactiveQuietEnd = m.quietHours && m.quietEnd != m.quietStart ? m.quietEnd : (m.quietHours ? (m.quietStart + 9 * 60) % 1_440 : m.quietStart)
    }

    /// Installed voices, best first (re-read on every open and after each voice-library change).
    func refreshVoices() {
        // Phonon voices first (natural, instant), then downloaded library voices, then Apple's better voices;
        // robotic legacy ones are hidden.
        let phonon = PhononSpeechEngine().availableVoices()
        let downloaded = VoiceCatalog.packs.filter { $0.engine != .phonon && library.isReady($0.id) }.flatMap { p in
            p.voices.map(\.info)
        }
        let apple = VoicePicker(voices: AppleSpeechEngine.installedVoices().filter { !$0.isLowFidelity && !$0.isNovelty })
        func choice(_ v: VoiceInfo) -> VoiceChoice {
            if v.id.rawValue.hasPrefix("phonon:") {
                return VoiceChoice(id: v.id.rawValue, name: v.name, detail: v.id == PhononSpeechEngine.defaultVoice ? "Natural · default" : "Natural")
            }
            if let pack = VoiceCatalog.pack(for: v.id) {
                let hindi = v.id == VoiceCatalog.defaultHindiVoice ? " · default" : ""
                return VoiceChoice(id: v.id.rawValue, name: v.name, detail: "Natural · \(pack.name)\(hindi)")
            }
            let region = Locale(identifier: "en").localizedString(forRegionCode: v.language.split(separator: "-").last.map(String.init) ?? "") ?? v.language
            return VoiceChoice(id: v.id.rawValue, name: v.name, detail: "Apple \(v.quality.label) · \(region)")
        }
        model.englishVoices = (phonon + downloaded + apple.ranked(for: .english)).map(choice)
        // Hindi voice: Supertonic F1/M1 when installed, then Apple's hi-IN voices.
        model.hinglishVoices = (downloaded.filter(\.speaksHindi) + apple.ranked(for: .hindi)).map(choice)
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
        case "download":
            Self.forgetRemoved(pack.id)
            library.download(pack.id)
        case "cancel": library.cancelDownload(pack.id)
        case "retry": library.retry(pack.id)
        case "delete":
            // A removed voice that was in use falls back to automatic (Juniper).
            if VoiceCatalog.pack(for: VoiceID(model.voiceEnglish))?.id == pack.id { model.voiceEnglish = "" }
            if VoiceCatalog.pack(for: VoiceID(model.voiceHinglish))?.id == pack.id { model.voiceHinglish = "" }
            if VoiceCatalog.defaultPacks.contains(where: { $0.id == pack.id }) {
                var removed = OmiIdentifiers.defaults.stringArray(forKey: Self.removedDefaultPacksKey) ?? []
                if !removed.contains(pack.id) { removed.append(pack.id) }
                OmiIdentifiers.defaults.set(removed, forKey: Self.removedDefaultPacksKey)
            }
            Task { [library] in
                try? await library.delete(pack.id)
                self.refreshVoices()
            }
        case "preview":
            // F1 and M1 are there for Hindi: preview them in Hindi.
            model.onPreviewVoice(voiceID, VoiceCatalog.voice(VoiceID(voiceID))?.alsoSpeaks.contains("hi-IN") == true)
        case "use":
            // The English voice. The Hindi voice changes only for a voice that reads Hindi (F1, M1).
            model.voiceEnglish = voiceID
            if VoiceCatalog.voice(VoiceID(voiceID))?.alsoSpeaks.contains("hi-IN") == true { model.voiceHinglish = voiceID }
            refreshLibraryRows()
        default: break
        }
    }

    /// A stored Hindi/Hinglish pick that still makes sense for Hindi: an Apple voice, or a library voice that reads Hindi.
    static func isHindiChoice(_ id: String) -> Bool {
        guard !id.isEmpty else { return false }
        guard VoiceEngineKind.of(VoiceID(id)) != nil else { return id.contains("hi-IN") }
        return VoiceCatalog.voice(VoiceID(id))?.alsoSpeaks.contains("hi-IN") == true
    }

    private static func forgetRemoved(_ packID: String) {
        let removed = (OmiIdentifiers.defaults.stringArray(forKey: removedDefaultPacksKey) ?? []).filter { $0 != packID }
        OmiIdentifiers.defaults.set(removed, forKey: removedDefaultPacksKey)
    }

    private func save(_ m: SettingsModel) {
        store.update { s in
            s.ownerName = m.ownerName
            // Empty while typing keeps the old name; "Omi" if it's left empty.
            let a = m.assistantName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !a.isEmpty { s.assistantName = a }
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
            s.voicePhononExpressiveness = m.phononExpressiveness
            s.voicePocketExpressiveness = m.pocketExpressiveness
            s.voiceSupertonicSteps = m.supertonicSteps
            s.gestureKey = Self.keyNames.first { $0.1 == m.gestureKey }?.0 ?? .control
            s.omiKey = Self.keyNames.first { $0.1 == m.omiKey }?.0 ?? .option
            // One key can't do both: the one just changed wins, the other goes back to its default.
            if s.omiKey == s.gestureKey { s.gestureKey = s.omiKey == .control ? .option : .control }
            s.fasterSingleTap = m.fasterSingleTap
            s.privacyLocalOnly = m.localOnly
            s.asrCloudFallback = m.cloudSpeechFallback
            s.listeningMode = Self.listeningNames.first { $0.1 == m.listeningMode }?.0 ?? .smart
            if s.voiceLabEnabled && !m.voiceLab { VoiceLab.deleteAll() }
            s.voiceLabEnabled = m.voiceLab
            s.echoCancellation = m.echoCancellation
            let level = DictationLevel(rawValue: m.dictationLevel.lowercased()) ?? .balanced
            s.dictationLevel = level
            s.dictationPolish = level != .fast
            s.dictationTone = DictationTone(rawValue: m.dictationTone.lowercased()) ?? .auto
            s.labsComputerControl = m.labsComputerControl
            s.labsShellAndCode = m.labsShellAndCode
            s.labsWhatsAppSend = m.labsWhatsAppSend
            s.labsGmail = m.labsGmail
            s.labsFileDelete = m.labsFileDelete
            s.labsProactive = m.labsProactive
            s.labsSpeakerBargeIn = m.labsSpeakerBargeIn
            s.devCodingEngine = CodingEngine.allCases.first { $0.displayName == m.codingEngine } ?? .claude
            s.privacyErrorReports = m.errorReports
            Self.saveProactive(m, into: &s)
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
            row("wa.ax", "Accessibility", "Lets Nument read and press things in WhatsApp", ax, "Allowed", "Off"),
        ]
        model.pageStatus["spotify"] = [row("sp.app", "Spotify", "Play, pause, skip, search", sp.installed, sp.running ? "Open" : "Installed", "Not installed")]
        model.pageStatus["terminal"] = [
            row("t.app", "Terminal", "Runs commands and dev servers in tabs", true, "Ready", ""),
            row("t.claude", "Claude Code", "Coding tasks are handed to it", claude, "Found", "Not found (install Claude Code CLI)"),
        ]
        let info = Bundle.main.infoDictionary
        model.pageStatus["about"] = [
            row("v", "Version", "Nument \(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))", true, "Tester build", ""),
            row("asr", "Speech recognition", "Qwen3-ASR on this Mac", FileManager.default.fileExists(atPath: AppPaths.standard.models.appendingPathComponent("qwen3-asr-gguf").path), "Ready", "Using Apple fallback"),
            row("tts", "Voice", "Phonon on the Neural Engine", PhononSpeechEngine.isInstalled, "Ready", "Using Apple fallback"),
            row("mem", "Memory in use", "Nument's own footprint", true, "\(ProblemReporter.footprintMB()) MB", ""),
        ]
        model.chromeProfiles = chromeProfiles().map { ConnectionRow(id: $0, title: $0.isEmpty ? "Chrome profile" : $0, detail: "Extension connected", status: "Connected", ok: true) }
        ChromeSetup.refresh(model.chrome)
        model.permissions = [
            ConnectionRow(id: "acc", title: "Accessibility", detail: "Typing dictation, pressing buttons in apps",
                          status: AXIsProcessTrusted() ? "Allowed" : "Off", ok: AXIsProcessTrusted()),
            ConnectionRow(id: "listen", title: "Input Monitoring", detail: "Option and Control taps",
                          status: GestureTap.hasPermission ? "Allowed" : "Off", ok: GestureTap.hasPermission),
            ConnectionRow(id: "screen", title: "Screen Recording", detail: "Seeing and working in any app (computer use)",
                          status: ComputerSetup.screenRecordingGranted ? "Allowed" : "Off (System Settings → Privacy → Screen Recording)",
                          ok: ComputerSetup.screenRecordingGranted),
        ]
    }
}
