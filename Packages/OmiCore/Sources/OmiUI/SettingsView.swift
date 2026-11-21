import SwiftUI

/// Settings window (implementation.md Step 4.6 / 29.2). Pages are filled in as features land;
/// each page reads/writes through `SettingsBindings` supplied by the app so OmiUI stays dependency-free.
public enum SettingsPage: String, CaseIterable, Identifiable, Sendable {
    case general = "General", voice = "Voice", shortcuts = "Shortcuts", proactive = "Proactive"
    case providers = "Providers", routing = "Routing", privacy = "Privacy"
    case google = "Google", connectors = "Connectors", chrome = "Chrome", whatsapp = "WhatsApp", spotify = "Spotify"
    case terminal = "Terminal & coding"
    case memory = "Memory", aboutYou = "About you"
    case history = "History", speed = "Speed & cost"
    case skills = "Skills", about = "About"
    public var id: String { rawValue }

    var group: String {
        switch self {
        case .general, .voice, .shortcuts, .proactive: "App"
        case .providers, .routing, .privacy: "Brain"
        case .google, .connectors, .chrome, .whatsapp, .spotify, .terminal: "Apps & accounts"
        case .memory, .aboutYou: "You"
        case .history, .speed: "Activity"
        case .skills, .about: "More"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"; case .voice: "waveform"; case .shortcuts: "command"; case .proactive: "bell.badge"
        case .providers: "cpu"; case .routing: "arrow.triangle.branch"; case .privacy: "lock.shield"
        case .google: "envelope"; case .connectors: "point.3.connected.trianglepath.dotted"; case .chrome: "globe"; case .whatsapp: "message"; case .spotify: "music.note"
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
    public var voiceLab = true
    // Status rows
    public var providers: [ConnectionRow] = []
    public var chromeProfiles: [ConnectionRow] = []
    /// Settings → Chrome: every Chrome profile with its connection status and a per-profile Set up.
    public var chrome = ChromeSetupModel()
    public var permissions: [ConnectionRow] = []
    public var extras = SettingsExtras()
    public var onChange: (SettingsModel) -> Void = { _ in }
    public var onAction: (String) -> Void = { _ in }
    public static let keyChoices = ["Option", "Right Option", "Control", "Right Command", "fn"]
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
                        ForEach(pages) { p in
                            Label { Text(p.rawValue) } icon: { SymbolTile(p.symbol, color: OmiColor.gray, size: 20) }
                                .tag(p)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 210, ideal: 228)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        SymbolTile(model.page.symbol, color: OmiColor.gray, size: 36)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.page.rawValue).font(.system(size: 20, weight: .bold)).foregroundStyle(OmiColor.primary)
                            Text(subtitle).font(.system(size: 12.5)).foregroundStyle(OmiColor.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.bottom, 6)
                    page
                }
                .controlSize(.small)
                .padding(.horizontal, 28).padding(.vertical, 24)
                .frame(maxWidth: 700, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .scrollContentBackground(.hidden)
        }
        .onChange(of: snapshotKey) { model.onChange(model) }
        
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
        "\(model.ownerName)|\(model.quietMode)|\(model.speakReplies)|\(model.followUpSeconds)|\(model.launchAtLogin)|\(model.heyOmi)|\(model.plainOmi)|\(model.sensitivity)|\(model.voiceID)|\(model.bargeIn)|\(model.earconVolume)|\(model.gestureKey)|\(model.omiKey)|\(model.fasterSingleTap)|\(model.localOnly)|\(model.cloudSpeechFallback)|\(model.voiceEnglish)|\(model.voiceHinglish)|\(model.voiceRate)|\(model.meetingsMode)|\(model.timelineEnabled)|\(model.clipboardEnabled)|\(model.phononExpressiveness)|\(model.pocketExpressiveness)|\(model.supertonicSteps)|\(model.listeningMode)|\(model.voiceLab)|\(model.codingEngine)|\(model.errorReports)" + proactiveKey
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

