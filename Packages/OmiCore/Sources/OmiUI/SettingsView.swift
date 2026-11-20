import SwiftUI

/// Settings window (implementation.md Step 4.6 / 29.2). Pages are filled in as features land;
/// each page reads/writes through `SettingsBindings` supplied by the app so OmiUI stays dependency-free.
public enum SettingsPage: String, CaseIterable, Identifiable, Sendable {
    case general = "General", voice = "Voice", shortcuts = "Shortcuts"
    case providers = "Providers", routing = "Routing", privacy = "Privacy"
    case google = "Google", chrome = "Chrome", whatsapp = "WhatsApp", spotify = "Spotify", terminal = "Terminal & coding"
    case memory = "Memory", aboutYou = "About you"
    case history = "History", speed = "Speed & cost"
    case skills = "Skills", about = "About"
    public var id: String { rawValue }

    var group: String {
        switch self {
        case .general, .voice, .shortcuts: "App"
        case .providers, .routing, .privacy: "Brain"
        case .google, .chrome, .whatsapp, .spotify, .terminal: "Apps & accounts"
        case .memory, .aboutYou: "You"
        case .history, .speed: "Activity"
        case .skills, .about: "More"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"; case .voice: "waveform"; case .shortcuts: "command"
        case .providers: "cpu"; case .routing: "arrow.triangle.branch"; case .privacy: "lock.shield"
        case .google: "envelope"; case .chrome: "globe"; case .whatsapp: "message"; case .spotify: "music.note"
        case .terminal: "terminal"; case .memory: "brain"; case .aboutYou: "person.crop.circle"
        case .history: "clock.arrow.circlepath"; case .speed: "gauge.with.dots.needle.33percent"
        case .skills: "sparkles"; case .about: "info.circle"
        }
    }
}

/// Status of a connected service shown in Settings.
public struct ConnectionRow: Identifiable, Sendable, Equatable {
    public let id: String
    public var title: String, detail: String, status: String, ok: Bool, latency: String?
    public init(id: String, title: String, detail: String, status: String, ok: Bool, latency: String? = nil) {
        self.id = id; self.title = title; self.detail = detail; self.status = status; self.ok = ok; self.latency = latency
    }
}

/// An installed voice for the Settings pickers.
public struct VoiceChoice: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let detail: String
    public init(id: String, name: String, detail: String) { self.id = id; self.name = name; self.detail = detail }
}

@MainActor @Observable
public final class SettingsModel {
    public var page: SettingsPage = .general
    // General
    public var ownerName = ""
    public var quietMode = false
    public var speakReplies = true
    public var followUpSeconds = 8.0
    public var launchAtLogin = true
    // Voice
    public var heyOmi = true
    public var plainOmi = true
    public var sensitivity = 0.5
    public var voiceID = true
    public var bargeIn = true
    public var earconVolume = 0.6
    // How Omi sounds ("" = automatic: best installed voice)
    public var voiceEnglish = ""
    public var voiceHinglish = ""
    public var voiceRate = 1.05
    public var englishVoices: [VoiceChoice] = []
    public var hinglishVoices: [VoiceChoice] = []
    public var hasNaturalVoice = true
    public var onPreviewVoice: (_ id: String, _ hinglish: Bool) -> Void = { _, _ in }
    // Voice library (downloadable voices) and options for the voice in use
    public var voiceLibrary: [VoiceLibraryRow] = []
    /// Engine of the English voice in use ("phonon", "kokoro", "pocket", "supertonic", "" for Apple).
    public var activeVoiceEngine = ""
    public var activeVoiceName = ""
    public var phononExpressiveness = 0.5
    public var pocketExpressiveness = 0.5
    public var supertonicSteps = 8
    /// Library actions: "download", "cancel", "retry", "preview", "use", "delete" with the voice id.
    public var onVoiceLibrary: (_ action: String, _ voiceID: String) -> Void = { _, _ in }
    // Shortcuts
    public var gestureKey = "Control"
    public var fasterSingleTap = false
    // Privacy
    public var localOnly = false
    public var cloudSpeechFallback = true
    // Status rows
    public var providers: [ConnectionRow] = []
    public var chromeProfiles: [ConnectionRow] = []
    public var permissions: [ConnectionRow] = []
    public var extras = SettingsExtras()
    public var onChange: (SettingsModel) -> Void = { _ in }
    public var onAction: (String) -> Void = { _ in }
    public init() {}
}

public struct SettingsView: View {
    @Bindable var model: SettingsModel
    public init(model: SettingsModel) { self.model = model }

