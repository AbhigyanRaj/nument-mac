import OmiFoundation
import SwiftUI

/// Settings window (implementation.md Step 4.6 / 29.2). Pages are filled in as features land;
/// each page reads/writes through `SettingsBindings` supplied by the app so OmiUI stays dependency-free.
public enum SettingsPage: String, CaseIterable, Identifiable, Sendable {
    case meetings = "Meetings", dictations = "Dictations", dictionary = "Dictionary"
    case general = "General", plan = "Plan", voice = "Voice", shortcuts = "Shortcuts", proactive = "Proactive"
    case privacy = "Privacy"
    case google = "Google", connectors = "Connectors", chrome = "Chrome", whatsapp = "WhatsApp", spotify = "Spotify"
    case terminal = "Terminal & coding"
    case memory = "Memory", aboutYou = "About you"
    case history = "History", speed = "Speed & cost"
    case skills = "Skills", labs = "Labs", about = "About"
    public var id: String { rawValue }

    /// Pages that fill the pane themselves (lists, transcripts), without the settings title and scroll.
    public var isWorkspace: Bool { self == .meetings || self == .dictations || self == .dictionary }

    var group: String {
        switch self {
        case .meetings, .dictations, .dictionary: "Nument"
        case .general, .plan, .voice, .shortcuts, .proactive: "App"
        case .privacy: "App"
        case .google, .connectors, .chrome, .whatsapp, .spotify, .terminal: "Apps & accounts"
        case .memory, .aboutYou: "You"
        case .history, .speed: "Activity"
        case .skills, .labs, .about: "More"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"; case .plan: "crown"; case .voice: "waveform"; case .shortcuts: "command"; case .proactive: "bell.badge"
        case .privacy: "lock.shield"
        case .google: "envelope"; case .connectors: "point.3.connected.trianglepath.dotted"; case .chrome: "globe"; case .whatsapp: "message"; case .spotify: "music.note"
        case .terminal: "terminal"; case .memory: "brain"; case .aboutYou: "person.crop.circle"
        case .meetings: "person.2.wave.2"; case .dictations: "text.bubble"; case .dictionary: "character.book.closed"
        case .history: "clock.arrow.circlepath"; case .speed: "gauge.with.dots.needle.33percent"
        case .skills: "sparkles"; case .labs: "flask"; case .about: "info.circle"
        }
    }
}

extension SettingsPage {
    /// Sidebar icon: a real app icon where there is one, else a white symbol on a system colour.
    var icon: (symbol: String, color: UInt32, app: String?) {
        switch self {
        case .general: ("gearshape", 0x8E8E93, nil)
        case .plan: ("crown.fill", 0x556ADC, nil)
        case .voice: ("waveform", 0xFF9500, nil)
        case .shortcuts: ("command", 0x636366, nil)
        case .proactive: ("bell.fill", 0xFF2D55, nil)
        case .privacy: ("hand.raised.fill", 0xFF3B30, nil)
        case .google: ("envelope.fill", 0x0A84FF, nil)
        case .connectors: ("puzzlepiece.extension.fill", 0x5E5CE6, nil)
        case .chrome: ("globe", 0x0A84FF, "com.google.Chrome")
        case .whatsapp: ("message.fill", 0x34C759, "net.whatsapp.WhatsApp")
        case .spotify: ("music.note", 0x1DB954, "com.spotify.client")
        case .terminal: ("chevron.left.forwardslash.chevron.right", 0x5856D6, nil)
        case .memory: ("brain", 0x34C759, nil)
        case .aboutYou: ("person.fill", 0xA2845E, nil)
        case .meetings: ("person.2.wave.2.fill", 0xFF3B30, nil)
        case .dictations: ("text.bubble.fill", 0x5856D6, nil)
        case .dictionary: ("character.book.closed.fill", 0x34C759, nil)
        case .history: ("clock.fill", 0x8E8E93, nil)
        case .speed: ("gauge.with.dots.needle.67percent", 0xFF9F0A, nil)
        case .skills: ("sparkles", 0xAF52DE, nil)
        case .labs: ("flask.fill", 0x30B0C7, nil)
        case .about: ("info", 0x8E8E93, nil)
        }
    }
}

