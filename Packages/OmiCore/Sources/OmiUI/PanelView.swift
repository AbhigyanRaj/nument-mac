import AppKit
import Observation
import OmiFoundation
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
    /// A Premium feature asked for on Free (or its request, approval, expiry). See LockedFeatureCard.swift.
    case locked(LockedInfo)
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
    /// The app the owner was in when Omi opened (bundle id): its icon leads the listening pill.
    public var frontApp: String?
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

    /// Locked card: "Request 7 days" / "Request again", with the feature key (the card shows Requested by itself).
    public var onRequestPremium: (String) -> Void = { _ in }
    /// Locked card: "See Premium" (open Settings → Plan).
    public var onSeePremium: () -> Void = {}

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

/// The Omi island (Paper): small separate layers under the menu-bar icon, never a big card. A pill while you
/// talk (front app, voice bars, your words), your exact words while Omi thinks, then the reply, the result and
/// chips as their own layers, all sharing one right edge. Night glass on a dark Mac, white glass on a light one.
public struct PanelView: View {
    @Bindable var model: PanelModel
    @FocusState private var typing: Bool
    @State private var copied = false
    @Namespace private var glass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    public init(model: PanelModel) { self.model = model }

    public static let width: CGFloat = 316
    static let pad: CGFloat = 13

    /// Island morph: spring, 460 ms open / 300 ms close.
    static let open = Animation.spring(duration: 0.46, bounce: 0.16)
    static let close = Animation.spring(duration: 0.30, bounce: 0)

    public var body: some View {
        GlassEffectContainer(spacing: 2) {
            VStack(alignment: .trailing, spacing: 6) {
                if model.chip {
                    liveChip
                } else {
                    layers
                }
            }
            .frame(width: Self.width, alignment: .topTrailing)
        }
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(ink.0, ink.1, ink.2)
        .tint(Paper.accent)
        .scaleEffect(model.presented || reduceMotion ? 1 : 0.4, anchor: .topTrailing)
        .opacity(model.presented ? 1 : 0)
        .blur(radius: model.presented || reduceMotion ? 0 : 8)
        .animation(motion, value: shapeKey)
        .animation(model.presented ? open : close, value: model.presented)
        .animation(motion, value: model.chip)
        .animation(motion, value: model.followUp)
        .animation(motion, value: model.speaking)
        .animation(motion, value: model.result)
    }

