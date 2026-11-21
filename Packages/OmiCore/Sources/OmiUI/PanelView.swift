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

/// A live result shown as its own layer under the reply (song, folder, message, event…), and the chip the
/// panel shrinks to after the answer.
public struct PanelResult: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case media, folder, file, message, event, generic }
    public var kind: Kind
    public var title: String
    public var subtitle: String
    /// Short label for the live chip after the answer ("Now playing"); nil = no chip.
    public var chip: String?
    /// Media only: shows a play/pause control.
    public var playing: Bool
    public var actions: [CardInfo.Action]
    /// Album art or a preview image (loaded lazily; the app icon shows until it arrives).
    public var artworkURL: URL?
    /// The app it came from (Spotify, WhatsApp, Finder…): its real icon is the fallback artwork.
    public var appBundleID: String?
    public init(kind: Kind, title: String, subtitle: String = "", chip: String? = nil, playing: Bool = false,
                actions: [CardInfo.Action] = [], artworkURL: URL? = nil, appBundleID: String? = nil) {
        self.kind = kind; self.title = title; self.subtitle = subtitle; self.chip = chip; self.playing = playing; self.actions = actions
        self.artworkURL = artworkURL; self.appBundleID = appBundleID
    }
    var symbol: String {
        switch kind {
        case .media: "music.note"
        case .folder: "folder.fill"
        case .file: "doc.fill"
        case .message: "message.fill"
        case .event: "calendar"
        case .generic: "checkmark"
        }
    }
}

/// An earlier exchange in the same conversation (shown dimmed above the current one).
public struct EarlierExchange: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public var said: String
    public var reply: String
    public init(said: String, reply: String) { self.said = said; self.reply = reply }
}

@MainActor @Observable
public final class PanelModel {
    public var state: PanelState {
        didSet { track(from: oldValue) }
    }
    /// The panel is on screen (drives the grow-from-the-icon / melt-back motion).
    public var presented = false
    /// After an answer: shrunk to a small live chip before it melts back into the icon.
    public var chip = false
    /// Result layer for the current answer (set by the coordinator when a tool produced one).
    public var result: PanelResult?
    /// The previous exchange of this conversation.
    public var earlier: [EarlierExchange] = []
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

    /// A result-layer action: "playpause", or a `PanelResult.actions` id.
    public var onResultAction: (String) -> Void = { _ in }

    public init(state: PanelState = .idle(greeting: "Hi.", recent: [], suggestions: [], openLoops: [])) { self.state = state }

    /// Keeps the conversation's last exchange and drops a stale result when a new turn starts.
    private func track(from old: PanelState) {
        switch state {
        case .idle:
            earlier = []; result = nil; chip = false
        case .listening, .thinking:
            if presented, case .answer(let said, let reply, _) = old, !reply.isEmpty {
                earlier = [EarlierExchange(said: said, reply: reply)]
            }
            result = nil; chip = false
        default:
            chip = false
        }
    }

    /// The panel left the screen: next time starts fresh.
    public func dismissed() {
        earlier = []
        chip = false
    }
}

// MARK: - Panel view

/// The Omi island: one Liquid Glass object under the menu-bar icon that changes shape. A pill while you talk,
/// a card with your exact words while Omi thinks, then a stack of separate glass layers (what you said, the
/// reply, the result, actions). After an answer it shrinks to a live chip and melts back into the icon.
public struct PanelView: View {
    @Bindable var model: PanelModel
    @FocusState private var typing: Bool
    @State private var copied = false
    @Namespace private var glass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public init(model: PanelModel) { self.model = model }

    public static let width: CGFloat = 400
    static let pad: CGFloat = 16

    static let spring = Animation.spring(response: 0.35, dampingFraction: 0.82)

