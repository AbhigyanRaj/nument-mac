import AppKit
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

/// The Omi panel: one Liquid Glass sheet that drops from the menu-bar icon. Content morphs between states.
public struct PanelView: View {
    @Bindable var model: PanelModel
    @FocusState private var typing: Bool
    @State private var copied = false
    public init(model: PanelModel) { self.model = model }

    public static let width: CGFloat = 400
    static let radius: CGFloat = 26
    static let side: CGFloat = 20

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            content
                .padding(.horizontal, Self.side)
                .padding(.top, 10)
                .padding(.bottom, hasFooter ? 14 : 20)
                .transition(.opacity)
                .id(stateKind)
            footer
        }
        .frame(width: Self.width, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
        .omiGlass(in: RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
        .animation(OmiMotion.morph, value: stateKind)
        .animation(OmiMotion.quick, value: model.followUp)
        .animation(OmiMotion.quick, value: model.speaking)
    }

    /// Coarse state identity: content cross-fades when this changes, and morphs smoothly otherwise.
    private var stateKind: String {
        switch model.state {
        case .idle: "idle"
        case .listening: "listening"
        case .thinking: "thinking"
        case .answer: "answer"
        case .working: "working"
        case .confirm: "confirm"
        case .done: "done"
        case .problem: "problem"
        case .choice: "choice"
        case .unsupported: "unsupported"
        case .permission: "permission"
        case .offline: "offline"
        case .card(let c): "card-" + c.id
        }
    }

    // MARK: header

    private var orbMode: VoiceOrb.Mode {
        if model.followUp { return .listening }
        switch model.state {
        case .listening: return .listening
        case .thinking, .working: return .thinking
        case .answer: return model.speaking ? .speaking : .idle
        case .done: return model.speaking ? .speaking : .success
        case .problem, .permission, .offline, .unsupported: return .alert
        default: return model.speaking ? .speaking : .idle
        }
    }

    private var status: String {
        if model.speaking { return "Speaking" }
        if model.followUp { return "Listening" }
        switch model.state {
        case .idle: return model.quietMode ? "Quiet" : "Ready"
        case .listening: return "Listening"
        case .thinking: return "Thinking"
        case .answer: return ""
        case .working: return "Working"
        case .confirm(let c): return c.badge
        case .done: return "Done"
        case .problem: return "Didn't work"
        case .choice: return "Needs a choice"
        case .unsupported: return "Not yet"
        case .permission: return "Permission needed"
        case .offline: return "Offline"
        case .card(let c): return c.badge
        }
    }

    /// Listening and thinking show a big orb in the content, so the header drops its small one.
    private var heroOrb: Bool {
        switch model.state {
        case .listening, .thinking: !model.followUp
        default: false
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            if !heroOrb { VoiceOrb(mode: orbMode, level: model.level, size: 20).transition(.scale.combined(with: .opacity)) }
            Text("Omi").font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
            if !status.isEmpty {
                Text(status).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                    .contentTransition(.opacity)
            }
            Spacer(minLength: 8)
            headerTrailing
        }
        .padding(.horizontal, Self.side - 2).padding(.top, 14).padding(.bottom, 2)
        .frame(height: 44, alignment: .bottom)
    }

    @ViewBuilder private var headerTrailing: some View {
        switch model.state {
        case .idle:
            iconButton("gearshape", help: "Settings", action: model.onOpenSettings)
        case .answer(_, let reply, let details):
            copyButton(details.map { reply + "\n\n" + $0 } ?? reply)
        case .done(let summary, _, _, _):
            copyButton(summary)
        case .confirm(let c):
            if c.critical { Image(systemName: "exclamationmark.shield.fill").foregroundStyle(OmiColor.red).font(.system(size: 14)) }
        default:
            EmptyView()
        }
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: 26, height: 26).contentShape(Circle())
        }
        .buttonStyle(HoverCircleStyle())
        .help(help).accessibilityLabel(help)
    }

    private func copyButton(_ text: String) -> some View {
        iconButton(copied ? "checkmark" : "doc.on.doc", help: "Copy") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
        }
    }

    // MARK: content

    @ViewBuilder private var content: some View {
        switch model.state {
        case .idle(let greeting, let recent, let suggestions, let loops):
            idle(greeting, recent, suggestions, loops)
        case .listening(let final, let interim):
            listening(final, interim)
        case .thinking(let said):
            thinking(said)
        case .answer(let said, let reply, let details):
            VStack(alignment: .leading, spacing: 10) {
                if !said.isEmpty { heard(said) }
                Text(reply).font(.system(size: 17)).lineSpacing(3).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let details, !details.isEmpty {
                    Text(details).font(.system(size: 12.5)).foregroundStyle(.secondary).lineSpacing(2)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(OmiColor.fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        case .working(let said, let steps, _):
            VStack(alignment: .leading, spacing: 12) {
                heard(said)
                if !steps.isEmpty { stepList(steps) }
            }
        case .confirm(let c):
            confirm(c)
        case .done(let summary, let steps, _, _):
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 18)).foregroundStyle(OmiColor.green)
                    Text(summary).font(.system(size: 17, weight: .semibold)).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if !steps.isEmpty { stepList(steps) }
            }
        case .problem(let title, let detail, _):
            notice(symbol: "exclamationmark.triangle.fill", color: OmiColor.orange, title: title, detail: detail)
        case .choice(let question, let options):
            VStack(alignment: .leading, spacing: 12) {
                headline(question)
                VStack(spacing: 2) {
                    ForEach(Array(options.enumerated()), id: \.element.id) { i, o in
                        ChoiceRow(index: i, option: o) { model.onOption(i) }
                    }
                }
                .padding(4)
                .background(OmiColor.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        case .unsupported(let message, let alt):
            VStack(alignment: .leading, spacing: 12) {
                notice(symbol: "questionmark.circle.fill", color: OmiColor.gray, title: message, detail: "")
                if let alt {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Closest I can do").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                        Text(alt).font(.system(size: 13)).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                    .background(OmiColor.fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        case .permission(let title, let why):
            notice(symbol: "lock.fill", color: Color.accentColor, title: title, detail: why)
        case .offline(let abilities):
            VStack(alignment: .leading, spacing: 12) {
                notice(symbol: "wifi.slash", color: OmiColor.gray, title: "You're offline.", detail: "")
                if !abilities.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        sectionLabel("I can still")
                        ForEach(abilities, id: \.self) { a in
                            Label { Text(a).font(.system(size: 13)) } icon: {
                                Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(OmiColor.green)
                            }
                        }
                    }
                }
            }
        case .card(let c):
            card(c)
        }
    }

    // MARK: idle

    private func idle(_ greeting: String, _ recent: [RecentItem], _ suggestions: [String], _ loops: [String]) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(greeting).font(.system(size: 22, weight: .semibold)).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 5) {
                    Text("Say \u{201C}Hey Omi\u{201D}, tap")
                    KeyCap("⌥")
                    Text("or type.")
                }
                .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            askField
            if !suggestions.isEmpty {
                FlowLayout(spacing: 6, lineSpacing: 6) {
                    ForEach(suggestions, id: \.self) { s in
                        Button(s) { model.onSuggestion(s) }.buttonStyle(ChipStyle())
                    }
                }
            }
            if !loops.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("Open loops")
                    ForEach(loops, id: \.self) { listRow(symbol: "circle.dashed", tint: OmiColor.orange, $0, trailing: nil) }
                }
            }
            if !recent.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    sectionLabel("Recent")
                    ForEach(recent) { listRow(symbol: Self.symbol(for: $0.glyph), tint: .secondary, $0.text, trailing: $0.time) }
                }
            }
        }
    }

    private var askField: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkle").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            TextField("Ask or tell Omi to do something", text: $model.typed)
                .textFieldStyle(.plain).font(.system(size: 14)).focused($typing)
                .onSubmit(submitTyped)
            if !model.typed.trimmingCharacters(in: .whitespaces).isEmpty {
                Button(action: submitTyped) {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 20)).foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain).accessibilityLabel("Send")
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.leading, 13).padding(.trailing, 7).frame(height: 38)
        .background(OmiColor.fill, in: Capsule())
        .overlay(Capsule().strokeBorder(typing ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.06), lineWidth: typing ? 1 : 0.5))
        .animation(OmiMotion.quick, value: model.typed.isEmpty)
    }

    private func submitTyped() {
        let t = model.typed
        guard !t.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        model.typed = ""
        model.onSubmitText(t)
    }

    // MARK: listening / thinking

    private func listening(_ final: String, _ interim: String) -> some View {
        VStack(spacing: 14) {
            VoiceOrb(mode: .listening, level: model.level, size: 72)
                .padding(.top, 4)
            Group {
                if final.isEmpty && interim.isEmpty {
                    Text("Listening…").foregroundStyle(.secondary)
                } else {
                    Text(final).foregroundStyle(.primary)
                        + Text(interim.isEmpty ? "" : (final.isEmpty ? "" : " ") + interim).foregroundStyle(.tertiary)
                }
            }
            .font(.system(size: 19, weight: .medium))
            .lineSpacing(2)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .contentTransition(.interpolate)
            .animation(.easeOut(duration: 0.15), value: final + interim)
        }
        .frame(maxWidth: .infinity)
    }

    private func thinking(_ said: String) -> some View {
        VStack(spacing: 14) {
            VoiceOrb(mode: .thinking, size: 44).padding(.top, 2)
            VStack(spacing: 4) {
                Text("Heard").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                    .textCase(.uppercase).tracking(0.6)
                Text(said.isEmpty ? "…" : said).font(.system(size: 17, weight: .medium)).foregroundStyle(.primary)
                    .multilineTextAlignment(.center).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
    }

    /// "What you said" line above a reply or task.
    private func heard(_ said: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "quote.opening").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
            Text(said).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
        }
    }

    // MARK: confirm / card / notices

    private func confirm(_ c: ConfirmInfo) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            headline(c.question)
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(c.fields.enumerated()), id: \.offset) { i, f in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(f.0).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).frame(width: 76, alignment: .leading)
                        Text(f.1).font(.system(size: 13)).foregroundStyle(.primary).textSelection(.enabled)
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 8)
                    RowDivider()
                }
                Text(c.bodyText).font(.system(size: 13)).foregroundStyle(.primary).lineSpacing(2)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 10)
                if let a = c.attachment {
                    Label(a, systemImage: "paperclip").font(.system(size: 12)).foregroundStyle(.secondary)
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(OmiColor.fill, in: Capsule())
                        .padding(.bottom, 10)
                }
            }
            .padding(.horizontal, 12)
            .background(OmiColor.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func card(_ c: CardInfo) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            headline(c.title)
            if !c.rows.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(c.rows.enumerated()), id: \.element.id) { i, r in
                        if i > 0 { RowDivider().padding(.leading, 40) }
                        HStack(alignment: .center, spacing: 10) {
                            glyphTile(r.glyph)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(r.text).font(.system(size: 13)).foregroundStyle(.primary).lineLimit(2)
                                if let d = r.detail { Text(d).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1) }
                            }
                            Spacer(minLength: 6)
                            ForEach(r.actions) { a in
                                Button(a.label) { model.onCardAction(a.id, r.id) }.buttonStyle(SoftButtonStyle()).controlSize(.small)
                            }
                        }
                        .padding(.vertical, 8)
                    }
                }
                .padding(.horizontal, 10)
                .background(OmiColor.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    private func notice(symbol: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(color)
                .frame(width: 32, height: 32)
                .background(color.opacity(0.15), in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if !detail.isEmpty {
                    Text(detail).font(.system(size: 13)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            .padding(.top, 6)
            Spacer(minLength: 0)
        }
    }

    // MARK: pieces

    private func headline(_ t: String) -> some View {
        Text(t).font(.system(size: 17, weight: .semibold)).foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sectionLabel(_ t: String) -> some View {
        Text(t).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
    }

    private func listRow(symbol: String, tint: some ShapeStyle, _ text: String, trailing: String?) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(tint)
                .frame(width: 22, height: 22)
                .background(OmiColor.fill, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            Text(text).font(.system(size: 13)).foregroundStyle(.primary).lineLimit(1)
            Spacer(minLength: 6)
            if let trailing { Text(trailing).font(.system(size: 11.5)).foregroundStyle(.tertiary).monospacedDigit() }
        }
    }

    private func glyphTile(_ glyph: String) -> some View {
        Group {
            if let s = Self.knownSymbol(glyph) {
                Image(systemName: s).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.accentColor)
            } else {
                Text(glyph).font(.system(size: 13))
            }
        }
        .frame(width: 28, height: 28)
        .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func stepList(_ steps: [StepItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(steps) { StepRow(step: $0) }
        }
        .padding(.vertical, 4).padding(.horizontal, 12)
        .background(OmiColor.fill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// Text glyphs from the agent mapped to SF Symbols.
    static func knownSymbol(_ glyph: String) -> String? {
        switch glyph.trimmingCharacters(in: .whitespaces) {
        case "◷": "calendar"
        case "✉", "✉︎": "envelope.fill"
        case "💬": "message.fill"
        case "☐": "circle"
        case "ⓘ": "info.circle.fill"
        case "↩": "arrowshape.turn.up.left.fill"
        case "✓", "✔": "checkmark"
        case "⌘": "command"
        case "♪", "🎵": "music.note"
        default: nil
        }
    }

    static func symbol(for glyph: String) -> String { knownSymbol(glyph) ?? "clock" }

    // MARK: footer

    private var hasFooter: Bool { footerKind != nil }

    private enum FooterKind { case speaking, followUp, state }

    private var footerKind: FooterKind? {
        if model.speaking, !model.followUp { return .speaking }
        if model.followUp {
            switch model.state {
            case .answer, .done, .unsupported, .problem: return .followUp
            default: break
            }
        }
        switch model.state {
        case .idle, .listening, .working, .confirm, .permission, .card, .thinking: return .state
        case .done(_, _, let undo, let cost): return undo != nil || cost != nil ? .state : nil
        case .problem(_, _, let options): return options.isEmpty ? nil : .state
        default: return nil
        }
    }

    @ViewBuilder private var footer: some View {
        if let kind = footerKind {
            Group {
                switch kind {
                case .speaking:
                    HStack(spacing: 6) {
                        Image(systemName: "waveform").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.accentColor)
                            .symbolEffect(.variableColor.iterative, options: .repeating)
                        hint("Say \u{201C}stop\u{201D} or tap")
                        KeyCap("⌥")
                        Spacer()
                    }
                case .followUp:
                    HStack(spacing: 6) {
                        LevelBars(level: model.level)
                        hint("Listening, just keep talking")
                        Spacer()
                        KeyCap("esc"); hint("done")
                    }
                case .state:
                    stateFooter
                }
            }
            .padding(.horizontal, Self.side).padding(.bottom, 16)
            .transition(.opacity)
        }
    }

    @ViewBuilder private var stateFooter: some View {
        switch model.state {
        case .idle:
            HStack(spacing: 6) {
                Circle().fill(model.quietMode ? OmiColor.gray : OmiColor.green).frame(width: 6, height: 6)
                hint(model.quietMode ? "Quiet mode" : "Listening for \u{201C}Hey Omi\u{201D}")
                Spacer()
            }
        case .listening:
            HStack(spacing: 6) {
                Spacer()
                KeyCap("esc"); hint("cancel")
                Text("·").foregroundStyle(.tertiary)
                hint("tap"); KeyCap("⌥"); hint("to finish")
                Spacer()
            }
        case .thinking:
            HStack { Spacer(); KeyCap("esc"); hint("cancel"); Spacer() }
        case .working(_, _, let footer):
            HStack(spacing: 6) {
                KeyCap("⌘ ."); hint("stop")
                Spacer()
                hint(footer).lineLimit(1)
            }
        case .confirm(let c):
            HStack(spacing: 8) {
                Button("Edit", action: model.onEdit).buttonStyle(SoftButtonStyle())
                Spacer(minLength: 4)
                if !c.critical { hint("or say \u{201C}yes\u{201D}") }
                Button("Cancel", action: model.onCancel).buttonStyle(SoftButtonStyle()).keyboardShortcut(.cancelAction)
                Button(c.primary, action: model.onPrimary)
                    .buttonStyle(InkButtonStyle(tint: c.critical ? OmiColor.red : nil)).keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        case .done(_, _, let undo, let cost):
            HStack(spacing: 8) {
                if let undo {
                    Button(action: model.onUndo) { Label(undo, systemImage: "arrow.uturn.backward") }.buttonStyle(SoftButtonStyle())
                }
                Spacer()
                if let cost { hint(cost) }
            }
        case .problem(_, _, let options):
            HStack(spacing: 8) {
                Spacer()
                ForEach(Array(options.enumerated()).reversed(), id: \.offset) { i, o in
                    if i == 0 { Button(o) { model.onOption(i) }.buttonStyle(InkButtonStyle()).keyboardShortcut(.defaultAction) }
                    else { Button(o) { model.onOption(i) }.buttonStyle(SoftButtonStyle()) }
                }
            }
        case .permission:
            HStack { Spacer(); Button("Open Settings", action: model.onPrimary).buttonStyle(InkButtonStyle()).keyboardShortcut(.defaultAction) }
        case .card(let c):
            HStack(spacing: 8) {
                KeyCap("esc"); hint("close")
                Spacer()
                ForEach(c.actions.filter { !$0.primary }) { a in
                    Button(a.label) { model.onCardAction(a.id, nil) }.buttonStyle(SoftButtonStyle())
                }
                ForEach(c.actions.filter(\.primary)) { a in
                    Button(a.label) { model.onCardAction(a.id, nil) }.buttonStyle(InkButtonStyle()).keyboardShortcut(.defaultAction)
                }
            }
        default:
            EmptyView()
        }
    }

    private func hint(_ t: String) -> some View { Text(t).font(.system(size: 11.5)).foregroundStyle(.secondary) }
}

// MARK: - Pieces

struct StepRow: View {
    let step: StepItem
    var body: some View {
        HStack(spacing: 10) {
            icon.frame(width: 18, height: 18)
            Text(step.text).font(.system(size: 13)).foregroundStyle(step.status == .pending ? .tertiary : .primary)
                .lineLimit(2)
            Spacer(minLength: 6)
            if let ms = step.ms { Text(ms).font(.system(size: 11.5)).monospacedDigit().foregroundStyle(.tertiary) }
        }
        .padding(.vertical, 7)
        .accessibilityElement(children: .combine)
    }
    @ViewBuilder var icon: some View {
        switch step.status {
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(OmiColor.green).font(.system(size: 15))
        case .running: ProgressView().controlSize(.small).scaleEffect(0.8)
        case .pending: Circle().strokeBorder(Color.primary.opacity(0.2), style: StrokeStyle(lineWidth: 1.2, dash: [2, 2])).frame(width: 14, height: 14)
        case .warning: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(OmiColor.orange).font(.system(size: 15))
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(OmiColor.red).font(.system(size: 15))
        }
    }
}

/// One numbered option in an ask-user card.
struct ChoiceRow: View {
    let index: Int
    let option: ChoiceOption
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Text("\(index + 1)").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.accentColor)
                    .frame(width: 24, height: 24).background(Color.accentColor.opacity(0.14), in: Circle())
                VStack(alignment: .leading, spacing: 1) {
                    Text(option.title).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary)
                    if !option.detail.isEmpty { Text(option.detail).font(.system(size: 11.5)).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 6)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8).padding(.vertical, 7)
            .background(hover ? Color.primary.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .keyboardShortcut(KeyEquivalent(Character("\(min(index + 1, 9))")), modifiers: [])
    }
}

struct ChipStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5))
            .foregroundStyle(.primary)
            .padding(.horizontal, 11).frame(height: 28)
            .background(Color.primary.opacity(configuration.isPressed ? 0.13 : 0.07), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
    }
}

struct HoverCircleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { HoverBody(configuration: configuration) }
    private struct HoverBody: View {
        let configuration: ButtonStyleConfiguration
        @State private var hover = false
        var body: some View {
            configuration.label
                .background(Color.primary.opacity(configuration.isPressed ? 0.14 : hover ? 0.08 : 0), in: Circle())
                .onHover { hover = $0 }
        }
    }
}

struct LevelBars: View {
    let level: Double
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<5, id: \.self) { i in
                let base: [Double] = [0.45, 0.8, 1, 0.7, 0.4]
                Capsule().fill(Color.accentColor).frame(width: 2.5, height: max(3, 14 * base[i] * (0.35 + 0.65 * min(level, 1))))
            }
        }
        .frame(height: 12)
        .animation(.easeOut(duration: 0.1), value: level)
    }
}