    private var dark: Bool { scheme == .dark }
    private var ink: (Color, Color, Color) {
        dark ? (Paper.nightInk, Paper.nightInk2, Paper.nightInk2.opacity(0.75))
            : (Color(hex: 0x1F1F1F), Color(hex: 0x6B6B6B), Color(hex: 0x6B6B6B).opacity(0.75))
    }
    private var open: Animation { reduceMotion ? .easeOut(duration: 0.2) : Self.open }
    private var close: Animation { reduceMotion ? .easeIn(duration: 0.18) : Self.close }
    private var motion: Animation { reduceMotion ? .easeInOut(duration: 0.18) : Self.open }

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
        case .locked(let l): "locked-" + l.feature.key + (l.state == .compact ? "-chip" : "")
        }
    }

    // MARK: layers per state

    @ViewBuilder private var layers: some View {
        switch model.state {
        case .idle(let greeting, let recent, let suggestions, let loops):
            askPill
            if !suggestions.isEmpty || !greeting.isEmpty {
                layer("main", order: 1) {
                    VStack(alignment: .leading, spacing: 9) {
                        Text(greeting).font(Paper.ui(12)).foregroundStyle(.secondary)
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
                    .padding(.horizontal, Self.pad).padding(.vertical, 11)
                }
            }

        case .listening(let final, let interim):
            earlierLayers
            listeningPill(final, interim)

        case .thinking(let said):
            earlierLayers
            heardLayer(said)

        case .answer(let said, let reply, let details):
            earlierLayers
            if !said.isEmpty { saidCapsule(said) }
            layer("main", order: 1) {
                VStack(alignment: .leading, spacing: 6) {
                    replyText(reply)
                    if let details, !details.isEmpty {
                        Text(details).font(Paper.ui(12.5)).foregroundStyle(.secondary).lineSpacing(2.5)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, Self.pad).padding(.vertical, 10)
            }
            if let r = model.result { resultLayer(r) }
            chipRow(order: 3) {
                ForEach(chipActions) { a in
                    layerChip(a.label, id: "act-" + a.id) { model.onResultAction(a.id) }
                }
                if model.result == nil {
                    layerChip(copied ? "Copied" : "Copy", symbol: copied ? "checkmark" : "doc.on.doc", id: "copy") {
                        copy(details.map { reply + "\n\n" + $0 } ?? reply)
                    }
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
                .padding(.horizontal, Self.pad).padding(.vertical, 6)
            }
            hintPill(id: "status") {
                hintKey("\u{2318}."); hint("to stop")
                if !footer.isEmpty { hint("\u{00B7} " + footer) }
            }

        case .confirm(let c):
            confirmLayer(c)

        case .done(let summary, let steps, let undo, let cost):
            layer("main", order: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 13)).foregroundStyle(OmiColor.green)
                    replyText(summary)
                }
                .padding(.horizontal, Self.pad).padding(.vertical, 10)
            }
            if let r = model.result {
                resultLayer(r)
            } else if steps.count > 1 {
                layer("result", order: 2) {
                    VStack(alignment: .leading, spacing: 0) { ForEach(steps) { StepRow(step: $0) } }
                        .padding(.horizontal, Self.pad).padding(.vertical, 5)
                }
            }
            if undo != nil || cost != nil || !(model.result?.actions.isEmpty ?? true) {
                chipRow(order: 3) {
                    if let cost { hint(cost).padding(.trailing, 4) }
                    ForEach(model.result?.actions ?? []) { a in
                        layerChip(a.label, id: "act-" + a.id) { model.onResultAction(a.id) }
                    }
                    if let undo { layerChip(undo, symbol: "arrow.uturn.backward", id: "undo", action: model.onUndo) }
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
                            layerChip(o, id: "opt-\(i)") { model.onOption(i) }
                        }
                    }
                }
            }
            statusPill

        case .choice(let question, let options):
            layer("main", order: 1) {
                Text(question).font(Paper.ui(13.5, .medium)).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Self.pad).padding(.vertical, 10)
            }
            FlowLayout(spacing: 6, lineSpacing: 6, alignment: .trailing) {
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
                        Text("Closest I can do").font(Paper.ui(11)).foregroundStyle(.secondary)
                        Text(alt).font(Paper.ui(12.5)).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, Self.pad).padding(.vertical, 10)
                }
            }
            statusPill

        case .permission(let title, let why):
            noticeLayer(symbol: "lock.fill", tint: .secondary, title: title, detail: why)
            chipRow(order: 2) {
                Button("Open Settings", action: model.onPrimary).buttonStyle(PrimaryPillStyle()).keyboardShortcut(.defaultAction)
            }

        case .offline(let abilities):
            noticeLayer(symbol: "wifi.slash", tint: .secondary, title: "You\u{2019}re offline.", detail: "")
            if !abilities.isEmpty {
                layer("result", order: 2) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("I can still").font(Paper.ui(11)).foregroundStyle(.secondary)
                        ForEach(abilities, id: \.self) { a in
                            Label { Text(a).font(Paper.ui(12.5)) } icon: {
                                Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, Self.pad).padding(.vertical, 10)
                }
            }

        case .card(let c):
            cardLayers(c)

        case .locked(let info):
            if info.state == .compact {
                layer("said", order: 0, shape: Capsule()) {
                    LockedChip(info: info) { model.expandLocked() }
                }
            } else {
                layer("main", order: 1) {
                    LockedFeatureCard(info: info, onRequest: { model.requestLocked() }, onSeePremium: model.onSeePremium)
                }
            }
            statusPill
        }
    }

    // MARK: the pill, the heard layer, what you said

    private var askPill: some View {
        layer("said", order: 0, shape: Capsule()) {
            HStack(spacing: 9) {
                PanelBars(level: 0, live: false, count: 5).frame(height: 14)
                TextField("Ask anything, or tap \u{2325}", text: $model.typed)
                    .textFieldStyle(.plain).font(Paper.ui(13)).focused($typing)
                    .onSubmit(submitTyped)
                if model.typed.trimmingCharacters(in: .whitespaces).isEmpty {
                    Button(action: model.onOpenSettings) {
                        Image(systemName: "gearshape").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                            .frame(width: 24, height: 24).contentShape(Circle())
                    }
                    .buttonStyle(HoverCircleStyle()).help("Settings").accessibilityLabel("Settings")
                } else {
                    Button(action: submitTyped) {
                        Image(systemName: "arrow.up").font(.system(size: 11, weight: .bold))
                            .foregroundStyle(dark ? Paper.night : .white)
                            .frame(width: 22, height: 22)
                            .background(dark ? Paper.nightInk : Paper.button, in: Circle())
                    }
                    .buttonStyle(.plain).accessibilityLabel("Send")
                }
            }
            .padding(.leading, 14).padding(.trailing, 7).frame(height: 38)
            .background(Capsule().strokeBorder(Paper.accent.opacity(typing ? 0.6 : 0), lineWidth: 1))
            .animation(.easeOut(duration: 0.15), value: typing)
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
            HStack(spacing: 9) {
                if let app = model.frontApp {
                    AppIcon(app, size: 20, fallback: ("app.fill", OmiColor.gray))
                }
                PanelBars(level: model.level, live: true)
                LiveWords(final: final, interim: interim)
            }
            .padding(.leading, model.frontApp == nil ? 14 : 9).padding(.trailing, 15).frame(height: 38)
        }
    }

    private func heardLayer(_ said: String) -> some View {
        layer("said", order: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Heard").font(Paper.ui(11)).foregroundStyle(.secondary)
                Text(said.isEmpty ? "\u{2026}" : said).font(Paper.ui(13, .medium)).foregroundStyle(.primary)
                    .lineSpacing(2).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                ShimmerLine().padding(.top, 9)
            }
            .padding(.horizontal, 14).padding(.top, 11).padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The owner's words as a small quiet capsule above the reply.
    private func saidCapsule(_ said: String) -> some View {
        layer("said", order: 0, shape: Capsule()) {
            Text(said).font(Paper.ui(11.5)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                .padding(.horizontal, 11).frame(height: 25)
                .textSelection(.enabled)
        }
    }

    /// The previous exchange, dimmed to 60%.
    @ViewBuilder private var earlierLayers: some View {
        ForEach(model.earlier) { e in
            VStack(alignment: .leading, spacing: 3) {
                if !e.said.isEmpty { Text(e.said).font(Paper.ui(11)).foregroundStyle(.secondary).lineLimit(1) }
                Text(e.reply).font(Paper.ui(12.5, .medium)).foregroundStyle(.primary).lineLimit(2)
            }
            .padding(.horizontal, Self.pad).padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .paperLayer(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .glassEffectID("earlier-\(e.id)", in: glass)
            .opacity(0.6)
            .transition(.opacity)
        }
    }

    private func replyText(_ reply: String) -> some View {
        let short = reply.count <= 140
        return Text(reply)
            .font(Paper.ui(short ? 14 : 13, short ? .medium : .regular))
            .lineSpacing(short ? 1.5 : 3)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentTransition(.opacity)
    }

    // MARK: result, confirm, notices, cards

    private func resultLayer(_ r: PanelResult) -> some View {
        layer("result", order: 2) {
            HStack(spacing: 10) {
                ResultArtwork(result: r, size: 34, corner: 7)
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.title).font(Paper.ui(12.5, .medium)).foregroundStyle(.primary).lineLimit(1)
                    if !subtitle(r).isEmpty { Text(subtitle(r)).font(Paper.ui(11)).foregroundStyle(.secondary).lineLimit(1) }
                }
                Spacer(minLength: 8)
                if let a = inlineAction(r) {
                    Button(a.label) { model.onResultAction(a.id) }.buttonStyle(FillChipStyle()).padding(.trailing, 4)
                }
                if r.kind == .media {
                    Button { model.onResultAction("playpause") } label: {
                        Image(systemName: r.playing ? "pause.fill" : "play.fill").font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary).frame(width: 28, height: 28).contentShape(Circle())
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .buttonStyle(HoverCircleStyle()).accessibilityLabel(r.playing ? "Pause" : "Play")
                }
            }
            .padding(8)
        }
    }

    /// A single action on an event or message sits inside its row ("Join"); others are chips under it.
    private func inlineAction(_ r: PanelResult) -> CardInfo.Action? {
        (r.kind == .event || r.kind == .message) && r.actions.count == 1 ? r.actions.first : nil
    }

    private var chipActions: [CardInfo.Action] {
        guard let r = model.result, inlineAction(r) == nil else { return [] }
        return r.actions
    }

    /// "Anuv Jain · Spotify": a song's artist and the app playing it.
    private func subtitle(_ r: PanelResult) -> String {
        guard r.kind == .media else { return r.subtitle }
        let app: String? = switch r.appBundleID ?? (r.kind == .media ? "com.spotify.client" : nil) {
        case "com.spotify.client": "Spotify"
        case "com.apple.Music": "Music"
        case "net.whatsapp.WhatsApp": "WhatsApp"
        case "com.apple.iCal": "Calendar"
        case "com.apple.finder": "Finder"
        default: nil
        }
        if let app, !r.subtitle.localizedCaseInsensitiveContains(app) {
            return r.subtitle.isEmpty ? app : r.subtitle + " \u{00B7} " + app
        }
        return r.subtitle
    }

    private func confirmLayer(_ c: ConfirmInfo) -> some View {
        let recipientKeys: Set<String> = ["to", "recipient", "contact", "chat", "person", "who"]
        let recipient = c.fields.first { recipientKeys.contains($0.0.lowercased()) }
        let others = c.fields.filter { f in recipient.map { $0.0 != f.0 } ?? true }
        let channel = c.badge.replacingOccurrences(of: " · needs OK", with: "")
        return layer("main", order: 1) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    if let app = GlyphIcon.channelApp(channel) { AppIcon(app, size: 13) }
                    Text(recipient.map { channel + " \u{00B7} " + $0.1 } ?? channel)
                        .font(Paper.ui(11)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                    if c.critical { Image(systemName: "exclamationmark.shield.fill").font(.system(size: 11)).foregroundStyle(OmiColor.red) }
                }
                if recipient == nil || c.bodyText.isEmpty {
                    Text(c.question).font(Paper.ui(13, .medium)).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !c.bodyText.isEmpty {
                    Text(c.bodyText).font(Paper.ui(13)).foregroundStyle(.primary).lineSpacing(4)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !others.isEmpty || c.attachment != nil {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(others.enumerated()), id: \.offset) { _, f in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(f.0).font(Paper.ui(11)).foregroundStyle(.secondary).frame(width: 58, alignment: .leading)
                                Text(f.1).font(Paper.ui(11.5)).foregroundStyle(.primary).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if let a = c.attachment {
                            Label(a, systemImage: "paperclip").font(Paper.ui(11)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, 2)
                }
                HStack(spacing: 6) {
                    if !c.critical {
                        Text("Say \u{201C}\(c.primary.lowercased())\u{201D}").font(Paper.ui(11)).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 4)
                    Button("Cancel", action: model.onCancel).keyboardShortcut(.cancelAction)
                        .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
                    Button("Edit", action: model.onEdit).buttonStyle(FillChipStyle())
                    Button(c.primary, action: model.onPrimary)
                        .buttonStyle(PrimaryPillStyle(destructive: c.critical)).keyboardShortcut(.defaultAction)
                }
                .padding(.top, 4)
            }
            .padding(.horizontal, Self.pad).padding(.top, 11).padding(.bottom, 10)
        }
    }

    private func noticeLayer(symbol: String, tint: some ShapeStyle, title: String, detail: String) -> some View {
        layer("main", order: 1) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(tint)
                    .frame(width: 18).padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(Paper.ui(13, .medium)).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    if !detail.isEmpty {
                        Text(detail).font(Paper.ui(12)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Self.pad).padding(.vertical, 11)
        }
    }

    @ViewBuilder private func cardLayers(_ c: CardInfo) -> some View {
        layer("main", order: 1) {
            VStack(alignment: .leading, spacing: 3) {
                Text(c.badge).font(Paper.ui(11)).foregroundStyle(.secondary)
                Text(c.title).font(Paper.ui(14, .medium)).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Self.pad).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        if !c.rows.isEmpty {
            layer("result", order: 2) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(c.rows.enumerated()), id: \.element.id) { i, r in
                        if i > 0 { Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5).padding(.leading, 38) }
                        HStack(spacing: 10) {
                            GlyphIcon(glyph: r.glyph, size: 28)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(r.text).font(Paper.ui(12.5, .medium)).foregroundStyle(.primary).lineLimit(2)
                                if let d = r.detail { Text(d).font(Paper.ui(11)).foregroundStyle(.secondary).lineLimit(1) }
                            }
                            Spacer(minLength: 6)
                            ForEach(r.actions) { a in
                                Button(a.label) { model.onCardAction(a.id, r.id) }.buttonStyle(FillChipStyle())
                            }
                        }
                        .padding(.vertical, 7)
                    }
                }
                .padding(.horizontal, 9).padding(.vertical, 2)
            }
        }
        if !c.actions.isEmpty {
            chipRow(order: 3) {
                ForEach(c.actions.filter { !$0.primary }) { a in
                    layerChip(a.label, id: "act-" + a.id) { model.onCardAction(a.id, nil) }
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
            HStack(spacing: 7) {
                if let r {
                    ResultArtwork(result: r, size: 18, corner: 4)
                } else {
                    Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 16, height: 16).background(OmiColor.green, in: Circle())
                }
                Text(label).font(Paper.ui(11.5, .medium)).foregroundStyle(.primary).lineLimit(1)
            }
            .padding(.leading, 6).padding(.trailing, 11).frame(height: 28)
        }
    }

    /// Speaking / follow-up hint under an answer.
    @ViewBuilder private var statusPill: some View {
        if model.speaking, !model.followUp {
            hintPill(id: "status") {
                Image(systemName: "waveform").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
                hint("Say \u{201C}stop\u{201D} or tap"); hintKey("\u{2325}")
            }
        } else if model.followUp {
            hintPill(id: "status") {
                PanelBars(level: model.level, live: true, count: 5).frame(height: 11)
                hint("Listening"); hintKey("esc")
            }
        }
    }

    private func hintPill<C: View>(id: String, @ViewBuilder _ content: () -> C) -> some View {
        layer(id, order: 4, shape: Capsule()) {
            HStack(spacing: 5) { content() }
                .padding(.horizontal, 10).frame(height: 24)
        }
    }

    // MARK: building blocks

    /// One layer. `order` staggers its arrival (60 ms apart, 12 pt rise + 4 pt blur).
    private func layer<C: View, S: InsettableShape>(_ id: String, order: Int, shape: S, @ViewBuilder _ content: () -> C) -> some View {
        content()
            .id(shapeKey)                       // content fades in once the glass has its new shape
            .transition(.opacity.animation(.easeOut(duration: 0.2).delay(reduceMotion ? 0 : 0.12)))
            .paperLayer(shape)
            .glassEffectID(id, in: glass)
            .transition(layerTransition(order: order))
    }

    private func layer<C: View>(_ id: String, order: Int, @ViewBuilder _ content: () -> C) -> some View {
        layer(id, order: order, shape: RoundedRectangle(cornerRadius: 16, style: .continuous), content)
            .frame(maxWidth: .infinity)
    }

    private func layerTransition(order: Int) -> AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: AnyTransition.blurRise().animation(Self.open.delay(Double(order) * 0.06)),
            removal: .opacity.animation(.easeOut(duration: 0.14)))
    }

    /// Action chips: each its own small layer, trailing-aligned.
    private func chipRow<C: View>(order: Int, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 6) { content() }
            .transition(layerTransition(order: order))
    }

    private func layerChip(_ title: String, symbol: String? = nil, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let symbol { Image(systemName: symbol).font(.system(size: 9.5, weight: .semibold)) }
                Text(title).font(Paper.ui(12))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 10).frame(height: 24)
            .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
        .paperLayer(Capsule(), interactive: true)
        .glassEffectID(id, in: glass)
    }

    private func listRow(glyph: String, _ text: String, trailing: String?) -> some View {
        HStack(spacing: 9) {
            GlyphIcon(glyph: glyph, size: 18)
            Text(text).font(Paper.ui(12.5)).foregroundStyle(.primary).lineLimit(1)
            Spacer(minLength: 6)
            if let trailing { Text(trailing).font(Paper.ui(11)).foregroundStyle(.tertiary).monospacedDigit() }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
    }

    private func hint(_ t: String) -> some View { Text(t).font(Paper.ui(11)).foregroundStyle(.secondary).lineLimit(1) }

    private func hintKey(_ t: String) -> some View {
        Text(t).font(Paper.ui(10, .medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 4).frame(minWidth: 16, minHeight: 15)
            .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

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

// MARK: - Surface

extension View {
    /// A Paper layer: night glass (#201F28 at 86% over Liquid Glass, white 8% hairline) on a dark Mac, white glass
    /// (82%, black 6% hairline) on a light one. Solid under Reduce Transparency.
    func paperLayer<S: InsettableShape>(_ shape: S, interactive: Bool = false) -> some View {
        modifier(PaperLayer(shape: shape, interactive: interactive))
    }
}

struct PaperLayer<S: InsettableShape>: ViewModifier {
    let shape: S
    let interactive: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    static var opaque: Bool { ProcessInfo.processInfo.environment["OMI_GLASS_STYLE"] == "opaque" }

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let solid = reduceTransparency || Self.opaque
        let fill = dark ? Paper.nightLayer.opacity(solid ? 1 : 0.86) : Color.white.opacity(solid ? 1 : 0.82)
        let line = dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
        let body = content
            .background(fill, in: shape)
            .overlay(shape.strokeBorder(line, lineWidth: 1))
            .background(shape.fill(Color.black.opacity(0.001))
                .shadow(color: dark ? .black.opacity(0.30) : Color(hex: 0x0F172A).opacity(0.10), radius: 15, y: 10))
        if solid {
            body
        } else {
            body.glassEffect(Glass.regular.interactive(interactive), in: shape)
        }
    }
}

// MARK: - Pieces

/// The live words: final words in ink, the interim tail in grey, each new word blur-rising in (360 ms).
/// Long utterances keep their latest words visible; older ones fade out at the leading edge.
struct LiveWords: View {
    let final: String
    let interim: String
    @State private var ideal: CGFloat = 0
    @State private var shown: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let f = final.split(separator: " ").map(String.init)
        let i = interim.split(separator: " ").map(String.init)
        let words = f.map { ($0, true) } + i.map { ($0, false) }
        Group {
            if words.isEmpty {
                Text("Listening").font(Paper.ui(13)).foregroundStyle(.secondary).transition(.opacity)
            } else {
                TailFit {
                    HStack(spacing: 3.4) {
                        ForEach(words.indices, id: \.self) { k in
                            Text(words[k].0)
                                .foregroundStyle(words[k].1 ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                                .transition(reduceMotion ? .opacity : .blurRise(distance: 6, blur: 4))
                        }
                    }
                    .font(Paper.ui(13))
                    .fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { ideal = $0 }
                    .animation(.easeOut(duration: 0.36), value: words.count)
                    .animation(.easeOut(duration: 0.3), value: f.count)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shown = $0 }
                .clipped()
                .mask {
                    LinearGradient(stops: [.init(color: .black.opacity(ideal > shown + 0.5 ? 0 : 1), location: 0),
                                           .init(color: .black, location: ideal > shown + 0.5 ? 0.14 : 0)],
                                   startPoint: .leading, endPoint: .trailing)
                }
            }
        }
        .accessibilityElement().accessibilityLabel(words.map(\.0).joined(separator: " "))
    }
}

/// Sizes to its child's ideal width (or the space offered, if less) and pins the child's trailing edge.
struct TailFit: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let s = subviews.first else { return .zero }
        let ideal = s.sizeThatFits(.unspecified)
        return CGSize(width: min(ideal.width, proposal.width ?? ideal.width), height: ideal.height)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let s = subviews.first else { return }
        let ideal = s.sizeThatFits(.unspecified)
        s.place(at: CGPoint(x: bounds.maxX - ideal.width, y: bounds.minY), anchor: .topLeading, proposal: ProposedViewSize(ideal))
    }
}

