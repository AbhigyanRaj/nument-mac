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
    public var googleAccounts: [ConnectionRow] = []
    public var feature = ""
    public var onForget: (Int64) -> Void = { _ in }
    public var onPin: (Int64, Bool) -> Void = { _, _ in }
    /// Memory page: promises and open loops with ids, fact edits, marking a loop done.
    public var loops: [MemoryLoopRow] = []
    public var onEditFact: (Int64, String) -> Void = { _, _ in }
    public var onCloseLoop: (Int64) -> Void = { _ in }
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

struct HistoryPage: View {
    @Bindable var x: SettingsExtras
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            SettingsCard {
                if x.history.isEmpty { Text("No tasks yet.").font(OmiType.body()).foregroundStyle(OmiColor.secondary).padding(.vertical, 14) }
                ForEach(x.history) { h in
                    Button { x.selectedHistory = h.id } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(h.title).font(OmiType.body(14)).foregroundStyle(OmiColor.primary).lineLimit(2).multilineTextAlignment(.leading)
                            HStack { Text("\(h.when) · \(h.duration)").font(OmiType.meta()).foregroundStyle(OmiColor.tertiary); Spacer(); Badge(h.status, tone: h.ok ? .green : .yellow) }
                        }
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(x.selectedHistory == h.id ? OmiColor.fill : .clear, in: RoundedRectangle(cornerRadius: 12))
                    }.buttonStyle(.plain)
                }
            }.frame(width: 300)
            if let h = x.history.first(where: { $0.id == x.selectedHistory }) {
                SettingsCard {
                    Text("“\(h.title)”").font(OmiType.title(22)).tracking(-0.4).padding(.top, 14)
                    Text([h.when, h.duration, h.cost].compactMap { $0 }.joined(separator: " · ")).font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary)
                    ForEach(Array(h.steps.enumerated()), id: \.offset) { i, s in
                        HStack(alignment: .top) { Text("\(i + 1)").font(OmiType.code).foregroundStyle(OmiColor.tertiary).frame(width: 18); Text(s).font(OmiType.body(14)) }.padding(.vertical, 3)
                    }.padding(.top, 8)
                    if let sent = h.sent {
                        Text("What was sent").font(OmiType.label(13)).foregroundStyle(OmiColor.secondary).padding(.top, 10)
                        Text(sent).font(OmiType.code).foregroundStyle(OmiColor.primary).textSelection(.enabled).padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading).background(OmiColor.fill, in: RoundedRectangle(cornerRadius: 10)).padding(.bottom, 14)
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
                Text("Where the time goes (median)").font(OmiType.label(13)).foregroundStyle(OmiColor.secondary).padding(.top, 12)
                if x.speed.isEmpty { Text("Use Omi for a bit and timings appear here.").font(OmiType.body()).foregroundStyle(OmiColor.secondary).padding(.vertical, 10) }
                ForEach(x.speed) { r in
                    HStack(spacing: 12) {
                        Text(r.stage).font(OmiType.body(13.5)).frame(width: 210, alignment: .leading)
                        GeometryReader { g in
                            Capsule().fill(r.p50 <= r.budget ? Color.accentColor : OmiColor.orange)
                                .frame(width: max(4, g.size.width * min(1, Double(r.p50) / Double(max(r.budget * 2, 1)))))
                        }.frame(height: 8)
                        Text("\(r.p50) ms").font(OmiType.meta()).monospacedDigit().foregroundStyle(OmiColor.secondary).frame(width: 70, alignment: .trailing)
                    }.padding(.vertical, 6)
                }
            }
            SettingsCard {
                HStack { Text("Today").font(OmiType.body()); Spacer(); Text(x.spendToday).font(OmiType.body().monospacedDigit()) }.padding(.vertical, 12)
            }
        }
    }
    func metric(_ v: String, _ k: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(v).font(Paper.title(24)).monospacedDigit().foregroundStyle(OmiColor.primary)
            Text(k).font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary)
        }
        .padding(16).frame(maxWidth: .infinity, alignment: .leading)
        .background(OmiColor.groupFill, in: RoundedRectangle(cornerRadius: 16)).overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(OmiColor.groupStroke, lineWidth: 0.5))
    }
}

struct SettingsCard<C: View>: View {
    @ViewBuilder var content: C
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, 14).padding(.vertical, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(OmiColor.groupFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(OmiColor.groupStroke, lineWidth: 1))
    }
}

/// Gmail + Calendar: your own Google OAuth client (one time), then connect accounts.
struct GooglePage: View {
    @Bindable var x: SettingsExtras
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsCard {
                VStack(alignment: .leading, spacing: 10) {
                    Text("1. Google client").font(OmiType.label(13)).foregroundStyle(OmiColor.secondary).padding(.top, 12)
                    if x.googleClientReady {
                        HStack { Badge("Saved", tone: .green); Text("Your OAuth client is stored in the Keychain.").font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary) }
                            .padding(.bottom, 12)
                    } else {
                        Text("In Google Cloud Console: create a project, enable the Gmail API and Google Calendar API, then create an OAuth client of type “Desktop app”. Paste its ID and secret here.")
                            .font(OmiType.body(13.5)).foregroundStyle(OmiColor.primary).fixedSize(horizontal: false, vertical: true)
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
                    Text("2. Accounts").font(OmiType.label(13)).foregroundStyle(OmiColor.secondary).padding(.top, 12)
                    if x.googleAccounts.isEmpty {
                        Text("No account connected yet. Omi uses the first one for Gmail and Calendar.").font(OmiType.body(13.5)).foregroundStyle(OmiColor.secondary)
                    }
                    ForEach(x.googleAccounts) { a in
                        HStack {
                            Text(a.title).font(OmiType.body(14.5)).foregroundStyle(OmiColor.primary)
                            Spacer()
                            Button("Disconnect") { x.onDisconnectGoogle(a.id) }.buttonStyle(SoftButtonStyle())
                        }
                    }
                    if !x.googleStatus.isEmpty { Text(x.googleStatus).font(OmiType.meta(13)).foregroundStyle(OmiColor.secondary) }
                    HStack {
                        Spacer()
                        Button("Connect Google account") { x.onConnectGoogle() }.buttonStyle(InkButtonStyle()).disabled(!x.googleClientReady)
                    }.padding(.bottom, 12)
                }
            }
        }
    }
}
