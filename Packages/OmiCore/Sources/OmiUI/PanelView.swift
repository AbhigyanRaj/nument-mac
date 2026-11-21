import Observation
import SwiftUI

// MARK: - Model

public struct StepItem: Identifiable, Sendable, Equatable {
    public enum Status: Sendable, Equatable { case done, running, pending, warning, failed }
    public let id: String
    public var text: String
    public var status: Status
    public var ms: String?
    public init(id: String = UUID().uuidString, _ text: String, _ status: Status, ms: String? = nil) {
        self.id = id; self.text = text; self.status = status; self.ms = ms
    }
}

public struct ConfirmInfo: Sendable, Equatable {
    public var badge: String              // "Send email · needs OK"
    public var question: String           // "Send this reply to Rahul?"
    public var fields: [(String, String)] // [("To", "Rahul Mehta"), ("Subject", "Re: Q4 invoices")]
    public var bodyText: String
    public var attachment: String?
    public var primary: String            // "Send"
    public var critical: Bool
    public init(badge: String, question: String, fields: [(String, String)] = [], bodyText: String,
                attachment: String? = nil, primary: String = "Send", critical: Bool = false) {
        self.badge = badge; self.question = question; self.fields = fields; self.bodyText = bodyText
        self.attachment = attachment; self.primary = primary; self.critical = critical
    }
    public static func == (a: ConfirmInfo, b: ConfirmInfo) -> Bool {
        a.badge == b.badge && a.question == b.question && a.bodyText == b.bodyText && a.primary == b.primary
            && a.fields.map { $0.0 + $0.1 } == b.fields.map { $0.0 + $0.1 } && a.attachment == b.attachment
    }
}

public struct ChoiceOption: Identifiable, Sendable, Equatable {
    public let id: String
    public var title: String
    public var detail: String
    public init(id: String = UUID().uuidString, _ title: String, detail: String) { self.id = id; self.title = title; self.detail = detail }
}

public struct RecentItem: Identifiable, Sendable, Equatable {
    public let id: String
    public var glyph: String, text: String, time: String
    public init(id: String = UUID().uuidString, glyph: String, text: String, time: String) {
        self.id = id; self.glyph = glyph; self.text = text; self.time = time
    }
}

/// A proactive card (morning brief, nudge, reminder, watcher, weekly memory review).
public struct CardInfo: Sendable, Equatable {
    public struct Action: Identifiable, Sendable, Equatable {
        public let id: String
        public var label: String
        public var primary: Bool
        public init(id: String, label: String, primary: Bool = false) { self.id = id; self.label = label; self.primary = primary }
    }
    public struct Row: Identifiable, Sendable, Equatable {
        public let id: String
        public var glyph: String, text: String
        public var detail: String?
        public var actions: [Action]
        public init(id: String, glyph: String, text: String, detail: String? = nil, actions: [Action] = []) {
            self.id = id; self.glyph = glyph; self.text = text; self.detail = detail; self.actions = actions
        }
    }
    public var id: String
    public var badge: String
    public var title: String
    public var rows: [Row]
    public var actions: [Action]
    public init(id: String, badge: String, title: String, rows: [Row] = [], actions: [Action] = []) {
        self.id = id; self.badge = badge; self.title = title; self.rows = rows; self.actions = actions
    }
}

public enum PanelState: Sendable, Equatable {
    case idle(greeting: String, recent: [RecentItem], suggestions: [String], openLoops: [String])
    case listening(final: String, interim: String)
    case thinking(said: String)
    case answer(said: String, reply: String, details: String?)
    case working(said: String, steps: [StepItem], footer: String)
    case confirm(ConfirmInfo)
    case done(summary: String, steps: [StepItem], undoLabel: String?, cost: String?)
    case problem(title: String, detail: String, options: [String])
    case choice(question: String, options: [ChoiceOption])
    case unsupported(message: String, alternative: String?)
    case permission(title: String, why: String)
    case offline(abilities: [String])
    case card(CardInfo)
}

@MainActor @Observable
public final class PanelModel {
    public var state: PanelState
    public var level: Double = 0
    /// Omi answered and is listening for a follow-up (no wake word needed).
    public var followUp = false
    /// Omi is talking: the footer shows how to interrupt.
    public var speaking = false
    public var typed: String = ""
    public var quietMode = false