/// Voice bars: thin bars in the text colour. Idle breathing, reacting to the mic while live; static under
/// Reduce Motion. States cross-fade (300 ms).
struct PanelBars: View {
    let level: Double
    var live: Bool
    var count = 9
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let base: [Double] = [0.35, 0.7, 0.5, 0.88, 0.45, 0.75, 0.4, 0.62, 0.3]

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { ctx in
            let t = reduceMotion ? 0 : ctx.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(0..<count, id: \.self) { i in
                    let b = Self.base[i % Self.base.count]
                    let breathe = 0.55 + 0.12 * sin(t * 1.5 + Double(i) * 0.8)
                    let wobble = 0.65 + 0.35 * sin(t * (6.5 + Double(i) * 0.9) + Double(i) * 1.7)
                    let energy = 0.3 + 0.7 * min(1, level)
                    Capsule().fill(.primary)
                        .frame(width: 2.5, height: max(2.5, 16 * b * (live ? energy * wobble : breathe)))
                        .opacity(0.9)
                }
            }
            .frame(height: 16)
        }
        .animation(.easeOut(duration: 0.3), value: live)
        .accessibilityHidden(true)
    }
}

/// The 1 px line that shimmers while Omi thinks.
struct ShimmerLine: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { ctx in
            let p = reduceMotion ? 0.5 : (ctx.date.timeIntervalSinceReferenceDate * 0.55).truncatingRemainder(dividingBy: 1.4) - 0.2
            GeometryReader { g in
                Rectangle().fill(Color.primary.opacity(0.10))
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(LinearGradient(colors: [.clear, Color.primary.opacity(0.7), .clear], startPoint: .leading, endPoint: .trailing))
                            .frame(width: g.size.width * 0.4)
                            .offset(x: g.size.width * p - g.size.width * 0.2)
                    }
                    .clipped()
            }
        }
        .frame(height: 1)
        .accessibilityLabel("Thinking")
    }
}