/// One sidebar row: 18 pt icon square, 12.5 pt label; selected rows get the indigo 10% wash.
struct SidebarRow: View {
    let page: SettingsPage
    let selected: Bool
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                let i = page.icon
                if let app = i.app, AppIcon.icon(app) != nil {
                    AppIcon(app, size: 20).frame(width: 18, height: 18)
                } else {
                    IconSquare(i.symbol, Color(hex: i.color), size: 18)
                }
                Text(page.rawValue).font(Paper.ui(12.5, selected ? .medium : .regular))
                    .foregroundStyle(selected ? Paper.ink : Paper.ink2).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).frame(height: 28)
            .background(selected ? Paper.accentSoft : (hover ? Color.primary.opacity(0.04) : .clear),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityAddTraits(selected ? [.isSelected] : [])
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
    /// What the assistant is called ("Omi"); the wake word follows it.
    public var assistantName = "Omi"
    // Nument account (read-only here; actions go through `onAction`: "account.signIn", "account.signOut", "updates.check")
    public var accountEmail = ""
    public var accountStatus = ""
    /// "Today: ₹0.42 of ₹15 · resets 12:00 AM" (empty until the first heartbeat).
    public var usageLine = ""
    public var usageFraction: Double?
    public var quietMode = false
    public var speakReplies = true
    public var followUpSeconds = 8.0
    public var launchAtLogin = true
    // Voice
    public var heyOmi = false
    public var plainOmi = false
    public var sensitivity = 0.5
    public var voiceID = false
    public var bargeIn = true
    public var earconVolume = 0.6
    // How Omi sounds ("" = automatic: best installed voice)
    public var voiceEnglish = ""
    public var voiceHinglish = ""
    public var voiceRate = 1.05
    public var englishVoices: [VoiceChoice] = []
    /// Voices that read Hindi (Supertonic F1/M1 when installed, Apple hi-IN). `voiceHinglish` holds the pick.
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
    // Proactive (times are minutes after midnight)
    public var briefEnabled = true
    public var briefMinutes = 8 * 60
    public var proactiveSpeak = false
    public var nudgesEnabled = true
    public var maxNudgesPerHour = 3
    public var quietHours = true
    public var quietStart = 22 * 60
    public var quietEnd = 7 * 60
    public var memoryReview = true
    // Shortcuts
    public var gestureKey = "Control"
    public var omiKey = "Option"
    public var fasterSingleTap = false
    // Privacy
    public var localOnly = false
    public var meetingsMode = "Ask each time"
    public var timelineEnabled = true
    public var clipboardEnabled = true
    /// Opt-in error reports (queued on this Mac; nothing is sent without an upload address).
    public var errorReports = false
    // Terminal & coding: the agent "dev.code" hands work to (display name).
    public var codingEngine = "Claude Code"
    public static let codingEngines = ["Claude Code", "Codex", "OpenCode"]
    /// Live status rows per feature page (WhatsApp, Spotify, Terminal, About…).
    public var pageStatus: [String: [ConnectionRow]] = [:]
    public var cloudSpeechFallback = true
    public var listeningMode = "Smart"
    public var echoCancellation = false
    public var dictationLevel = "Balanced"
    public var dictationTone = "Auto"
    public static let dictationLevels = ["Fast", "Balanced", "Polished"]
    public static let dictationTones = ["Auto", "Casual", "Professional", "Formal", "Concise"]
    // Labs
    public var labsComputerControl = false
    public var labsShellAndCode = false
    public var labsWhatsAppSend = false
    public var labsGmail = false
    public var labsFileDelete = false
    public var labsProactive = false
    public var labsSpeakerBargeIn = false
    public var voiceLab = true
    // Status rows
    public var chromeProfiles: [ConnectionRow] = []
    /// Settings → Chrome: every Chrome profile with its connection status and a per-profile Set up.
    public var chrome = ChromeSetupModel()
    public var permissions: [ConnectionRow] = []
    public var extras = SettingsExtras()
    public var onChange: (SettingsModel) -> Void = { _ in }
    public var onAction: (String) -> Void = { _ in }
    public static let keyChoices = ["Option", "Right Option", "Control", "Right Command", "fn"]
    /// Meetings, dictations and learned words (the Nument pages).
    public var app: NumentAppModel?
    /// Settings → Plan: the owner's plan, usage, locks and coming-soon features (also drives the Labs locks).
    public var plan = PlanModel()
    public init() {}
}

