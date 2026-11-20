import SwiftUI

// Data rows the app fills in for the richer Settings pages (implementation.md Step 29.2).

public struct MemoryFactRow: Identifiable, Sendable, Equatable {
    public let id: Int64
    public var category: String, text: String, source: String, pinned: Bool, tentative: Bool
    public init(id: Int64, category: String, text: String, source: String, pinned: Bool = false, tentative: Bool = false) {
        self.id = id; self.category = category; self.text = text; self.source = source; self.pinned = pinned; self.tentative = tentative
    }
}

public struct HistoryRow: Identifiable, Sendable, Equatable {
    public let id: String
    public var title: String, when: String, duration: String, status: String, ok: Bool, cost: String?
    public var steps: [String]
    public var sent: String?
    public init(id: String, title: String, when: String, duration: String, status: String, ok: Bool, cost: String? = nil,
                steps: [String] = [], sent: String? = nil) {
        self.id = id; self.title = title; self.when = when; self.duration = duration; self.status = status; self.ok = ok
        self.cost = cost; self.steps = steps; self.sent = sent
    }
}

public struct SpeedRow: Identifiable, Sendable, Equatable {
    public var id: String { stage }
    public var stage: String, p50: Int, budget: Int
    public init(stage: String, p50: Int, budget: Int) { self.stage = stage; self.p50 = p50; self.budget = budget }
}

public struct ProviderDraft: Sendable, Equatable {
    public var preset = "Custom"
    public var name = ""
    public var baseURL = ""
    public var apiKey = ""
    public var style = "OpenAI-compatible"
    public init() {}
}

public struct RoutingRow: Identifiable, Sendable, Equatable {
    public var id: String { job }
    public var job: String, example: String, model: String
    public init(job: String, example: String, model: String) { self.job = job; self.example = example; self.model = model }
}

extension SettingsModel {
    // Stored via associated storage on the model (see SettingsModelExtras).
}

@MainActor @Observable
public final class SettingsExtras {
    public var facts: [MemoryFactRow] = []
    public var openLoops: [String] = []
    public var nicknames: [(String, String)] = []
    public var history: [HistoryRow] = []
    public var selectedHistory: String?
    public var speed: [SpeedRow] = []
    public var spendToday = "₹0"
    public var spendMonth = "₹0"
    public var ramIdle = "-"
    public var cacheHit = "-"
    public var routing: [RoutingRow] = []
    public var availableModels: [String] = []
    public var dailyCap = 50.0
    public var taskCap = 5.0
    public var draft = ProviderDraft()
    public var addingProvider = false
    public var testResult: String?
    public var testOK = false
    public var googleAccounts: [ConnectionRow] = []
    public var feature = ""
    public var onForget: (Int64) -> Void = { _ in }
    public var onPin: (Int64, Bool) -> Void = { _, _ in }
    public var onTestProvider: (ProviderDraft) -> Void = { _ in }
    public var onSaveProvider: (ProviderDraft) -> Void = { _ in }
    public var onRoutingChange: (RoutingRow) -> Void = { _ in }
    public var onConnectGoogle: () -> Void = {}
    public var googleClientReady = false
    public var googleClientID = ""
    public var googleClientSecret = ""
    public var googleStatus = ""
    public var onSaveGoogleClient: (String, String) -> Void = { _, _ in }
    public var onDisconnectGoogle: (String) -> Void = { _ in }
    // Connectors (MCP)
    public var connectorPresets: [ConnectorPresetRow] = []
    public var connectorServers: [ConnectorServerRow] = []
    public var connectorMessage = ""
    public var addingConnector = false
    public var connectorDraft = CustomConnectorDraft()
    /// Preset id + typed fields ("token", "clientID", "clientSecret").
    public var onConnectPreset: (String, [String: String]) -> Void = { _, _ in }
    public var onAddConnector: (CustomConnectorDraft) -> Void = { _ in }
    public var onRemoveConnector: (String) -> Void = { _ in }
    public var onReconnectConnector: (String) -> Void = { _ in }
    public init() {}
}