    // Actions wired by the app coordinator.
    public var onPrimary: () -> Void = {}
    public var onCancel: () -> Void = {}
    public var onEdit: () -> Void = {}
    public var onUndo: () -> Void = {}
    public var onOption: (Int) -> Void = { _ in }
    public var onSubmitText: (String) -> Void = { _ in }
    public var onSuggestion: (String) -> Void = { _ in }
    public var onOpenSettings: () -> Void = {}
    /// A proactive card button: action id, and the row id for per-row buttons (Keep / Forget).
    public var onCardAction: (_ action: String, _ row: String?) -> Void = { _, _ in }

    public init(state: PanelState = .idle(greeting: "Hi.", recent: [], suggestions: [], openLoops: [])) { self.state = state }
}

// MARK: - Panel view

public struct PanelView: View {
    @Bindable var model: PanelModel
    @FocusState private var typing: Bool
    public init(model: PanelModel) { self.model = model }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                header
                headline
            }
            .background(alignment: .top) {
                Glow(mode: glowMode, level: model.level)
                    .frame(height: 230).padding(.horizontal, -60).offset(y: -70)
            }
            .clipped()
            bodySection
            footer
        }
        .frame(width: OmiTheme.panelWidth)
        .background(OmiTheme.bg)
        .clipShape(RoundedRectangle(cornerRadius: OmiTheme.panelRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: OmiTheme.panelRadius, style: .continuous).strokeBorder(OmiTheme.line2.opacity(0.6), lineWidth: 0.5))
        // No SwiftUI shadow: the window draws a native shadow that follows the rounded shape (no clipped edges).
        .animation(OmiTheme.morphAnimation, value: model.state)
    }

    private var glowMode: Glow.Mode {
        switch model.state {
        case .listening: .live
        case .done: .cool
        case .problem, .unsupported, .permission, .offline: .warm
        default: .calm
        }
    }

    // MARK: header

    private var header: some View {
        HStack(spacing: 8) {
            OmiMark(height: 12)
            Text("omi").font(.custom(OmiTheme.figtree, size: 17).weight(.bold)).tracking(-0.6).foregroundStyle(OmiTheme.tx)
            Spacer()
            chip
        }
        .padding(.horizontal, 18).padding(.top, 16)
    }

    @ViewBuilder private var chip: some View {
        switch model.state {
        case .listening:
            HStack(spacing: 6) { LevelBars(level: model.level); Text("Listening").font(OmiTheme.label(12.5)) }
                .foregroundStyle(OmiTheme.tx2).padding(.horizontal, 11).frame(height: 26)
                .background(OmiTheme.card.opacity(0.75), in: Capsule())
        case .thinking: Badge("Thinking…", tone: .gray)
        case .working: Badge("Working", tone: .indigo)
        case .confirm(let c): Badge(c.badge, tone: c.critical ? .red : .orange)
        case .done: Badge("Done", tone: .green)
        case .problem: Badge("Didn't work", tone: .yellow)
        case .choice: Badge("Needs a choice", tone: .yellow)
        case .unsupported: Badge("Not yet", tone: .gray)
        case .permission: Badge("Permission needed", tone: .yellow)
        case .offline: Badge("Offline", tone: .gray)
        case .card(let c): Badge(c.badge, tone: .indigo)
        case .idle, .answer:
            HStack(spacing: 6) { Circle().fill(OmiTheme.success).frame(width: 7, height: 7); Text(model.quietMode ? "Quiet" : "Ready") }
                .font(OmiTheme.label(12.5)).foregroundStyle(OmiTheme.tx2)
                .padding(.horizontal, 11).frame(height: 26).background(OmiTheme.card.opacity(0.75), in: Capsule())
        }
    }

    // MARK: headline (serif)

    @ViewBuilder private var headline: some View {
        switch model.state {
        case .idle(let greeting, _, _, _):
            VStack(alignment: .leading, spacing: 10) {
                serif(Text(greeting))
                HStack(spacing: 6) {
                    Text("Say “Hey Omi”, tap").foregroundStyle(OmiTheme.tx3)
                    KeyCap("⌥")
                    Text("or type").foregroundStyle(OmiTheme.tx3)
                }.font(OmiTheme.body(14))
                TextField("Ask or tell Omi to do something…", text: $model.typed)
                    .textFieldStyle(.plain).font(OmiTheme.body(15)).focused($typing)
                    .padding(.horizontal, 16).frame(height: 44)
                    .background(OmiTheme.card, in: Capsule())
                    .overlay(Capsule().strokeBorder(typing ? OmiTheme.accent : OmiTheme.line2, lineWidth: typing ? 1.5 : 1))
                    .onSubmit { let t = model.typed; model.typed = ""; model.onSubmitText(t) }
            }
            .padding(.horizontal, 22).padding(.top, 16).padding(.bottom, 18)
        case .listening(let final, let interim):
            serif(Text(final) + Text(interim.isEmpty ? "" : " " + interim).foregroundColor(OmiTheme.tx4))
                .padding(.horizontal, 22).padding(.vertical, 18)
        case .thinking(let said), .working(let said, _, _):
            serif(Text(said)).padding(.horizontal, 22).padding(.vertical, 18)
        case .answer(_, let reply, _):
            serif(Text(reply)).padding(.horizontal, 22).padding(.vertical, 18)
        case .confirm(let c): serif(Text(c.question)).padding(.horizontal, 22).padding(.vertical, 18)
        case .done(let summary, _, _, _): serif(Text(summary)).padding(.horizontal, 22).padding(.vertical, 18)
        case .problem(let title, _, _): serif(Text(title)).padding(.horizontal, 22).padding(.vertical, 18)
        case .choice(let q, _): serif(Text(q)).padding(.horizontal, 22).padding(.vertical, 18)
        case .unsupported(let m, _): serif(Text(m)).padding(.horizontal, 22).padding(.vertical, 18)
        case .permission(let t, _): serif(Text(t)).padding(.horizontal, 22).padding(.vertical, 18)
        case .offline: serif(Text("You're offline.")).padding(.horizontal, 22).padding(.vertical, 18)
        case .card(let c): serif(Text(c.title)).padding(.horizontal, 22).padding(.vertical, 18)
        }
    }

    private func serif(_ t: Text) -> some View {
        t.font(OmiTheme.spoken(26)).tracking(-0.5).lineSpacing(2).foregroundStyle(OmiTheme.tx)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: body

    @ViewBuilder private var bodySection: some View {
        switch model.state {
        case .idle(_, let recent, let suggestions, let loops):
            if !recent.isEmpty || !suggestions.isEmpty || !loops.isEmpty {
                card {
                    if !loops.isEmpty { section("Open loops"); ForEach(loops, id: \.self) { row(glyph: "◷", $0, trailing: nil) } }
                    if !recent.isEmpty { section("Recent"); ForEach(recent) { row(glyph: $0.glyph, $0.text, trailing: $0.time) } }
                    if !suggestions.isEmpty {
                        section("Try")
                        FlowChips(items: suggestions, action: model.onSuggestion).padding(.horizontal, 10).padding(.bottom, 10)
                    }
                }
            }
        case .working(_, let steps, _), .done(_, let steps, _, _):
            if !steps.isEmpty { card { ForEach(steps) { StepRow(step: $0) } } }
        case .answer(_, _, let details):
            if let details, !details.isEmpty {
                card { Text(details).font(OmiTheme.body(14)).foregroundStyle(OmiTheme.tx2).padding(14).textSelection(.enabled) }
            }
        case .confirm(let c):
            card {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(c.fields.enumerated()), id: \.offset) { _, f in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(f.0).font(OmiTheme.label(13)).foregroundStyle(OmiTheme.tx3).frame(width: 58, alignment: .leading)
                            Text(f.1).font(OmiTheme.body(13.5)).foregroundStyle(OmiTheme.tx2)
                        }
                    }
                    if !c.fields.isEmpty { Divider().overlay(OmiTheme.line).padding(.vertical, 4) }
                    Text(c.bodyText).font(OmiTheme.body(14)).foregroundStyle(OmiTheme.tx2).textSelection(.enabled)
                    if let a = c.attachment {
                        Label(a, systemImage: "doc.fill").font(OmiTheme.meta()).foregroundStyle(OmiTheme.tx3)
                            .padding(.horizontal, 10).padding(.vertical, 6).background(OmiTheme.soft, in: RoundedRectangle(cornerRadius: 10))
                    }
                }.padding(16)
            }
        case .problem(_, let detail, _):
            if !detail.isEmpty { card { Text(detail).font(OmiTheme.body(14)).foregroundStyle(OmiTheme.tx3).padding(14) } }
        case .choice(_, let options):
            card {
                ForEach(Array(options.enumerated()), id: \.element.id) { i, o in
                    Button { model.onOption(i) } label: {
                        HStack(spacing: 12) {
                            Text(String(o.title.prefix(1))).font(OmiTheme.label(14)).frame(width: 30, height: 30)
                                .background(OmiTheme.accentSoft, in: Circle()).foregroundStyle(OmiTheme.accent)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(o.title).font(OmiTheme.body(14.5)).foregroundStyle(OmiTheme.tx)
                                Text(o.detail).font(OmiTheme.meta()).foregroundStyle(OmiTheme.tx4)
                            }
                            Spacer()
                            KeyCap("\(i + 1)")
                        }.padding(.horizontal, 12).padding(.vertical, 8).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        case .unsupported(_, let alt):
            if let alt { card { Text(alt).font(OmiTheme.body(14)).foregroundStyle(OmiTheme.tx2).padding(14) } }
        case .permission(_, let why):
            card { Text(why).font(OmiTheme.body(14)).foregroundStyle(OmiTheme.tx3).padding(14) }
        case .offline(let abilities):
            card {
                section("I can still do")
                ForEach(abilities, id: \.self) { row(glyph: "✓", $0, trailing: nil) }
            }
        case .card(let c):
            if !c.rows.isEmpty {
                card {
                    ForEach(c.rows) { r in
                        HStack(alignment: .center, spacing: 12) {
                            Text(r.glyph).font(.system(size: 13)).frame(width: 28, height: 28)
                                .background(OmiTheme.soft, in: RoundedRectangle(cornerRadius: 9))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(r.text).font(OmiTheme.body(14)).foregroundStyle(OmiTheme.tx2).lineLimit(2)
                                if let d = r.detail { Text(d).font(OmiTheme.meta()).foregroundStyle(OmiTheme.tx4).lineLimit(1) }
                            }
                            Spacer(minLength: 6)
                            ForEach(r.actions) { a in
                                Button(a.label) { model.onCardAction(a.id, r.id) }.buttonStyle(SoftButtonStyle())
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 5)
                    }
                }
            }
        case .listening, .thinking:
            EmptyView()
        }
    }

    private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 0) { content() }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(OmiTheme.card)
            .overlay(alignment: .top) { Rectangle().fill(OmiTheme.line).frame(height: 1) }
    }
    private func section(_ t: String) -> some View {
        Text(t).font(OmiTheme.label(12.5)).foregroundStyle(OmiTheme.tx4).padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 2)
    }
    private func row(glyph: String, _ text: String, trailing: String?) -> some View {
        HStack(spacing: 12) {
            Text(glyph).font(.system(size: 13)).frame(width: 28, height: 28).background(OmiTheme.soft, in: RoundedRectangle(cornerRadius: 9))
            Text(text).font(OmiTheme.body(14)).foregroundStyle(OmiTheme.tx2).lineLimit(1)
            Spacer()
            if let trailing { Text(trailing).font(OmiTheme.meta()).foregroundStyle(OmiTheme.tx4) }
        }.padding(.horizontal, 12).padding(.vertical, 5)
    }

    // MARK: footer

    @ViewBuilder private var footer: some View {
        let followUpBar: AnyView? = {
            if model.speaking, !model.followUp {
                return AnyView(HStack(spacing: 6) {
                    Image(systemName: "waveform").font(.system(size: 11, weight: .semibold)).foregroundStyle(OmiTheme.accent)
                    hint("Talking"); Spacer(); hint("say \u{201C}stop\u{201D} or tap"); KeyCap("⌥")
                })
            }
            guard model.followUp else { return nil }
            switch model.state {
            case .answer, .done, .unsupported, .problem:
                return AnyView(HStack(spacing: 8) {
                    Circle().fill(OmiTheme.accent).frame(width: 7, height: 7)
                        .scaleEffect(1 + min(model.level, 1) * 0.8).animation(.easeOut(duration: 0.12), value: model.level)
                    hint("Listening, just keep talking"); Spacer(); KeyCap("esc"); hint("done")
                })
            default: return nil
            }
        }()
        let stateBar: AnyView? = switch model.state {
        case .idle:
            AnyView(HStack { hint("Listening for “Hey Omi”"); Spacer(); Button("Settings", action: model.onOpenSettings).buttonStyle(SoftButtonStyle()) })
        case .listening:
            AnyView(HStack(spacing: 6) { KeyCap("esc"); hint("cancel"); Spacer(); hint("tap"); KeyCap("⌥"); hint("to close") })
        case .working(_, _, let footer):
            AnyView(HStack(spacing: 6) { KeyCap("⌘"); KeyCap("."); hint("stop"); Spacer(); hint(footer) })
        case .confirm(let c):
            AnyView(HStack(spacing: 8) {
                Button("Edit", action: model.onEdit).buttonStyle(SoftButtonStyle())
                Button("Cancel", action: model.onCancel).buttonStyle(SoftButtonStyle())
                Spacer()
                if !c.critical { hint("or say “yes”") }
                Button { model.onPrimary() } label: { HStack(spacing: 6) { Text(c.primary); Text("⏎").opacity(0.6) } }
                    .buttonStyle(InkButtonStyle()).keyboardShortcut(.defaultAction)
            })
        case .done(_, _, let undo, let cost):
            AnyView(HStack(spacing: 8) {
                if let undo { Button(undo, action: model.onUndo).buttonStyle(SoftButtonStyle()) }
                Spacer()
                if let cost { hint(cost) }
            })
        case .problem(_, _, let options):
            AnyView(HStack(spacing: 8) {
                ForEach(Array(options.enumerated()), id: \.offset) { i, o in
                    if i == 0 { Button(o) { model.onOption(i) }.buttonStyle(InkButtonStyle()) }
                    else { Button(o) { model.onOption(i) }.buttonStyle(SoftButtonStyle()) }
                }
                Spacer()
            })
        case .permission:
            AnyView(HStack { Spacer(); Button("Open Settings", action: model.onPrimary).buttonStyle(InkButtonStyle()) })
        case .card(let c):
            AnyView(HStack(spacing: 8) {
                KeyCap("esc"); hint("close")
                Spacer()
                ForEach(c.actions.filter { !$0.primary }) { a in
                    Button(a.label) { model.onCardAction(a.id, nil) }.buttonStyle(SoftButtonStyle())
                }
                ForEach(c.actions.filter(\.primary)) { a in
                    Button(a.label) { model.onCardAction(a.id, nil) }.buttonStyle(InkButtonStyle()).keyboardShortcut(.defaultAction)
                }
            })
        default: nil
        }
        if let bar = followUpBar ?? stateBar {
            bar.padding(.horizontal, 16).padding(.vertical, 12)
                .background(OmiTheme.card)
                .overlay(alignment: .top) { Rectangle().fill(OmiTheme.line).frame(height: 1) }
        }
    }

    private func hint(_ t: String) -> some View { Text(t).font(OmiTheme.meta()).foregroundStyle(OmiTheme.tx4) }
}