    private var subtitle: String {
        switch model.page {
        case .general: "How Omi behaves day to day."
        case .voice: "How you call Omi, and how it sounds."
        case .shortcuts: "Keys for talking, dictating and stopping."
        case .proactive: "Morning brief, nudges and reminders, and when Omi stays quiet."
        case .providers: "Where bigger tasks go. Simple ones never leave your Mac."
        case .routing: "Which model handles which job, and your spending limits."
        case .privacy: "What Omi can see, and what leaves this Mac."
        case .google: "Gmail and Calendar accounts."
        case .connectors: "Notion, Linear, Jira, GitHub and any other MCP server."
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
                row("Gentle reminders", "Omi mentions things you said you'd do, once, when relevant") {
                    Toggle("", isOn: Binding(get: { !model.quietMode }, set: { model.quietMode = !$0 })).toggleStyle(.switch)
                }
                row("Follow-up window", "Keep listening after an answer: \(Int(model.followUpSeconds)) s") { Slider(value: $model.followUpSeconds, in: 0...15, step: 1).frame(width: 200) }
                row("Open at login", nil) { Toggle("", isOn: $model.launchAtLogin).toggleStyle(.switch) }
            }
        case .voice:
            card {
                row("“Hey Omi”", "Wake phrase") { Toggle("", isOn: $model.heyOmi).toggleStyle(.switch) }
                row("Listening", "Smart: the mic (orange icon) is on only while you're at the Mac; off when locked, idle 5 min or in a call. The ⌥ key always works.") {
                    Picker("", selection: $model.listeningMode) { ForEach(["Smart", "Always", "Key only"], id: \.self) { Text($0) } }
                        .labelsHidden().frame(width: 130)
                }
                row("“Omi”", "Short wake word; may trigger by mistake more often") { Toggle("", isOn: $model.plainOmi).toggleStyle(.switch) }
                row("Wake sensitivity", "Higher catches more, but may trigger by mistake") { Slider(value: $model.sensitivity, in: 0...1).frame(width: 200) }
                row("Only my voice", "Others can't wake Omi or hear personal things") {
                    HStack(spacing: 10) {
                        Button("Teach again") { model.onAction("voiceid.reteach") }.buttonStyle(SoftButtonStyle())
                        Toggle("", isOn: $model.voiceID).toggleStyle(.switch)
                    }
                }
                row("Interrupt by talking", "Omi stops when you start speaking") { Toggle("", isOn: $model.bargeIn).toggleStyle(.switch) }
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
                row("Stop the current task", nil) { KeyCap("⌘ .") }
                row("Cancel / close", nil) { KeyCap("esc") }
            }
        case .proactive:
            card {
                row("Morning brief", "Calendar, reminders, important mail, unread WhatsApp and promises due, on your first minute at the Mac") {
                    HStack(spacing: 10) {
                        if model.briefEnabled { timePicker($model.briefMinutes) }
                        Toggle("", isOn: $model.briefEnabled).toggleStyle(.switch)
                    }
                }
                row("Nudges", "Meetings 5 minutes before (who, and what you last discussed), and promises you made (at most 2 a day; say “done” or “later”)") {
                    Toggle("", isOn: $model.nudgesEnabled).toggleStyle(.switch)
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
                .font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary).fixedSize(horizontal: false, vertical: true)
        case .providers:
            statusCard(model.providers, empty: "No providers yet. Add the ET gateway or any OpenAI/Gemini-compatible URL.")
            HStack { Spacer(); Button("Add provider") { model.extras.draft = ProviderDraft(); model.extras.testResult = nil; model.extras.addingProvider = true }.buttonStyle(InkButtonStyle()) }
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
            Text("Stays on this Mac: your voice, memory, timeline, clipboard and voice print. Sent to your AI provider: the text of a request, with names masked.")
                .font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary).fixedSize(horizontal: false, vertical: true)
            statusCard(model.permissions, empty: "")
        case .chrome:
            ChromeProfilesList(model: model.chrome)
            Text("Do it once in each profile you want Omi to use. No Web Store needed.")
                .font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary)
            examplesCard(["Summarize this page", "Switch to my Gmail tab", "Play lo-fi on YouTube", "Open my college mail in the iiitd profile"])
        case .memory: MemoryPage(x: model.extras)
        case .history: HistoryPage(x: model.extras)
        case .speed: SpeedPage(x: model.extras)
        case .routing: RoutingPage(x: model.extras)
        case .google:
            GooglePage(x: model.extras)
        case .connectors:
            ConnectorsPage(x: model.extras)
        case .whatsapp:
            statusCard(model.pageStatus["whatsapp"] ?? [], empty: "")
            examplesCard(["Any unread on WhatsApp?", "Read Maa's last messages", "Message Rahul: running 10 min late", "Call Papa on WhatsApp"])
            Text("Omi reads the WhatsApp app on your Mac and always asks before sending or calling.").font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary)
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
            Text("Risky commands always need your OK. Coding work runs where you can see it, in Terminal.").font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary)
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
            Text("Open source under the MIT licence. Voices: Phonon (Apache-2.0), Kokoro (Apache-2.0), Pocket TTS by Kyutai (CC-BY-4.0), Supertonic by Supertone (OpenRAIL-M). Speech: Qwen3-ASR (Apache-2.0).").font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary)
        default:
            statusCard(model.pageStatus[model.page.rawValue] ?? [], empty: "Nothing to set here yet.")
        }
    }

    private func examplesCard(_ items: [String], title: String = "Try saying") -> some View {
        card {
            Text(title).font(OmiType.label(13)).foregroundStyle(OmiColor.secondary).padding(.top, 12).padding(.bottom, 4)
            ForEach(items, id: \.self) { t in
                Text("“\(t)”").font(OmiType.body(14.5)).foregroundStyle(OmiColor.primary).padding(.vertical, 5)
            }
            Spacer().frame(height: 8)
        }
    }

    /// A grouped inset section (System Settings style). The last row's divider is clipped away.
    func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(.horizontal, 14)
            .padding(.bottom, -1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
            .background(OmiColor.groupFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(OmiColor.groupStroke, lineWidth: 0.5))
    }

    func row<C: View>(_ title: String, _ detail: String?, @ViewBuilder control: () -> C) -> some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13)).foregroundStyle(OmiColor.primary)
                if let detail {
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(OmiColor.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control()
        }
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) { Rectangle().fill(OmiColor.separator.opacity(0.7)).frame(height: 0.5) }
    }

    /// Header above a group.
    func groupHeader(_ title: String) -> some View {
        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(OmiColor.primary).padding(.top, 10).padding(.leading, 2)
    }

    @ViewBuilder private func statusCard(_ rows: [ConnectionRow], empty: String) -> some View {
        if rows.isEmpty {
            if !empty.isEmpty { card { Text(empty).font(OmiType.body()).foregroundStyle(OmiColor.secondary).padding(.vertical, 14) } }
        } else {
            card {
                ForEach(rows) { r in
                    HStack(spacing: 14) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.title).font(OmiType.body(15).weight(.medium)).foregroundStyle(OmiColor.primary)
                            Text(r.detail).font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary)
                        }
                        Spacer()
                        Badge(r.status, tone: r.ok ? .green : .gray)
                        if let l = r.latency { Text(l).font(OmiType.code).foregroundStyle(OmiColor.secondary).frame(width: 64, alignment: .trailing) }
                    }
                    .padding(.vertical, 10)
                    .overlay(alignment: .bottom) { Rectangle().fill(OmiColor.separator.opacity(0.7)).frame(height: 0.5) }
                }
            }
        }
    }
}