public struct SettingsView: View {
    @Bindable var model: SettingsModel
    /// Coming-soon cards on the Plan page grow into their sheet through this namespace.
    @Namespace private var teaserSpace
    public init(model: SettingsModel) { self.model = model }

    public var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 220)
            if model.page.isWorkspace, let app = model.app {
                Group {
                    switch model.page {
                    case .meetings: MeetingsPage(model: app)
                    case .dictations: DictationsPage(model: app)
                    default: DictionaryPage(model: app)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Paper.surface)
                .id(model.page)
                .transition(.opacity)
            } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.page.rawValue).font(Paper.title(22)).tracking(-0.44).foregroundStyle(Paper.ink)
                            .accessibilityAddTraits(.isHeader)
                        Text(subtitle).font(Paper.ui(12.5)).foregroundStyle(Paper.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.bottom, 4)
                    page
                }
                .controlSize(.small)
                .padding(.horizontal, 40).padding(.top, 34).padding(.bottom, 28)
                .frame(maxWidth: 720, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(model.page)
                .transition(.opacity)
            }
            .scrollContentBackground(.hidden)
            .background(Paper.surface)
            .overlay { teaserSheet }
            }
        }
        .font(Paper.ui(13))
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
        .animation(.easeOut(duration: 0.15), value: model.page)
        .onChange(of: snapshotKey) { model.onChange(model) }
        .frame(minWidth: 880, minHeight: 600)
    }

    /// The expanded coming-soon teaser, over the page pane (outside the scroll view so it can grow from its card).
    @ViewBuilder private var teaserSheet: some View {
        if model.page == .plan, let key = model.plan.expandedTeaser, let f = model.plan.shown.feature(key) {
            ZStack {
                Color.black.opacity(0.16)
                    .ignoresSafeArea()
                    .onTapGesture { model.plan.closeTeaser() }
                    .transition(.opacity)
                ComingSoonSheet(feature: f, wanted: model.plan.wants(f.key),
                                onWant: { model.plan.want(f.key) }, onClose: { model.plan.closeTeaser() })
                    .matchedGeometryEffect(id: "soon-" + f.key, in: teaserSpace)
                    .padding(24)
            }
        }
    }

    // MARK: sidebar

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(groups, id: \.0) { group, pages in
                    Text(group).font(Paper.mono(10)).tracking(10 * 0.14).textCase(.uppercase).foregroundStyle(Paper.ink4)
                        .padding(.leading, 10).padding(.top, group == groups.first?.0 ? 0 : 14).padding(.bottom, 5)
                    ForEach(pages) { p in
                        SidebarRow(page: p, selected: model.page == p) { model.page = p }
                    }
                }
            }
            .padding(.horizontal, 10).padding(.top, 48).padding(.bottom, 16)
        }
        .scrollIndicators(.never)
        .background(Paper.soft)
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.upArrow) { move(-1); return .handled }
        .onKeyPress(.downArrow) { move(1); return .handled }
    }

    private func move(_ d: Int) {
        let all = SettingsPage.allCases
        guard let i = all.firstIndex(of: model.page) else { return }
        model.page = all[min(max(i + d, 0), all.count - 1)]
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
        "\(model.ownerName)|\(model.assistantName)|\(model.quietMode)|\(model.speakReplies)|\(model.followUpSeconds)|\(model.launchAtLogin)|\(model.heyOmi)|\(model.plainOmi)|\(model.sensitivity)|\(model.voiceID)|\(model.bargeIn)|\(model.earconVolume)|\(model.gestureKey)|\(model.omiKey)|\(model.fasterSingleTap)|\(model.localOnly)|\(model.cloudSpeechFallback)|\(model.voiceEnglish)|\(model.voiceHinglish)|\(model.voiceRate)|\(model.meetingsMode)|\(model.timelineEnabled)|\(model.clipboardEnabled)|\(model.phononExpressiveness)|\(model.pocketExpressiveness)|\(model.supertonicSteps)|\(model.listeningMode)|\(model.echoCancellation)|\(model.voiceLab)|\(model.codingEngine)|\(model.errorReports)|\(model.dictationLevel)|\(model.dictationTone)" + proactiveKey + labsKey
    }

    private var labsKey: String {
        "|\(model.labsComputerControl)|\(model.labsShellAndCode)|\(model.labsWhatsAppSend)|\(model.labsGmail)|\(model.labsFileDelete)|\(model.labsProactive)|\(model.labsSpeakerBargeIn)"
    }

    private var proactiveKey: String {
        "|\(model.briefEnabled)|\(model.briefMinutes)|\(model.proactiveSpeak)|\(model.nudgesEnabled)|\(model.maxNudgesPerHour)|\(model.quietHours)|\(model.quietStart)|\(model.quietEnd)|\(model.memoryReview)"
    }

    /// A minutes-after-midnight value as a time picker.
    private func timePicker(_ minutes: Binding<Int>) -> some View {
        DatePicker("", selection: Binding(
            get: { Calendar.current.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60, second: 0, of: Date()) ?? Date() },
            set: { let c = Calendar.current.dateComponents([.hour, .minute], from: $0); minutes.wrappedValue = (c.hour ?? 0) * 60 + (c.minute ?? 0) }),
            displayedComponents: .hourAndMinute)
            .labelsHidden().frame(width: 110)
    }

    private var dictationLevelHelp: String {
        switch model.dictationLevel {
        case "Fast": "Instant and free: no AI call. Slightly higher chance of mistakes."
        case "Polished" where !model.plan.shown.allows("polished_dictation"):
            "Polished is part of Premium. Until then, dictation uses Balanced."
        case "Polished": "A full rewrite into clean writing in your chosen tone. About 1.5 to 2 seconds."
        default: "Grammar, spelling and formatting fixed in about a second. Recommended."
        }
    }

    /// The assistant's name for copy ("Omi" unless renamed).
    private var assistant: String {
        let t = model.assistantName.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "Omi" : t
    }

    private var subtitle: String {
        switch model.page {
        case .general: "How \(assistant) behaves day to day, and your Nument account."
        case .plan: "What your plan includes, what Premium adds, and what\u{2019}s coming next."
        case .voice: "How you call Omi, and how it sounds."
        case .shortcuts: "Keys for talking, dictating and stopping."
        case .proactive: "Morning brief, nudges and reminders, and when Omi stays quiet."
        case .privacy: "What Omi can see, and what leaves this Mac."
        case .google: "Gmail and Calendar accounts."
        case .connectors: "Notion, Linear, Jira, GitHub and any other MCP server."
        case .chrome: "Chrome profiles Omi can use."
        case .whatsapp: "How Omi reads and sends WhatsApp messages."
        case .spotify: "Music control and search."
        case .terminal: "Commands, dev servers and Claude Code."
        case .memory: "What Omi remembers about you. Stored only on this Mac."
        case .aboutYou: "The short notes Omi always keeps in mind."
        case .meetings: "Live transcripts, notes and chat for your calls."
        case .dictations, .dictionary: ""
        case .history: "Every task, with steps, timings and what was sent."
        case .speed: "How fast Omi is, and what it costs."
        case .skills: "Things Omi can do instantly."
        case .labs: "Features still in development. Off by default; turn one on to try it."
        case .about: "Nument, with \(assistant) as your assistant."
        }
    }

    @ViewBuilder private var page: some View {
        switch model.page {
        case .general:
            card {
                row("Your name", "\(assistant) uses it in greetings") { TextField("Name", text: $model.ownerName).textFieldStyle(.roundedBorder).frame(width: 200) }
                row("Your assistant's name", "Say \u{201C}Hey \(assistant)\u{201D} to call it. Only \u{201C}Omi\u{201D} uses the trained wake word; other names use speech recognition.") {
                    TextField("Omi", text: $model.assistantName).textFieldStyle(.roundedBorder).frame(width: 200)
                }
                row("Speak replies", "When you talk to Omi, it answers out loud") { Toggle("", isOn: $model.speakReplies).toggleStyle(.switch) }
                row("Gentle reminders", "Omi mentions things you said you'd do, once, when relevant") {
                    Toggle("", isOn: Binding(get: { !model.quietMode }, set: { model.quietMode = !$0 })).toggleStyle(.switch)
                }
                row("Follow-up window", "Keep listening after an answer: \(Int(model.followUpSeconds)) s") { Slider(value: $model.followUpSeconds, in: 0...15, step: 1).frame(width: 200) }
                row("Open at login", nil) { Toggle("", isOn: $model.launchAtLogin).toggleStyle(.switch) }
            }
            groupHeader("Nument account")
            card {
                row(model.accountEmail.isEmpty ? "Not signed in" : model.accountEmail, model.accountStatus.isEmpty ? nil : model.accountStatus) {
                    if !model.accountEmail.isEmpty {
                        Button { model.page = .plan } label: { PlanBadge(entitlements: model.plan.shown) }
                            .buttonStyle(PressStyle()).help("See your plan")
                        Button("Sign out") { model.onAction("account.signOut") }.buttonStyle(SoftButtonStyle())
                    } else {
                        Button("Sign in\u{2026}") { model.onAction("account.signIn") }.buttonStyle(SoftButtonStyle())
                    }
                }
                row("Usage", model.usageLine.isEmpty ? "Shows after the first check with Nument." : model.usageLine) {
                    if let f = model.usageFraction {
                        ProgressView(value: f).progressViewStyle(.linear).tint(f > 0.85 ? Color(hex: 0xFF9500) : Paper.accent).frame(width: 140)
                    }
                }
                row("Updates", "Nument checks once a day. You choose when to install.") {
                    Button("Check for Updates…") { model.onAction("updates.check") }.buttonStyle(SoftButtonStyle())
                }
            }
        case .plan:
            PlanPage(model: model.plan, space: teaserSpace)
        case .voice:
            card {
                row("Listening", "Smart: the mic (orange icon) is on only while you're at the Mac; off when locked, idle 5 min or in a call. The ⌥ key always works.") {
                    Picker("", selection: $model.listeningMode) { ForEach(["Smart", "Always", "Key only"], id: \.self) { Text($0) } }
                        .labelsHidden().frame(width: 130)
                }
                row("Interrupt by talking", "With headphones, Omi stops when you start speaking. On speakers, tap ⌥.") { Toggle("", isOn: $model.bargeIn).toggleStyle(.switch) }
                row("Sound volume", nil) { Slider(value: $model.earconVolume, in: 0...1).frame(width: 200) }
            }
            groupHeader("How Omi sounds")
            card {
                row("English voice", "Used when you talk in English") {
                    voicePicker($model.voiceEnglish, model.englishVoices, hinglish: false)
                }
                row("Hindi voice", "Used when you talk in Hindi or Hinglish; Omi answers in Hindi") {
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
                row("Talk to Omi", "Tap once to open, again to close") {
                    Picker("", selection: $model.omiKey) { ForEach(SettingsModel.keyChoices, id: \.self) { Text($0) } }.labelsHidden().frame(width: 200)
                }
                row("Dictation", "Tap once to start, again to insert") {
                    Picker("", selection: $model.gestureKey) { ForEach(SettingsModel.keyChoices, id: \.self) { Text($0) } }.labelsHidden().frame(width: 200)
                }
                row("Dictation quality", dictationLevelHelp) {
                    Picker("", selection: $model.dictationLevel) { ForEach(SettingsModel.dictationLevels, id: \.self) { Text($0) } }
                        .pickerStyle(.segmented).labelsHidden().frame(width: 260)
                }
                row("Polished tone", "Auto follows the app: casual in chat apps, formal in mail. Tap Shift while dictating to polish just that one.") {
                    Picker("", selection: $model.dictationTone) { ForEach(SettingsModel.dictationTones, id: \.self) { Text($0) } }.labelsHidden().frame(width: 200)
                }
                row("Stop the current task", nil) { KeyCap("⌘ .") }
                row("Cancel / close", nil) { KeyCap("esc") }
            }
        case .proactive:
            card {
                row("Morning brief", "Calendar, reminders, important mail, unread WhatsApp and promises due, on your first minute at the Mac") {
                    premium("proactive") {
                        HStack(spacing: 10) {
                            if model.briefEnabled { timePicker($model.briefMinutes) }
                            Toggle("", isOn: $model.briefEnabled).toggleStyle(.switch)
                        }
                    }
                }
                row("Nudges", "Meetings 5 minutes before (who, and what you last discussed), and promises you made (at most 2 a day; say “done” or “later”)") {
                    premium("proactive") { Toggle("", isOn: $model.nudgesEnabled).toggleStyle(.switch) }
                }
                row("At most", "\(model.maxNudgesPerHour) nudges an hour") {
                    Stepper("", value: $model.maxNudgesPerHour, in: 1...10).labelsHidden()
                }
                row("Say them out loud", "Otherwise Omi only shows a card") { Toggle("", isOn: $model.proactiveSpeak).toggleStyle(.switch) }
                row("Weekly memory check", "Once a week: what Omi learned about you, to keep or forget") {
                    Toggle("", isOn: $model.memoryReview).toggleStyle(.switch)
                }
            }
            groupHeader("Quiet hours")
            card {
                row("Quiet hours", "No brief or nudges. Reminders you asked for still come.") {
                    Toggle("", isOn: $model.quietHours).toggleStyle(.switch)
                }
                if model.quietHours {
                    row("From", nil) { timePicker($model.quietStart) }
                    row("Until", nil) { timePicker($model.quietEnd) }
                }
            }
            Text("Never during calls or dictation. Reminders and watches: say “remind me at 6 to call Maa” or “tell me when Rahul replies”.")
                .font(Paper.ui(12)).foregroundStyle(Paper.ink3).fixedSize(horizontal: false, vertical: true)
        case .privacy:
            card {
                row("Meeting notes", "Google Meet calls in Chrome. Audio is deleted after the call.") {
                    Picker("", selection: $model.meetingsMode) { ForEach(["Ask each time", "Always", "Never"], id: \.self) { Text($0) } }
                        .labelsHidden().frame(width: 170)
                }
                row("Voice lab", "Keeps your last 100 voice requests on this Mac for 7 days so recognition can be tuned to your voice") {
                    Toggle("", isOn: $model.voiceLab).toggleStyle(.switch)
                }
                row("Activity timeline", "Apps, page titles and files you used, so “that site from yesterday” works") {
                    Toggle("", isOn: $model.timelineEnabled).toggleStyle(.switch)
                }
                row("Clipboard history", "Find something you copied earlier. Passwords are never kept.") {
                    Toggle("", isOn: $model.clipboardEnabled).toggleStyle(.switch)
                }
                row("Send error reports", "Failed or stuck tasks: tool errors, timings, models and app version, with names masked. Never audio or your messages. Kept on this Mac for 7 days; nothing is uploaded yet.") {
                    HStack(spacing: 10) {
                        Button("Export…") { model.onAction("errorReports.export") }.buttonStyle(SoftButtonStyle())
                        Toggle("", isOn: $model.errorReports).toggleStyle(.switch)
                    }
                }
            }
            Text("Stays on this Mac: your voice, dictated text, memory, timeline, clipboard and voice print. Sent to Nument's AI service: the text of a request, with names masked. Tester analytics: your requests and \(assistant)'s replies with sensitive data masked.")
                .font(Paper.ui(12)).foregroundStyle(Paper.ink3).fixedSize(horizontal: false, vertical: true)
            statusCard(model.permissions, empty: "")
        case .chrome:
            ChromeProfilesList(model: model.chrome)
            Text("Do it once in each profile you want Omi to use. No Web Store needed.")
                .font(Paper.ui(12)).foregroundStyle(Paper.ink3)
            examplesCard(["Summarize this page", "Switch to my Gmail tab", "Play lo-fi on YouTube", "Open my college mail in the iiitd profile"])
        case .memory: MemoryPage(x: model.extras)
        case .history: HistoryPage(x: model.extras)
        case .speed: SpeedPage(x: model.extras)
        case .google:
            GooglePage(x: model.extras)
        case .connectors:
            ConnectorsPage(x: model.extras)
        case .whatsapp:
            statusCard(model.pageStatus["whatsapp"] ?? [], empty: "")
            examplesCard(["Any unread on WhatsApp?", "Read Maa's last messages", "Message Rahul: running 10 min late", "Call Papa on WhatsApp"])
            Text("Omi reads the WhatsApp app on your Mac and always asks before sending or calling.").font(Paper.ui(12)).foregroundStyle(Paper.ink3)
        case .spotify:
            statusCard(model.pageStatus["spotify"] ?? [], empty: "")
            examplesCard(["Play lo-fi", "Next song", "What's playing?", "Pause the music"])
        case .terminal:
            statusCard(model.pageStatus["terminal"] ?? [], empty: "")
            card {
                row("Coding agent", "Opens in a Terminal window in the project folder. Say “ask Codex…” to pick another for one task.") {
                    Picker("", selection: $model.codingEngine) { ForEach(SettingsModel.codingEngines, id: \.self) { Text($0) } }
                        .labelsHidden().frame(width: 170)
                }
            }
            examplesCard(["Start the dev server for nument", "Is port 3000 busy?", "Ask Claude Code to fix the failing test", "Ask Codex to add tests in omi", "What's my git status?"])
            Text("Risky commands always need your OK. Coding work runs where you can see it, in Terminal.").font(Paper.ui(12)).foregroundStyle(Paper.ink3)
        case .meetings, .dictations, .dictionary:
            EmptyView()
        case .labs:
            groupHeader("Voice")
            card {
                row("\u{201C}Hey \(assistant)\u{201D}", "Wake phrase. Still learning accents, so it can miss you or wake by mistake.") {
                    premium("wake_word") { Toggle("", isOn: $model.heyOmi).toggleStyle(.switch) }
                }
                row("\u{201C}\(assistant)\u{201D}", "Short wake word; wakes by mistake more often") {
                    premium("wake_word") { Toggle("", isOn: $model.plainOmi).toggleStyle(.switch) }
                }
                if model.heyOmi || model.plainOmi {
                    row("Wake sensitivity", "Higher catches more, but may trigger by mistake") { Slider(value: $model.sensitivity, in: 0...1).frame(width: 200) }
                }
                row("Echo cancellation", "On speakers, Omi tries not to hear its own voice. Can make your mic sound muffled.") {
                    Toggle("", isOn: $model.echoCancellation).toggleStyle(.switch)
                }
                row("Interrupt on speakers", "Talk over Omi without headphones. Needs echo cancellation.") {
                    premium("speaker_bargein") { Toggle("", isOn: $model.labsSpeakerBargeIn).toggleStyle(.switch) }
                }
                row("Only my voice", "Others can't wake Omi or hear personal things") {
                    HStack(spacing: 10) {
                        Button("Teach again") { model.onAction("voiceid.reteach") }.buttonStyle(SoftButtonStyle())
                        Toggle("", isOn: $model.voiceID).toggleStyle(.switch)
                    }
                }
            }
            groupHeader("Actions")
            card {
                row("Control any app", "Omi clicks and types in apps it has no direct tool for. Slow, and can get it wrong.") {
                    premium("app_control") { Toggle("", isOn: $model.labsComputerControl).toggleStyle(.switch) }
                }
                row("Coding agents", "Hand coding work to Claude Code, Codex or OpenCode. Terminal commands work without this.") {
                    premium("coding_agents") { Toggle("", isOn: $model.labsShellAndCode).toggleStyle(.switch) }
                }
                row("Move files to Trash", "Lets Omi delete files (it always asks first)") {
                    premium("files_trash") { Toggle("", isOn: $model.labsFileDelete).toggleStyle(.switch) }
                }
                row("Suggestions and watchers", "Nudges before meetings, and \u{201C}tell me when Rahul replies\u{201D}") {
                    premium("proactive") { Toggle("", isOn: $model.labsProactive).toggleStyle(.switch) }
                }
            }
        case .skills:
            examplesCard(["What's my battery at?", "Set volume to 30", "Open Slack", "Find the PDF I downloaded yesterday", "Clean up my Downloads"], title: "Your Mac")
            examplesCard(["Remember that my sister's birthday is 12 March", "What did I promise Rahul?", "Make a note: call the bank"], title: "Memory and notes")
            examplesCard(["What did I copy earlier?", "That flights site from yesterday", "What did we decide in today's meeting?"], title: "Timeline and meetings")
            examplesCard(["What's on my calendar today?", "Any important email?", "Reply to Rahul: sounds good"], title: "Gmail and Calendar (after Settings → Google)")
            examplesCard(["Run my Log Water shortcut", "What shortcuts do I have?"], title: "Apple Shortcuts")
            examplesCard(["My open Jira tickets", "Find my Notion page about the launch plan"], title: "Connected apps (after Settings → Connectors)")
        case .about:
            statusCard(model.pageStatus["about"] ?? [], empty: "")
            HStack {
                Button("Report a problem") { model.onAction("report") }.buttonStyle(InkButtonStyle())
                Button("Open reports folder") { model.onAction("reports.open") }.buttonStyle(SoftButtonStyle())
                Spacer()
            }
            Text("Open source under the MIT licence. Voices: Phonon (Apache-2.0), Kokoro (Apache-2.0), Pocket TTS by Kyutai (CC-BY-4.0), Supertonic by Supertone (OpenRAIL-M). Speech: Qwen3-ASR (Apache-2.0).").font(Paper.ui(12)).foregroundStyle(Paper.ink3)
        default:
            statusCard(model.pageStatus[model.page.rawValue] ?? [], empty: "Nothing to set here yet.")
        }
    }

    private func examplesCard(_ items: [String], title: String = "Try saying") -> some View {
        card {
            Text(title).font(Paper.mono(10)).tracking(1.4).textCase(.uppercase).foregroundStyle(Paper.ink3).padding(.top, 12).padding(.bottom, 4)
            ForEach(items, id: \.self) { t in
                Text("\u{201C}\(t)\u{201D}").font(Paper.ui(13)).foregroundStyle(Paper.ink).padding(.vertical, 5)
            }
            Spacer().frame(height: 8)
        }
    }

    /// A grouped inset section (System Settings style). The last row's divider is clipped away.
    func card<C: View>(@ViewBuilder _ content: () -> C) -> some View { SettingsChrome.card(content) }

    func row<C: View>(_ title: String, _ detail: String?, @ViewBuilder control: () -> C) -> some View {
        SettingsChrome.row(title, detail, control: control)
    }

    /// Header above a group (DM Mono eyebrow).
    func groupHeader(_ title: String) -> some View { SettingsChrome.groupHeader(title) }

    /// A Premium control: itself when the plan allows `feature`, else a lock chip that opens Settings → Plan.
    @ViewBuilder private func premium<C: View>(_ feature: String, @ViewBuilder _ control: () -> C) -> some View {
        if model.plan.shown.allows(feature) {
            control()
        } else {
            PremiumLockChip { model.page = .plan }
        }
    }

    @ViewBuilder private func statusCard(_ rows: [ConnectionRow], empty: String) -> some View {
        if rows.isEmpty {
            if !empty.isEmpty { card { Text(empty).font(OmiType.body()).foregroundStyle(OmiColor.secondary).padding(.vertical, 14) } }
        } else {
            card {
                ForEach(rows) { r in
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.title).font(Paper.ui(13, .medium)).foregroundStyle(Paper.ink)
                            Text(r.detail).font(Paper.ui(11)).foregroundStyle(Paper.ink3)
                        }
                        Spacer()
                        Badge(r.status, tone: r.ok ? .green : .gray)
                        if let l = r.latency { Text(l).font(OmiType.code).foregroundStyle(OmiColor.secondary).frame(width: 64, alignment: .trailing) }
                    }
                    .frame(minHeight: 40).padding(.vertical, 4)
                    .overlay(alignment: .bottom) { Rectangle().fill(Paper.hairline).frame(height: 1) }
                }
            }
        }
    }
}