struct MemoryPage: View {
    @Bindable var x: SettingsExtras
    @State private var query = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            TextField("Search what Omi knows…", text: $query).textFieldStyle(.plain).font(OmiTheme.body(14.5))
                .padding(.horizontal, 14).frame(height: 38).background(OmiTheme.soft, in: Capsule())
            if !x.openLoops.isEmpty {
                SettingsCard {
                    Text("Open loops").font(OmiTheme.label(13)).foregroundStyle(OmiTheme.tx3).padding(.top, 12)
                    ForEach(x.openLoops, id: \.self) { l in
                        HStack { Image(systemName: "circle.dashed").foregroundStyle(OmiTheme.accent); Text(l).font(OmiTheme.body()) }.padding(.vertical, 6)
                    }
                }
            }
            let shown = x.facts.filter { query.isEmpty || $0.text.localizedCaseInsensitiveContains(query) }
            let groups = Dictionary(grouping: shown, by: \.category).sorted { $0.key < $1.key }
            if groups.isEmpty {
                SettingsCard { Text("Nothing yet. Omi learns as you talk, or say “remember that…”.").font(OmiTheme.body()).foregroundStyle(OmiTheme.tx3).padding(.vertical, 14) }
            }
            ForEach(groups, id: \.key) { cat, rows in
                SettingsCard {
                    Text(cat).font(OmiTheme.label(13)).foregroundStyle(OmiTheme.tx3).padding(.top, 12)
                    ForEach(rows) { f in
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.text).font(OmiTheme.body(14.5)).foregroundStyle(OmiTheme.tx)
                                Text(f.tentative ? "\(f.source) · not sure yet" : f.source).font(OmiTheme.meta()).foregroundStyle(OmiTheme.tx4)
                            }
                            Spacer()
                            Button { x.onPin(f.id, !f.pinned) } label: { Image(systemName: f.pinned ? "pin.fill" : "pin") }.buttonStyle(.plain)
                                .foregroundStyle(f.pinned ? OmiTheme.accent : OmiTheme.tx4).help(f.pinned ? "Unpin" : "Always keep in mind")
                            Button { x.onForget(f.id) } label: { Image(systemName: "trash") }.buttonStyle(.plain).foregroundStyle(OmiTheme.tx4).help("Forget")
                        }
                        .padding(.vertical, 8)
                        .overlay(alignment: .bottom) { Rectangle().fill(OmiTheme.line).frame(height: 1) }
                    }
                }
            }
            if !x.nicknames.isEmpty {
                SettingsCard {
                    Text("Nicknames").font(OmiTheme.label(13)).foregroundStyle(OmiTheme.tx3).padding(.top, 12)
                    ForEach(x.nicknames, id: \.0) { n in
                        HStack { Text("“\(n.0)”").font(OmiTheme.body()); Image(systemName: "arrow.right").foregroundStyle(OmiTheme.tx4); Text(n.1).font(OmiTheme.body()) }.padding(.vertical, 6)
                    }
                }
            }
        }
    }
}

struct HistoryPage: View {
    @Bindable var x: SettingsExtras
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            SettingsCard {
                if x.history.isEmpty { Text("No tasks yet.").font(OmiTheme.body()).foregroundStyle(OmiTheme.tx3).padding(.vertical, 14) }
                ForEach(x.history) { h in
                    Button { x.selectedHistory = h.id } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(h.title).font(OmiTheme.body(14)).foregroundStyle(OmiTheme.tx).lineLimit(2).multilineTextAlignment(.leading)
                            HStack { Text("\(h.when) · \(h.duration)").font(OmiTheme.meta()).foregroundStyle(OmiTheme.tx4); Spacer(); Badge(h.status, tone: h.ok ? .green : .yellow) }
                        }
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(x.selectedHistory == h.id ? OmiTheme.soft : .clear, in: RoundedRectangle(cornerRadius: 12))
                    }.buttonStyle(.plain)
                }
            }.frame(width: 300)
            if let h = x.history.first(where: { $0.id == x.selectedHistory }) {
                SettingsCard {
                    Text("“\(h.title)”").font(OmiTheme.title(22)).tracking(-0.4).padding(.top, 14)
                    Text([h.when, h.duration, h.cost].compactMap { $0 }.joined(separator: " · ")).font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3)
                    ForEach(Array(h.steps.enumerated()), id: \.offset) { i, s in
                        HStack(alignment: .top) { Text("\(i + 1)").font(OmiTheme.code).foregroundStyle(OmiTheme.tx4).frame(width: 18); Text(s).font(OmiTheme.body(14)) }.padding(.vertical, 3)
                    }.padding(.top, 8)
                    if let sent = h.sent {
                        Text("What was sent").font(OmiTheme.label(13)).foregroundStyle(OmiTheme.tx3).padding(.top, 10)
                        Text(sent).font(OmiTheme.code).foregroundStyle(OmiTheme.tx2).textSelection(.enabled).padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading).background(OmiTheme.soft, in: RoundedRectangle(cornerRadius: 10)).padding(.bottom, 14)
                    }
                }
            }
        }
    }
}