    public var body: some View {
        GlassEffectContainer(spacing: 4) {
            VStack(alignment: .trailing, spacing: 8) {
                if model.chip {
                    liveChip
                } else {
                    layers
                }
            }
            .frame(width: Self.width, alignment: .topTrailing)
        }
        .fixedSize(horizontal: false, vertical: true)
        .omiPaletteText()
        .scaleEffect(model.presented || reduceMotion ? 1 : 0.4, anchor: .topTrailing)
        .opacity(model.presented ? 1 : 0)
        .blur(radius: model.presented || reduceMotion ? 0 : 8)
        .animation(motion, value: shapeKey)
        .animation(motion, value: model.presented)
        .animation(motion, value: model.chip)
        .animation(motion, value: model.followUp)
        .animation(motion, value: model.speaking)
        .animation(motion, value: model.result)
    }

    private var motion: Animation { reduceMotion ? .easeInOut(duration: 0.18) : Self.spring }

    /// Coarse identity of the current shape; content fades in after the glass has grown when it changes.
    private var shapeKey: String {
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

    // MARK: layers per state

    @ViewBuilder private var layers: some View {
        switch model.state {
        case .idle(let greeting, let recent, let suggestions, let loops):
            askPill
            if !suggestions.isEmpty || !greeting.isEmpty {
                layer("main", order: 1) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(greeting).font(.system(size: 13)).foregroundStyle(.secondary)
                        FlowLayout(spacing: 6, lineSpacing: 6) {
                            ForEach(suggestions, id: \.self) { s in
                                Button(s) { model.onSuggestion(s) }.buttonStyle(FillChipStyle())
                            }
                        }
                    }
                    .padding(Self.pad)
                }
            }
            if !recent.isEmpty || !loops.isEmpty {
                layer("result", order: 2) {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(loops, id: \.self) { listRow(glyph: "☐", $0, trailing: "Open") }
                        ForEach(recent) { listRow(glyph: $0.glyph, $0.text, trailing: $0.time) }
                    }
                    .padding(.horizontal, Self.pad).padding(.vertical, 12)
                }
            }

        case .listening(let final, let interim):
            earlierLayers
            listeningPill(final, interim)

        case .thinking(let said):
            earlierLayers
            heardCard(said)

        case .answer(let said, let reply, let details):
            earlierLayers
            if !said.isEmpty { saidCapsule(said) }
            layer("main", order: 1) {
                VStack(alignment: .leading, spacing: 8) {
                    replyText(reply)
                    if let details, !details.isEmpty {
                        Text(details).font(.system(size: 13)).foregroundStyle(.secondary).lineSpacing(2)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(Self.pad)
            }
            if let r = model.result { resultLayer(r) }
            chipRow(order: 3) {
                ForEach(model.result?.actions ?? []) { a in
                    glassChip(a.label, id: "act-" + a.id) { model.onResultAction(a.id) }
                }
                glassChip(copied ? "Copied" : "Copy", symbol: copied ? "checkmark" : "doc.on.doc", id: "copy") {
                    copy(details.map { reply + "\n\n" + $0 } ?? reply)
                }
            }
            statusPill

        case .working(let said, let steps, let footer):
            if !said.isEmpty { saidCapsule(said) }
            layer("main", order: 1) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(steps) { StepRow(step: $0) }
                    if steps.isEmpty { StepRow(step: StepItem("Working on it", .running)) }
                }
                .padding(.horizontal, Self.pad).padding(.vertical, 8)
            }
            hintPill(id: "status") {
                KeyCap("⌘ ."); hint("to stop")
                if !footer.isEmpty { hint("· " + footer) }
            }

        case .confirm(let c):
            confirmLayer(c)
            if !c.critical {
                Text("Say \u{201C}yes\u{201D} or \u{201C}cancel\u{201D}").font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .padding(.trailing, 14).transition(.opacity)
            }