// MARK: - Pieces

struct StepRow: View {
    let step: StepItem
    var body: some View {
        HStack(spacing: 12) {
            icon
            Text(step.text).font(OmiTheme.body(14.5)).foregroundStyle(step.status == .pending ? OmiTheme.tx4 : OmiTheme.tx2)
            Spacer()
            if let ms = step.ms { Text(ms).font(OmiTheme.meta()).monospacedDigit().foregroundStyle(OmiTheme.tx4) }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
    @ViewBuilder var icon: some View {
        switch step.status {
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(OmiTheme.accent).font(.system(size: 18))
        case .running: ProgressView().controlSize(.small).frame(width: 18, height: 18)
        case .pending: Circle().strokeBorder(OmiTheme.line2, style: StrokeStyle(lineWidth: 1.5, dash: [2, 2])).frame(width: 18, height: 18)
        case .warning: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color(hex: 0xFBBF24)).font(.system(size: 18))
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(OmiTheme.danger).font(.system(size: 18))
        }
    }
}

struct LevelBars: View {
    let level: Double
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<6, id: \.self) { i in
                let base: [Double] = [0.35, 0.7, 1, 0.6, 0.85, 0.3]
                Capsule().fill(OmiTheme.orange).frame(width: 2.5, height: max(3, 12 * base[i] * (0.3 + 0.7 * level)))
            }
        }.frame(height: 12)
    }
}

struct FlowChips: View {
    let items: [String]
    let action: (String) -> Void
    var body: some View {
        // Simple wrap: two rows max for v1.
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) { ForEach(items.prefix(2), id: \.self, content: chip) }
            if items.count > 2 { HStack(spacing: 6) { ForEach(items.dropFirst(2).prefix(2), id: \.self, content: chip) } }
        }
    }
    private func chip(_ s: String) -> some View {
        Button(s) { action(s) }.buttonStyle(.plain)
            .font(OmiTheme.body(13)).foregroundStyle(OmiTheme.tx2)
            .padding(.horizontal, 12).frame(height: 30)
            .background(OmiTheme.card, in: Capsule()).overlay(Capsule().strokeBorder(OmiTheme.line2))
    }
}