struct SpeedPage: View {
    @Bindable var x: SettingsExtras
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                metric(x.speed.first { $0.stage == "speech end → first audio" }.map { "\($0.p50) ms" } ?? "-", "Typical response")
                metric(x.ramIdle, "Memory while idle")
                metric(x.cacheHit, "Prompt cache hits")
                metric(x.spendMonth, "Spent this month")
            }
            SettingsCard {
                Text("Where the time goes (median)").font(OmiTheme.label(13)).foregroundStyle(OmiTheme.tx3).padding(.top, 12)
                if x.speed.isEmpty { Text("Use Omi for a bit and timings appear here.").font(OmiTheme.body()).foregroundStyle(OmiTheme.tx3).padding(.vertical, 10) }
                ForEach(x.speed) { r in
                    HStack(spacing: 12) {
                        Text(r.stage).font(OmiTheme.body(13.5)).frame(width: 210, alignment: .leading)
                        GeometryReader { g in
                            Capsule().fill(r.p50 <= r.budget ? OmiTheme.accent : OmiTheme.orange)
                                .frame(width: max(4, g.size.width * min(1, Double(r.p50) / Double(max(r.budget * 2, 1)))))
                        }.frame(height: 8)
                        Text("\(r.p50) ms").font(OmiTheme.meta()).monospacedDigit().foregroundStyle(OmiTheme.tx3).frame(width: 70, alignment: .trailing)
                    }.padding(.vertical, 6)
                }
            }
            SettingsCard {
                HStack { Text("Today").font(OmiTheme.body()); Spacer(); Text(x.spendToday).font(OmiTheme.body().monospacedDigit()) }.padding(.vertical, 12)
            }
        }
    }
    func metric(_ v: String, _ k: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(v).font(.custom(OmiTheme.figtree, size: 26).weight(.semibold)).monospacedDigit().foregroundStyle(OmiTheme.tx)
            Text(k).font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(OmiTheme.card, in: RoundedRectangle(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(OmiTheme.line))
    }
}

struct AddProviderSheet: View {
    @Bindable var x: SettingsExtras
    let presets = ["OpenAI", "Gemini", "Claude", "OpenRouter", "Groq", "Ollama", "Custom"]
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add a provider").font(OmiTheme.title(26)).tracking(-0.5)
            Text("Pick one, or connect anything that speaks the OpenAI or Gemini API.").font(OmiTheme.body(14)).foregroundStyle(OmiTheme.tx3)
            HStack(spacing: 6) {
                ForEach(presets, id: \.self) { p in
                    Button(p) { x.draft.preset = p; if x.draft.name.isEmpty || presets.contains(x.draft.name) { x.draft.name = p } }
                        .buttonStyle(.plain).font(OmiTheme.body(13)).padding(.horizontal, 12).frame(height: 30)
                        .background(x.draft.preset == p ? OmiTheme.accentSoft : OmiTheme.card, in: Capsule())
                        .overlay(Capsule().strokeBorder(x.draft.preset == p ? OmiTheme.accentLine : OmiTheme.line2))
                        .foregroundStyle(x.draft.preset == p ? OmiTheme.accent : OmiTheme.tx2)
                }
            }
            field("Name", $x.draft.name, "My provider")
            if ["Custom", "OpenRouter", "Ollama"].contains(x.draft.preset) { field("Base URL", $x.draft.baseURL, "https://…/v1") }
            if x.draft.preset != "Ollama" { secure("API key", $x.draft.apiKey) }
            if x.draft.preset == "Custom" {
                Picker("API style", selection: $x.draft.style) { Text("OpenAI-compatible").tag("OpenAI-compatible"); Text("Gemini").tag("Gemini") }.pickerStyle(.segmented)
            }
            if let r = x.testResult {
                HStack { Image(systemName: x.testOK ? "checkmark.circle.fill" : "xmark.circle.fill"); Text(r) }
                    .font(OmiTheme.body(13.5)).foregroundStyle(x.testOK ? OmiTheme.success : OmiTheme.danger)
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(x.testOK ? OmiTheme.successSoft : OmiTheme.dangerSoft, in: RoundedRectangle(cornerRadius: 12))
            }
            HStack {
                Spacer()
                Button("Cancel") { x.addingProvider = false; x.testResult = nil }.buttonStyle(SoftButtonStyle())
                Button("Test") { x.onTestProvider(x.draft) }.buttonStyle(SoftButtonStyle())
                Button("Add provider") { x.onSaveProvider(x.draft); x.addingProvider = false }.buttonStyle(InkButtonStyle()).disabled(!x.testOK).opacity(x.testOK ? 1 : 0.4)
            }
        }
        .padding(28).frame(width: 540).tint(OmiTheme.accent)
    }
    func field(_ label: String, _ b: Binding<String>, _ placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(OmiTheme.label(13.5))
            TextField(placeholder, text: b).textFieldStyle(.plain).font(OmiTheme.body(14)).padding(.horizontal, 14).frame(height: 38).background(OmiTheme.soft, in: Capsule())
        }
    }
    func secure(_ label: String, _ b: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(OmiTheme.label(13.5))
            SecureField("Paste your key", text: b).textFieldStyle(.plain).font(OmiTheme.body(14)).padding(.horizontal, 14).frame(height: 38).background(OmiTheme.soft, in: Capsule())
            Text("Stored in your Mac's Keychain. Never leaves this Mac except to that provider.").font(OmiTheme.meta()).foregroundStyle(OmiTheme.tx4)
        }
    }
}