        case .done(let summary, let steps, let undo, let cost):
            layer("main", order: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 16)).foregroundStyle(OmiColor.green)
                    replyText(summary)
                }
                .padding(Self.pad)
            }
            if let r = model.result {
                resultLayer(r)
            } else if steps.count > 1 {
                layer("result", order: 2) {
                    VStack(alignment: .leading, spacing: 0) { ForEach(steps) { StepRow(step: $0) } }
                        .padding(.horizontal, Self.pad).padding(.vertical, 6)
                }
            }
            if undo != nil || cost != nil || !(model.result?.actions.isEmpty ?? true) {
                chipRow(order: 3) {
                    if let cost { hint(cost).padding(.trailing, 4) }
                    ForEach(model.result?.actions ?? []) { a in
                        glassChip(a.label, id: "act-" + a.id) { model.onResultAction(a.id) }
                    }
                    if let undo { glassChip(undo, symbol: "arrow.uturn.backward", id: "undo", action: model.onUndo) }
                }
            }
            statusPill

        case .problem(let title, let detail, let options):
            noticeLayer(symbol: "exclamationmark.triangle.fill", tint: OmiColor.orange, title: title, detail: detail)
            if !options.isEmpty {
                chipRow(order: 2) {
                    ForEach(Array(options.enumerated()).reversed(), id: \.offset) { i, o in
                        if i == 0 {
                            Button(o) { model.onOption(i) }.buttonStyle(PrimaryPillStyle()).keyboardShortcut(.defaultAction)
                        } else {
                            glassChip(o, id: "opt-\(i)") { model.onOption(i) }
                        }
                    }
                }
            }
            statusPill

        case .choice(let question, let options):
            layer("main", order: 1) {
                Text(question).font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Self.pad)
            }
            FlowLayout(spacing: 8, lineSpacing: 8, alignment: .trailing) {
                ForEach(Array(options.enumerated()), id: \.element.id) { i, o in
                    ChoiceChip(index: i, option: o) { model.onOption(i) }
                        .glassEffectID("opt-\(i)", in: glass)
                        .transition(layerTransition(order: 2 + i))
                }
            }

        case .unsupported(let message, let alt):
            noticeLayer(symbol: "questionmark.circle.fill", tint: .secondary, title: message, detail: "")
            if let alt {
                layer("result", order: 2) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Closest I can do").font(.system(size: 11.5)).foregroundStyle(.secondary)
                        Text(alt).font(.system(size: 13)).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, Self.pad).padding(.vertical, 12)
                }
            }
            statusPill

        case .permission(let title, let why):
            noticeLayer(symbol: "lock.fill", tint: .secondary, title: title, detail: why)
            chipRow(order: 2) {
                Button("Open Settings", action: model.onPrimary).buttonStyle(PrimaryPillStyle()).keyboardShortcut(.defaultAction)
            }

        case .offline(let abilities):
            noticeLayer(symbol: "wifi.slash", tint: .secondary, title: "You're offline.", detail: "")
            if !abilities.isEmpty {
                layer("result", order: 2) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("I can still").font(.system(size: 11.5)).foregroundStyle(.secondary)
                        ForEach(abilities, id: \.self) { a in
                            Label { Text(a).font(.system(size: 13)) } icon: {
                                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, Self.pad).padding(.vertical, 12)
                }
            }

        case .card(let c):
            cardLayers(c)
        }
    }

    // MARK: the pill, the heard card, what you said

    private var askPill: some View {
        layer("said", order: 0, shape: Capsule()) {
            HStack(spacing: 10) {
                VoiceBars(level: 0, live: false).frame(width: 18)
                TextField("Ask anything, or tap \u{2325}", text: $model.typed)
                    .textFieldStyle(.plain).font(.system(size: 14)).focused($typing)
                    .onSubmit(submitTyped)
                if model.typed.trimmingCharacters(in: .whitespaces).isEmpty {
                    Button(action: model.onOpenSettings) {
                        Image(systemName: "gearshape").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                            .frame(width: 26, height: 26).contentShape(Circle())
                    }
                    .buttonStyle(HoverCircleStyle()).help("Settings").accessibilityLabel("Settings")
                } else {
                    Button(action: submitTyped) {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 22)).foregroundStyle(OmiPalette.current.accent)
                    }
                    .buttonStyle(.plain).accessibilityLabel("Send")
                }
            }
            .padding(.leading, 16).padding(.trailing, 8).frame(height: 44)
            .overlay(Capsule().strokeBorder(OmiPalette.current.accent.opacity(typing ? 0.55 : 0), lineWidth: 1))
        }
    }

    private func submitTyped() {
        let t = model.typed
        guard !t.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        model.typed = ""
        model.onSubmitText(t)
    }

    private func listeningPill(_ final: String, _ interim: String) -> some View {
        layer("said", order: 0, shape: Capsule()) {
            HStack(spacing: 10) {
                VoiceBars(level: model.level, live: true).frame(width: 30)
                Group {
                    if final.isEmpty && interim.isEmpty {
                        Text("Listening").foregroundStyle(.secondary)
                    } else {
                        Text(final).foregroundStyle(.primary)
                            + Text((final.isEmpty || interim.isEmpty ? "" : " ") + interim).foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 15, weight: .medium))
                .lineLimit(1).truncationMode(.head)
                .contentTransition(.interpolate)
            }
            .padding(.leading, 16).padding(.trailing, 20).frame(height: 46)
            .frame(minWidth: 150, alignment: .leading)
        }
    }

    private func heardCard(_ said: String) -> some View {
        layer("said", order: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Heard").font(.system(size: 12)).foregroundStyle(.secondary)
                Text(said.isEmpty ? "…" : said).font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary)
                    .lineSpacing(2).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                ShimmerLine().padding(.top, 8)
            }
            .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The owner's words as a quiet capsule above the reply.
    private func saidCapsule(_ said: String) -> some View {
        layer("said", order: 0, shape: Capsule()) {
            Text(said).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                .padding(.horizontal, 14).frame(height: 32)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder private var earlierLayers: some View {
        ForEach(model.earlier) { e in
            VStack(alignment: .leading, spacing: 4) {
                if !e.said.isEmpty { Text(e.said).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1) }
                Text(e.reply).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary).lineLimit(2)
            }
            .padding(.horizontal, Self.pad).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .omiGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .glassEffectID("earlier-\(e.id)", in: glass)
            .opacity(0.6)
            .transition(.opacity)
        }
    }

    private func replyText(_ reply: String) -> some View {
        let short = reply.count <= 120
        return Text(reply)
            .font(.system(size: short ? 17 : 15, weight: short ? .semibold : .medium))
            .lineSpacing(short ? 1 : 3)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentTransition(.opacity)
    }

    // MARK: result, confirm, notices, cards

    private func resultLayer(_ r: PanelResult) -> some View {
        layer("result", order: 2) {
            HStack(spacing: 12) {
                ResultArtwork(result: r, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                    if !r.subtitle.isEmpty { Text(r.subtitle).font(.system(size: 12)).foregroundStyle(.tertiary).lineLimit(1) }
                }
                Spacer(minLength: 8)
                if r.kind == .media {
                    Button { model.onResultAction("playpause") } label: {
                        Image(systemName: r.playing ? "pause.fill" : "play.fill").font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary).frame(width: 32, height: 32).contentShape(Circle())
                    }
                    .buttonStyle(HoverCircleStyle()).accessibilityLabel(r.playing ? "Pause" : "Play")
                }
            }
            .padding(12)
        }
    }

    private func confirmLayer(_ c: ConfirmInfo) -> some View {
        let recipientKeys: Set<String> = ["to", "recipient", "contact", "chat", "person", "who"]
        let recipient = c.fields.first { recipientKeys.contains($0.0.lowercased()) }
        let others = c.fields.filter { f in recipient.map { $0.0 != f.0 } ?? true }
        let channel = c.badge.replacingOccurrences(of: " · needs OK", with: "")
        let whatsapp = channel.localizedCaseInsensitiveContains("whatsapp")
        return layer("main", order: 1) {
            VStack(alignment: .leading, spacing: 12) {
                if let recipient {
                    HStack(spacing: 10) {
                        Text(String(recipient.1.prefix(1)).uppercased())
                            .font(.system(size: 14, weight: .semibold)).foregroundStyle(whatsapp ? .white : .primary)
                            .frame(width: 34, height: 34)
                            .background(whatsapp ? AnyShapeStyle(OmiColor.green) : AnyShapeStyle(Color.primary.opacity(0.12)), in: Circle())
                        VStack(alignment: .leading, spacing: 1) {
                            Text(recipient.1).font(.system(size: 14, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                            HStack(spacing: 4) {
                                if let app = GlyphIcon.channelApp(channel) { AppIcon(app, size: 14) }
                                Text(channel).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                        if c.critical { Image(systemName: "exclamationmark.shield.fill").foregroundStyle(OmiColor.red) }
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if c.critical { Image(systemName: "exclamationmark.shield.fill").foregroundStyle(OmiColor.red) }
                        Text(c.question).font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text(channel).font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, -8)
                }
                if !c.bodyText.isEmpty {
                    Text(c.bodyText).font(.system(size: 14)).foregroundStyle(.primary).lineSpacing(2)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14).padding(.vertical, 11)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                if !others.isEmpty || c.attachment != nil {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(others.enumerated()), id: \.offset) { _, f in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(f.0).font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
                                Text(f.1).font(.system(size: 12.5)).foregroundStyle(.primary).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if let a = c.attachment {
                            Label(a, systemImage: "paperclip").font(.system(size: 12)).foregroundStyle(.secondary)
                        }
                    }
                }
                HStack(spacing: 8) {
                    Button("Edit", action: model.onEdit).buttonStyle(FillChipStyle(height: 30))
                    Spacer(minLength: 4)
                    Button("Cancel", action: model.onCancel).buttonStyle(FillChipStyle(height: 30)).keyboardShortcut(.cancelAction)
                    Button(c.primary, action: model.onPrimary)
                        .buttonStyle(PrimaryPillStyle(destructive: c.critical)).keyboardShortcut(.defaultAction)
                }
            }
            .padding(Self.pad)
        }
    }

    private func noticeLayer(symbol: String, tint: some ShapeStyle, title: String, detail: String) -> some View {
        layer("main", order: 1) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(tint)
                    .frame(width: 22).padding(.top, 1)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if !detail.isEmpty {
                        Text(detail).font(.system(size: 13)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(Self.pad)
        }
    }

    @ViewBuilder private func cardLayers(_ c: CardInfo) -> some View {
        layer("main", order: 1) {
            VStack(alignment: .leading, spacing: 4) {
                Text(c.badge).font(.system(size: 12)).foregroundStyle(.secondary)
                Text(c.title).font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Self.pad)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        if !c.rows.isEmpty {
            layer("result", order: 2) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(c.rows.enumerated()), id: \.element.id) { i, r in
                        if i > 0 { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5).padding(.leading, 42) }
                        HStack(spacing: 12) {
                            GlyphIcon(glyph: r.glyph, size: 30)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(r.text).font(.system(size: 13)).foregroundStyle(.primary).lineLimit(2)
                                if let d = r.detail { Text(d).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1) }
                            }
                            Spacer(minLength: 6)
                            ForEach(r.actions) { a in
                                Button(a.label) { model.onCardAction(a.id, r.id) }.buttonStyle(FillChipStyle(height: 26))
                            }
                        }
                        .padding(.vertical, 9)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 3)
            }
        }
        if !c.actions.isEmpty {
            chipRow(order: 3) {
                ForEach(c.actions.filter { !$0.primary }) { a in
                    glassChip(a.label, id: "act-" + a.id) { model.onCardAction(a.id, nil) }
                }
                ForEach(c.actions.filter(\.primary)) { a in
                    Button(a.label) { model.onCardAction(a.id, nil) }.buttonStyle(PrimaryPillStyle()).keyboardShortcut(.defaultAction)
                }
            }
        }
    }

    // MARK: live chip and status

    private var liveChip: some View {
        let r = model.result
        let label = r?.chip ?? "Done"
        return layer("said", order: 0, shape: Capsule()) {
            HStack(spacing: 8) {
                if let r {
                    ResultArtwork(result: r, size: 22, corner: 6)
                } else {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(OmiColor.green)
                        .frame(width: 22, height: 22).background(Color.primary.opacity(0.1), in: Circle())
                }
                Text(label).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary).lineLimit(1)
                if let r, !r.title.isEmpty, r.chip != nil {
                    Text(r.title).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.leading, 6).padding(.trailing, 14).frame(height: 34)
        }
    }

    /// Speaking / follow-up hint under an answer.
    @ViewBuilder private var statusPill: some View {
        if model.speaking, !model.followUp {
            hintPill(id: "status") {
                Image(systemName: "waveform").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
                hint("Say \u{201C}stop\u{201D} or tap"); KeyCap("⌥")
            }
        } else if model.followUp {
            hintPill(id: "status") {
                VoiceBars(level: model.level, live: true).frame(width: 18, height: 12)
                hint("Listening"); KeyCap("esc")
            }
        }
    }

    private func hintPill<C: View>(id: String, @ViewBuilder _ content: () -> C) -> some View {
        layer(id, order: 4, shape: Capsule()) {
            HStack(spacing: 6) { content() }
                .padding(.horizontal, 12).frame(height: 28)
        }
    }

    // MARK: building blocks

    /// One glass layer. `order` staggers its arrival (60 ms apart).
    private func layer<C: View, S: InsettableShape>(_ id: String, order: Int, shape: S, @ViewBuilder _ content: () -> C) -> some View {
        content()
            .id(shapeKey)                       // content fades in once the glass has its new shape
            .transition(.opacity.animation(.easeOut(duration: 0.2).delay(reduceMotion ? 0 : 0.12)))
            .omiGlass(in: shape)
            .glassEffectID(id, in: glass)
            .transition(layerTransition(order: order))
    }

    private func layer<C: View>(_ id: String, order: Int, @ViewBuilder _ content: () -> C) -> some View {
        layer(id, order: order, shape: RoundedRectangle(cornerRadius: 22, style: .continuous), content)
            .frame(maxWidth: .infinity)
    }

    private func layerTransition(order: Int) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .scale(scale: 0.94, anchor: .topTrailing)).combined(with: .offset(y: -6))
                .animation(Self.spring.delay(Double(order) * 0.06)),
            removal: .opacity.animation(.easeOut(duration: 0.14)))
    }

    /// Action chips: each its own small glass capsule, trailing-aligned.
    private func chipRow<C: View>(order: Int, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 8) { content() }
            .transition(layerTransition(order: order))
    }

    private func glassChip(_ title: String, symbol: String? = nil, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.system(size: 11, weight: .semibold)) }
                Text(title).font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 14).frame(height: 32)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .omiGlass(in: Capsule(), interactive: true)
        .glassEffectID(id, in: glass)
    }

    private func listRow(glyph: String, _ text: String, trailing: String?) -> some View {
        HStack(spacing: 10) {
            GlyphIcon(glyph: glyph, size: 20)
            Text(text).font(.system(size: 13)).foregroundStyle(.primary).lineLimit(1)
            Spacer(minLength: 6)
            if let trailing { Text(trailing).font(.system(size: 11.5)).foregroundStyle(.tertiary).monospacedDigit() }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
    }

    private func hint(_ t: String) -> some View { Text(t).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1) }

    /// Text glyphs from the agent mapped to SF Symbols.
    static func knownSymbol(_ glyph: String) -> String? {
        switch glyph.trimmingCharacters(in: .whitespaces) {
        case "◷": "calendar"
        case "✉", "✉︎": "envelope.fill"
        case "💬": "message.fill"
        case "☐": "circle"
        case "ⓘ": "info.circle"
        case "↩": "arrowshape.turn.up.left.fill"
        case "✓", "✔": "checkmark"
        case "⌘": "command"
        case "♪", "🎵": "music.note"
        default: nil
        }
    }

    static func symbol(for glyph: String) -> String { knownSymbol(glyph) ?? "clock" }
}