struct StepRow: View {
    let step: StepItem
    var body: some View {
        HStack(spacing: 9) {
            icon.frame(width: 16, height: 16)
            Text(step.text).font(Paper.ui(12.5)).foregroundStyle(step.status == .pending ? .tertiary : .primary)
                .lineLimit(2)
            Spacer(minLength: 6)
            if let ms = step.ms { Text(ms).font(Paper.ui(11)).monospacedDigit().foregroundStyle(.tertiary) }
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }
    @ViewBuilder var icon: some View {
        switch step.status {
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(OmiColor.green).font(.system(size: 12.5))
        case .running: ProgressView().controlSize(.small).scaleEffect(0.65)
        case .pending: Circle().strokeBorder(Color.primary.opacity(0.25), style: StrokeStyle(lineWidth: 1.2, dash: [2, 2])).frame(width: 12, height: 12)
        case .warning: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(OmiColor.orange).font(.system(size: 12.5))
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(OmiColor.red).font(.system(size: 12.5))
        }
    }
}

/// One ask-user option as its own small layer (number key picks it).
struct ChoiceChip: View {
    let index: Int
    let option: ChoiceOption
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Text("\(index + 1)").font(Paper.ui(10, .medium)).foregroundStyle(.secondary)
                    .frame(width: 16, height: 16).background(Color.primary.opacity(0.1), in: Circle())
                VStack(alignment: .leading, spacing: 0) {
                    Text(option.title).font(Paper.ui(12.5, .medium)).foregroundStyle(.primary)
                    if !option.detail.isEmpty { Text(option.detail).font(Paper.ui(10.5)).foregroundStyle(.secondary) }
                }
            }
            .padding(.leading, 7).padding(.trailing, 12).padding(.vertical, option.detail.isEmpty ? 5 : 5)
            .frame(minHeight: 28)
            .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
        .paperLayer(RoundedRectangle(cornerRadius: option.detail.isEmpty ? 14 : 15, style: .continuous), interactive: true)
        .keyboardShortcut(KeyEquivalent(Character("\(min(index + 1, 9))")), modifiers: [])
    }
}