struct RoutingPage: View {
    @Bindable var x: SettingsExtras
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsCard {
                ForEach($x.routing) { $r in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(r.job).font(OmiTheme.body(14.5).weight(.medium))
                            Text(r.example).font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3)
                        }
                        Spacer()
                        Picker("", selection: $r.model) { ForEach(Array(Set(x.availableModels + [r.model])).sorted(), id: \.self) { Text($0) } }
                            .frame(width: 220).onChange(of: r.model) { x.onRoutingChange(r) }
                    }
                    .padding(.vertical, 10)
                    .overlay(alignment: .bottom) { Rectangle().fill(OmiTheme.line).frame(height: 1) }
                }
            }
            SettingsCard {
                HStack { VStack(alignment: .leading) { Text("Daily spending limit").font(OmiTheme.body(14.5)); Text("Bigger tasks pause and ask once this is reached").font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3) }
                    Spacer(); Stepper("₹\(Int(x.dailyCap))", value: $x.dailyCap, in: 0...2_000, step: 10) }.padding(.vertical, 10)
                HStack { VStack(alignment: .leading) { Text("Per-task limit").font(OmiTheme.body(14.5)); Text("Stops a task that would cost more").font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3) }
                    Spacer(); Stepper("₹\(Int(x.taskCap))", value: $x.taskCap, in: 1...200, step: 1) }.padding(.vertical, 10)
            }
        }
    }
}

struct SettingsCard<C: View>: View {
    @ViewBuilder var content: C
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, 20).padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(OmiTheme.card, in: RoundedRectangle(cornerRadius: OmiTheme.cardRadius))
            .overlay(RoundedRectangle(cornerRadius: OmiTheme.cardRadius).strokeBorder(OmiTheme.line))
    }
}

/// Gmail + Calendar: your own Google OAuth client (one time), then connect accounts.
struct GooglePage: View {
    @Bindable var x: SettingsExtras
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("1. Google client").font(OmiTheme.label(13)).foregroundStyle(OmiTheme.tx3).padding(.top, 12)
                    if x.googleClientReady {
                        HStack { Badge("Saved", tone: .green); Text("Your OAuth client is stored in the Keychain.").font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3) }
                            .padding(.bottom, 12)
                    } else {
                        Text("In Google Cloud Console: create a project, enable the Gmail API and Google Calendar API, then create an OAuth client of type “Desktop app”. Paste its ID and secret here.")
                            .font(OmiTheme.body(13.5)).foregroundStyle(OmiTheme.tx2).fixedSize(horizontal: false, vertical: true)
                        TextField("Client ID", text: $x.googleClientID).textFieldStyle(.roundedBorder)
                        SecureField("Client secret", text: $x.googleClientSecret).textFieldStyle(.roundedBorder)
                        HStack {
                            Spacer()
                            Button("Save") { x.onSaveGoogleClient(x.googleClientID, x.googleClientSecret) }
                                .buttonStyle(InkButtonStyle())
                                .disabled(x.googleClientID.isEmpty || x.googleClientSecret.isEmpty)
                        }.padding(.bottom, 12)
                    }
                }
            }
            SettingsCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text("2. Accounts").font(OmiTheme.label(13)).foregroundStyle(OmiTheme.tx3).padding(.top, 12)
                    if x.googleAccounts.isEmpty {
                        Text("No account connected yet. Omi uses the first one for Gmail and Calendar.").font(OmiTheme.body(13.5)).foregroundStyle(OmiTheme.tx3)
                    }
                    ForEach(x.googleAccounts) { a in
                        HStack {
                            Text(a.title).font(OmiTheme.body(14.5)).foregroundStyle(OmiTheme.tx)
                            Spacer()
                            Button("Disconnect") { x.onDisconnectGoogle(a.id) }.buttonStyle(SoftButtonStyle())
                        }
                    }
                    if !x.googleStatus.isEmpty { Text(x.googleStatus).font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3) }
                    HStack {
                        Spacer()
                        Button("Connect Google account") { x.onConnectGoogle() }.buttonStyle(InkButtonStyle()).disabled(!x.googleClientReady)
                    }.padding(.bottom, 12)
                }
            }
        }
    }
}