// MARK: - Pieces

/// Voice-reactive bars: white, soft, alive. Static under Reduce Motion.
struct VoiceBars: View {
    let level: Double
    var live: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let base: [Double] = [0.45, 0.75, 1, 0.8, 0.55]

    var body: some View {
        if live && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1 / 30)) { ctx in bars(t: ctx.date.timeIntervalSinceReferenceDate) }
        } else {
            bars(t: 0)
        }
    }

    private func bars(t: Double) -> some View {
        GeometryReader { g in
            let n = Self.base.count
            let w = max(2, (g.size.width - CGFloat(n - 1) * 2.5) / CGFloat(n))
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(0..<n, id: \.self) { i in
                    let wobble = live ? 0.72 + 0.28 * sin(t * (6 + Double(i)) + Double(i) * 1.7) : 1
                    let energy = live ? 0.22 + 0.78 * min(1, level) : 0.35
                    Capsule()
                        .fill(LinearGradient(colors: [OmiColor.amber, OmiPalette.current.voice], startPoint: .top, endPoint: .bottom)
                            .opacity(live ? 1 : 0.6))
                        .frame(width: w, height: max(w, g.size.height * Self.base[i] * energy * wobble))
                }
            }
            .frame(width: g.size.width, height: g.size.height)
        }
        .frame(height: 18)
        .animation(.easeOut(duration: 0.08), value: level)
        .accessibilityHidden(true)
    }
}