/// Press: scale 0.975, 80 ms in, 400 ms ease-out-quart out.
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.975 : 1)
            .animation(configuration.isPressed ? .easeOut(duration: 0.08) : Paper.outQuart, value: configuration.isPressed)
    }
}

/// The primary action inside the island: a small inverted pill (light on night glass, ink on white glass).
struct PrimaryPillStyle: ButtonStyle {
    var destructive = false
    func makeBody(configuration: Configuration) -> some View { PillBody(configuration: configuration, destructive: destructive) }
    private struct PillBody: View {
        let configuration: ButtonStyleConfiguration
        let destructive: Bool
        @Environment(\.colorScheme) private var scheme
        @State private var hover = false
        var body: some View {
            let dark = scheme == .dark
            let bg: Color = destructive ? OmiColor.red : (dark ? Paper.nightInk : Paper.button)
            let fg: Color = destructive ? .white : (dark ? Paper.night : .white)
            configuration.label
                .font(Paper.ui(12, .medium))
                .foregroundStyle(fg)
                .padding(.horizontal, 12).frame(height: 24)
                .background(bg.opacity(hover ? 0.92 : 1), in: Capsule())
                .contentShape(Capsule())
                .scaleEffect(configuration.isPressed ? 0.975 : 1)
                .animation(configuration.isPressed ? .easeOut(duration: 0.08) : Paper.outQuart, value: configuration.isPressed)
                .onHover { hover = $0 }
        }
    }
}