    public var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.page }, set: { if let p = $0 { model.page = p } })) {
                ForEach(groups, id: \.0) { group, pages in
                    Section(group) {
                        ForEach(pages) { p in Label(p.rawValue, systemImage: p.symbol).tag(p) }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 232)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(model.page.rawValue).font(OmiTheme.title(30)).tracking(-0.6).foregroundStyle(OmiTheme.tx)
                    Text(subtitle).font(OmiTheme.body(15)).foregroundStyle(OmiTheme.tx3).padding(.bottom, 6)
                    page
                }
                .padding(.horizontal, 36).padding(.vertical, 28)
                .frame(maxWidth: 760, alignment: .leading)
            }
            .background(OmiTheme.bg)
        }
        .onChange(of: snapshotKey) { model.onChange(model) }
        .tint(OmiTheme.accent)
        .sheet(isPresented: Binding(get: { model.extras.addingProvider }, set: { model.extras.addingProvider = $0 })) { AddProviderSheet(x: model.extras) }
        .frame(minWidth: 900, minHeight: 620)
    }

    private func voicePicker(_ selection: Binding<String>, _ voices: [VoiceChoice], hinglish: Bool) -> some View {
        HStack(spacing: 8) {
            Picker("", selection: selection) {
                Text("Automatic (best installed)").tag("")
                ForEach(voices) { v in Text("\(v.name)  ·  \(v.detail)").tag(v.id) }
            }
            .labelsHidden()
            .frame(width: 260, alignment: .trailing)
            Button { model.onPreviewVoice(selection.wrappedValue, hinglish) } label: { Image(systemName: "play.fill") }
                .buttonStyle(SoftButtonStyle()).help("Preview")
        }
    }

    private var groups: [(String, [SettingsPage])] {
        var order: [String] = []
        var map: [String: [SettingsPage]] = [:]
        for p in SettingsPage.allCases {
            if map[p.group] == nil { order.append(p.group) }
            map[p.group, default: []].append(p)
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    /// Cheap change detector for persisted values.
    private var snapshotKey: String {
        "\(model.ownerName)|\(model.quietMode)|\(model.speakReplies)|\(model.followUpSeconds)|\(model.launchAtLogin)|\(model.heyOmi)|\(model.plainOmi)|\(model.sensitivity)|\(model.voiceID)|\(model.bargeIn)|\(model.earconVolume)|\(model.gestureKey)|\(model.fasterSingleTap)|\(model.localOnly)|\(model.cloudSpeechFallback)|\(model.voiceEnglish)|\(model.voiceHinglish)|\(model.voiceRate)|\(model.phononExpressiveness)|\(model.pocketExpressiveness)|\(model.supertonicSteps)"
    }

    private var subtitle: String {
        switch model.page {
        case .general: "How Omi behaves day to day."
        case .voice: "How you call Omi, and how it sounds."
        case .shortcuts: "Keys for talking, dictating and stopping."
        case .providers: "Where bigger tasks go. Simple ones never leave your Mac."
        case .routing: "Which model handles which job, and your spending limits."
        case .privacy: "What Omi can see, and what leaves this Mac."
        case .google: "Gmail and Calendar accounts."
        case .chrome: "Chrome profiles Omi can use."
        case .whatsapp: "How Omi reads and sends WhatsApp messages."
        case .spotify: "Music control and search."
        case .terminal: "Commands, dev servers and Claude Code."
        case .memory: "What Omi remembers about you. Stored only on this Mac."
        case .aboutYou: "The short notes Omi always keeps in mind."
        case .history: "Every task, with steps, timings and what was sent."
        case .speed: "How fast Omi is, and what it costs."
        case .skills: "Things Omi can do instantly."
        case .about: "Omi by Voicely."
        }
    }

    @ViewBuilder private var page: some View {
        switch model.page {
        case .general:
            card {
                row("Your name", "Omi uses it in greetings") { TextField("Name", text: $model.ownerName).textFieldStyle(.roundedBorder).frame(width: 200) }
                row("Speak replies", "When you talk to Omi, it answers out loud") { Toggle("", isOn: $model.speakReplies).toggleStyle(.switch) }
                row("Quiet mode", "Text only; sounds stay on") { Toggle("", isOn: $model.quietMode).toggleStyle(.switch) }
                row("Follow-up window", "Keep listening after an answer: \(Int(model.followUpSeconds)) s") { Slider(value: $model.followUpSeconds, in: 0...15, step: 1).frame(width: 200) }
                row("Open at login", nil) { Toggle("", isOn: $model.launchAtLogin).toggleStyle(.switch) }
            }
        case .voice:
            card {
                row("“Hey Omi”", "Wake phrase") { Toggle("", isOn: $model.heyOmi).toggleStyle(.switch) }
                row("“Omi”", "Short wake word; may trigger by mistake more often") { Toggle("", isOn: $model.plainOmi).toggleStyle(.switch) }
                row("Wake sensitivity", "Higher catches more, but may trigger by mistake") { Slider(value: $model.sensitivity, in: 0...1).frame(width: 200) }
                row("Only my voice", "Others can't wake Omi or hear personal things") { Toggle("", isOn: $model.voiceID).toggleStyle(.switch) }
                row("Interrupt by talking", "Omi stops when you start speaking") { Toggle("", isOn: $model.bargeIn).toggleStyle(.switch) }
                row("Sound volume", nil) { Slider(value: $model.earconVolume, in: 0...1).frame(width: 200) }
            }
            Text("How Omi sounds").font(OmiTheme.body(13).weight(.semibold)).foregroundStyle(OmiTheme.tx3).padding(.top, 8)
            card {
                row("English voice", "Used when you talk in English") {
                    voicePicker($model.voiceEnglish, model.englishVoices, hinglish: false)
                }
                row("Hinglish voice", "Used when you talk in Hinglish or Hindi") {
                    voicePicker($model.voiceHinglish, model.hinglishVoices, hinglish: true)
                }
                row("Speaking speed", String(format: "%.2f×", model.voiceRate)) {
                    Slider(value: $model.voiceRate, in: 0.8...1.4, step: 0.05).frame(width: 200)
                }
                if !model.hasNaturalVoice {
                    row("Get a more natural voice", "Free from Apple, about 2 minutes: download “Ava (Premium)” and “Isha (Enhanced)”") {
                        Button("Open voice downloads") { model.onAction("openVoices") }.buttonStyle(SoftButtonStyle())
                    }
                }
            }
            voiceLibrarySection
        case .shortcuts:
            card {
                row("Gesture key", "Option opens Omi · Control dictates (tap again to close)") {
                    Picker("", selection: $model.gestureKey) { ForEach(["Control", "Right Option", "Right Command", "fn"], id: \.self) { Text($0) } }.frame(width: 200)
                }
                row("Faster single tap", "Opens instantly; dictation moves to its own shortcut") { Toggle("", isOn: $model.fasterSingleTap).toggleStyle(.switch) }
                row("Stop the current task", nil) { KeyCap("⌘ .") }
                row("Cancel / close", nil) { KeyCap("esc") }
            }
        case .providers:
            statusCard(model.providers, empty: "No providers yet. Add the ET gateway or any OpenAI/Gemini-compatible URL.")
            HStack { Spacer(); Button("Add provider") { model.extras.draft = ProviderDraft(); model.extras.testResult = nil; model.extras.addingProvider = true }.buttonStyle(InkButtonStyle()) }
        case .privacy:
            card {
                row("Local-only mode", "Nothing leaves this Mac. Bigger tasks are turned off.") { Toggle("", isOn: $model.localOnly).toggleStyle(.switch) }
                row("Cloud speech fallback", "Only if on-device speech fails; shown in History") { Toggle("", isOn: $model.cloudSpeechFallback).toggleStyle(.switch) }
            }
            statusCard(model.permissions, empty: "")
        case .chrome:
            statusCard(model.chromeProfiles, empty: "No Chrome profile connected yet. Load the Omi extension in Chrome (Developer mode → Load unpacked).")
            HStack { Spacer(); Button("Connect another profile") { model.onAction("chrome.connect") }.buttonStyle(SoftButtonStyle()) }
        case .memory: MemoryPage(x: model.extras)
        case .history: HistoryPage(x: model.extras)
        case .speed: SpeedPage(x: model.extras)
        case .routing: RoutingPage(x: model.extras)
        case .google:
            statusCard(model.extras.googleAccounts, empty: "No Google account connected. Connect to let Omi read and send Gmail and manage Calendar.")
            HStack { Spacer(); Button("Connect Google account") { model.extras.onConnectGoogle() }.buttonStyle(InkButtonStyle()) }
        default:
            card {
                Text("Coming with this feature.").font(OmiTheme.body()).foregroundStyle(OmiTheme.tx3).padding(.vertical, 14)
            }
        }
    }

    func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(.horizontal, 20).padding(.vertical, 4)
            .background(OmiTheme.card, in: RoundedRectangle(cornerRadius: OmiTheme.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: OmiTheme.cardRadius).strokeBorder(OmiTheme.line))
    }

    func row<C: View>(_ title: String, _ detail: String?, @ViewBuilder control: () -> C) -> some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(OmiTheme.body(14.5)).foregroundStyle(OmiTheme.tx)
                if let detail { Text(detail).font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3) }
            }
            Spacer()
            control()
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Rectangle().fill(OmiTheme.line).frame(height: 1) }
    }

    @ViewBuilder private func statusCard(_ rows: [ConnectionRow], empty: String) -> some View {
        if rows.isEmpty {
            if !empty.isEmpty { card { Text(empty).font(OmiTheme.body()).foregroundStyle(OmiTheme.tx3).padding(.vertical, 14) } }
        } else {
            card {
                ForEach(rows) { r in
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.title).font(OmiTheme.body(15).weight(.medium)).foregroundStyle(OmiTheme.tx)
                            Text(r.detail).font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3)
                        }
                        Spacer()
                        Badge(r.status, tone: r.ok ? .green : .gray)
                        if let l = r.latency { Text(l).font(OmiTheme.code).foregroundStyle(OmiTheme.tx3).frame(width: 64, alignment: .trailing) }
                    }
                    .padding(.vertical, 12)
                    .overlay(alignment: .bottom) { Rectangle().fill(OmiTheme.line).frame(height: 1) }
                }
            }
        }
    }
}