/// Thin progress line with a moving sheen while Omi thinks.
struct ShimmerLine: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { ctx in
            let p = reduceMotion ? 0.5 : (ctx.date.timeIntervalSinceReferenceDate * 0.6).truncatingRemainder(dividingBy: 1.4) - 0.2
            GeometryReader { g in
                Capsule().fill(Color.primary.opacity(0.1))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(LinearGradient(colors: [.clear, Color.primary.opacity(0.65), .clear], startPoint: .leading, endPoint: .trailing))
                            .frame(width: g.size.width * 0.35)
                            .offset(x: g.size.width * p - g.size.width * 0.175)
                    }
                    .clipShape(Capsule())
            }
        }
        .frame(height: 2)
        .accessibilityLabel("Thinking")
    }
}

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
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
    @ViewBuilder var icon: some View {
        switch step.status {
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(OmiColor.green).font(.system(size: 14))
        case .running: ProgressView().controlSize(.small).scaleEffect(0.75)
        case .pending: Circle().strokeBorder(Color.primary.opacity(0.25), style: StrokeStyle(lineWidth: 1.2, dash: [2, 2])).frame(width: 13, height: 13)
        case .warning: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(OmiColor.orange).font(.system(size: 14))
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(OmiColor.red).font(.system(size: 14))
        }
    }
}