/// Quiet chip for buttons inside a layer (Edit, suggestions): a faint fill and hairline.
struct FillChipStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { ChipBody(configuration: configuration) }
    private struct ChipBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.colorScheme) private var scheme
        @State private var hover = false
        var body: some View {
            let dark = scheme == .dark
            configuration.label
                .font(Paper.ui(12))
                .foregroundStyle(.primary)
                .padding(.horizontal, 10).frame(height: 24)
                .background(dark ? Color.white.opacity(hover ? 0.14 : 0.10) : (hover ? Color(hex: 0xEDEDED) : Color(hex: 0xF5F5F5)), in: Capsule())
                .overlay(Capsule().strokeBorder(dark ? Color.white.opacity(0.08) : Color(hex: 0xECECEC), lineWidth: 1))
                .contentShape(Capsule())
                .scaleEffect(configuration.isPressed ? 0.975 : 1)
                .animation(configuration.isPressed ? .easeOut(duration: 0.08) : Paper.outQuart, value: configuration.isPressed)
                .onHover { hover = $0 }
        }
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
    var corner: CGFloat = 7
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
            AppIcon(app, size: size, fallback: (result.symbol, OmiColor.gray))
        } else {
            IconSquare(result.symbol, OmiColor.gray, size: size)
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
            IconSquare(PanelView.symbol(for: g), OmiColor.gray, size: size * 0.86).frame(width: size, height: size)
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