/// The Settings building blocks (card, row, group header), shared by SettingsView and the pages in their own files.
enum SettingsChrome {
    static func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(.horizontal, 14)
            .padding(.bottom, -1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
            .background(Paper.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Paper.hairline, lineWidth: 1))
    }

    /// A row: title and optional detail on the left, the control on the right. `icon` adds a small symbol tile.
    static func row<C: View>(_ title: String, _ detail: String?, icon: String? = nil,
                             @ViewBuilder control: () -> C) -> some View {
        HStack(alignment: .center, spacing: 14) {
            if let icon {
                Image(systemName: icon).font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Paper.ink2)
                    .frame(width: 26, height: 26)
                    .background(Paper.soft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .padding(.trailing, -4)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(Paper.ui(13)).foregroundStyle(Paper.ink)
                if let detail {
                    Text(detail).font(Paper.ui(11)).foregroundStyle(Paper.ink3).lineSpacing(1.5).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control()
        }
        .frame(minHeight: 40)
        .padding(.vertical, 4)
        .overlay(alignment: .bottom) { Rectangle().fill(Paper.hairline).frame(height: 1) }
    }

    /// Header above a group (DM Mono eyebrow).
    static func groupHeader(_ title: String) -> some View {
        Text(title).font(Paper.mono(10.5)).tracking(10.5 * 0.14).textCase(.uppercase).foregroundStyle(Paper.ink3)
            .padding(.top, 12).padding(.leading, 2)
    }
}