/// One ask-user option as a glass chip (number key picks it).
struct ChoiceChip: View {
    let index: Int
    let option: ChoiceOption
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text("\(index + 1)").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 18, height: 18).background(Color.primary.opacity(0.1), in: Circle())
                VStack(alignment: .leading, spacing: 0) {
                    Text(option.title).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary)
                    if !option.detail.isEmpty { Text(option.detail).font(.system(size: 11)).foregroundStyle(.secondary) }
                }
            }
            .padding(.leading, 8).padding(.trailing, 14).padding(.vertical, option.detail.isEmpty ? 7 : 6)
            .frame(minHeight: 32)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .omiGlass(in: RoundedRectangle(cornerRadius: option.detail.isEmpty ? 16 : 18, style: .continuous), interactive: true)
        .keyboardShortcut(KeyEquivalent(Character("\(min(index + 1, 9))")), modifiers: [])
    }
}

/// The one accent: the primary action, filled with the palette's primary colour (system accent by default).
struct PrimaryPillStyle: ButtonStyle {
    var destructive = false
    var height: CGFloat = 32
    func makeBody(configuration: Configuration) -> some View { PillBody(configuration: configuration, destructive: destructive, height: height) }
    private struct PillBody: View {
        let configuration: ButtonStyleConfiguration
        let destructive: Bool
        let height: CGFloat
        @Environment(\.colorScheme) private var scheme
        var body: some View {
            let bg: Color = destructive ? OmiColor.red : OmiPalette.current.primaryFill
            let fg: Color = destructive ? .white : OmiPalette.current.primaryText
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(fg)
                .padding(.horizontal, 16).frame(height: height)
                .background(bg, in: Capsule())
                .opacity(configuration.isPressed ? 0.82 : 1)
                .scaleEffect(configuration.isPressed ? 0.97 : 1)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
        }
    }
}

/// Quiet filled capsule for buttons inside a glass layer (glass is never stacked on glass).
struct FillChipStyle: ButtonStyle {
    var height: CGFloat = 28
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 12).frame(height: height)
            .background(Color.primary.opacity(configuration.isPressed ? 0.16 : 0.09), in: Capsule())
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

/// Album art / preview for a result, falling back to the source app's real icon.
struct ResultArtwork: View {
    let result: PanelResult
    var size: CGFloat
    var corner: CGFloat = 9
    var body: some View {
        Group {
            if result.kind == .folder {
                FolderIcon(size: size)
            } else if let url = result.artworkURL {
                AsyncImage(url: url) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() } else { fallback }
                }
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
            } else {
                fallback
            }
        }
        .frame(width: size, height: size)
    }
    @ViewBuilder private var fallback: some View {
        if let app = result.appBundleID ?? (result.kind == .media ? "com.spotify.client" : nil) {
            AppIcon(app, size: size, fallback: (result.symbol, OmiColor.brand))
        } else {
            SymbolTile(result.symbol, color: OmiColor.brand, size: size)
        }
    }
}

/// Agent row glyphs ("◷", "✉", "💬", "☐") shown as the real app's icon (Calendar, Mail, WhatsApp, Reminders).
struct GlyphIcon: View {
    let glyph: String
    let size: CGFloat
    var body: some View {
        let g = glyph.trimmingCharacters(in: .whitespaces)
        if let app = Self.app(g) {
            AppIcon(app.0, size: size, fallback: (app.1, app.2))
        } else {
            SymbolTile(PanelView.symbol(for: g), color: OmiColor.gray, size: size * 0.86).frame(width: size, height: size)
        }
    }
    static func app(_ g: String) -> (String, String, Color)? {
        switch g {
        case "◷": ("com.apple.iCal", "calendar", OmiColor.red)
        case "✉", "✉︎": ("com.apple.mail", "envelope.fill", OmiColor.blue)
        case "💬": ("net.whatsapp.WhatsApp", "message.fill", OmiColor.green)
        case "☐", "↩": ("com.apple.reminders", "checklist", OmiColor.orange)
        case "♪", "🎵": ("com.spotify.client", "music.note", OmiColor.green)
        case "⌘": ("com.apple.Terminal", "terminal.fill", OmiColor.gray)
        default: nil
        }
    }
    static func channelApp(_ channel: String) -> String? {
        let c = channel.lowercased()
        if c.contains("whatsapp") { return "net.whatsapp.WhatsApp" }
        if c.contains("email") || c.contains("mail") { return "com.apple.mail" }
        if c.contains("message") || c.contains("imessage") { return "com.apple.MobileSMS" }
        if c.contains("slack") { return "com.tinyspeck.slackmacgap" }
        return nil
    }
}
