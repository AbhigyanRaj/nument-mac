import OmiFoundation
import SwiftUI

// The locked moment in the Omi panel: a Premium feature was asked for on Free.
//
// API for the core side (all on `PanelModel`, main actor):
//
//   panel.model.showLocked(feature: Entitlements.Feature,     // the catalog entry ("web_answers", "whatsapp"…)
//                          state: LockedState,                // .offer, .requested, .approved(days:), .expired(recap:), .compact
//                          prices: Entitlements.Prices,       // entitlements.prices
//                          studentEligible: Bool,             // entitlements.studentEligible
//                          foundingNumber: Int? = nil)        // entitlements.foundingNumber (shows the ₹99 founding price)
//   panel.model.onRequestPremium = { featureKey in … }        // "Request 7 days" / "Request again": POST /v1/premium/request
//   panel.model.onSeePremium = { … }                          // "See Premium": open Settings → Plan
//
// States:
//   .offer              first time today: "<Feature> is Premium", the reason, price chips, Request 7 days / See Premium
//   .requested          "Requested · we'll email you" with a pulsing dot (the card switches to it by itself on Request)
//   .approved(days: 7)  a light confetti burst and "Premium is on · 7 days" (show it on the next open after approval)
//   .expired(recap:)    "Your Premium week: 14 WhatsApp messages, 9 web answers, 2 long jobs", then Request again.
//                       Keys are feature keys ("whatsapp", "web_answers", "background_jobs"…), values are counts.
//   .compact            a small lock chip for repeats the same day; tapping it opens the full card
//
// `LockedCopy.spokenLine(for:)` is the one calm line Omi can say ("Live web answers are part of Premium. I've put the
// details on your screen."), and `LockedCopy.recapLine(_:)` the expiry recap as a sentence.

/// Which version of the locked card to show.
public enum LockedState: Sendable, Equatable {
    case offer
    case requested
    case approved(days: Int)
    case expired(recap: [String: Int])
    case compact
}

/// Everything the locked card shows.
public struct LockedInfo: Sendable, Equatable {
    public var feature: Entitlements.Feature
    public var state: LockedState
    public var prices: Entitlements.Prices
    public var studentEligible: Bool
    public var foundingNumber: Int?
    public init(feature: Entitlements.Feature, state: LockedState, prices: Entitlements.Prices = .init(),
                studentEligible: Bool = false, foundingNumber: Int? = nil) {
        self.feature = feature; self.state = state; self.prices = prices
        self.studentEligible = studentEligible; self.foundingNumber = foundingNumber
    }
}

public extension PanelModel {
    /// Shows the locked card (or its compact chip) for `feature`.
    func showLocked(feature: Entitlements.Feature, state: LockedState, prices: Entitlements.Prices = .init(),
                    studentEligible: Bool = false, foundingNumber: Int? = nil) {
        self.state = .locked(LockedInfo(feature: feature, state: state, prices: prices, studentEligible: studentEligible,
                                        foundingNumber: foundingNumber))
    }

    /// Request from the card: flips it to Requested at once, then tells the app.
    internal func requestLocked() {
        guard case .locked(var info) = state else { return }
        let key = info.feature.key
        info.state = .requested
        state = .locked(info)
        onRequestPremium(key)
    }

    /// The compact chip was tapped: open the full card.
    internal func expandLocked() {
        guard case .locked(var info) = state else { return }
        info.state = .offer
        state = .locked(info)
    }
}

// MARK: - Copy

/// Words and symbols for features: lock titles, the cost reason, recap nouns, and an icon per feature key.
public enum LockedCopy {
    /// "Live web answers are Premium", "WhatsApp is Premium".
    public static func title(_ f: Entitlements.Feature) -> String { subject(f) + " Premium" }

    /// "Live web answers are", "WhatsApp is".
    static func subject(_ f: Entitlements.Feature) -> String {
        titles[f.key] ?? f.title + (plural(f.title) ? " are" : " is")
    }

    /// "Nument is independent and bootstrapped. Every web answer costs us real money, so it lives in Premium."
    public static func reason(_ f: Entitlements.Feature) -> String {
        "Nument is independent and bootstrapped. \(reasons[f.key] ?? "Features like this cost us real money to run"), so it lives in Premium."
    }

    /// The one calm spoken line for the locked moment.
    public static func spokenLine(for f: Entitlements.Feature) -> String {
        "\(subject(f)) part of Premium. I\u{2019}ve put the details on your screen."
    }

    /// "Your Premium week: 14 WhatsApp messages, 9 web answers, 2 long jobs".
    public static func recapLine(_ recap: [String: Int]) -> String {
        let parts = recapItems(recap).map { "\($0.count) \($0.noun)" }
        return parts.isEmpty ? "Your Premium week is over." : "Your Premium week: " + parts.joined(separator: ", ")
    }

    /// Recap entries, biggest first (zeros dropped).
    static func recapItems(_ recap: [String: Int]) -> [(count: Int, noun: String)] {
        recap.filter { $0.value > 0 }
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map { k, v in
                let n = nouns[k] ?? (k.replacingOccurrences(of: "_", with: " "), k.replacingOccurrences(of: "_", with: " "))
                return (v, v == 1 ? n.0 : n.1)
            }
    }

    static func plural(_ title: String) -> Bool {
        guard let last = title.split(separator: " ").last?.lowercased() else { return false }
        return last.hasSuffix("s") && !last.hasSuffix("ss") && last != "whatsapp"
    }

    /// Lock titles that need their own grammar.
    static let titles: [String: String] = [
        "web_answers": "Live web answers are",
        "page_summary": "Page summaries are",
        "email_send": "Sending email is",
        "calendar_create": "Creating events is",
        "files_read": "Reading documents is",
        "files_trash": "Moving files to Trash is",
        "speaker_bargein": "Talking over Omi is",
        "learning": "Learning from you is",
        "proactive": "Morning briefs and nudges are",
        "wake_word": "The \u{201C}Omi\u{201D} wake word is",
    ]

    /// Short, honest cost reasons (no trailing full stop).
    static let reasons: [String: String] = [
        "whatsapp": "WhatsApp runs on paid AI for every message it reads",
        "web_answers": "Every web answer costs us real money",
        "page_summary": "Reading a whole page means one large, paid AI call",
        "screen_vision": "Looking at your screen uses a costly vision model",
        "email_send": "Writing mail you can send takes a stronger, paid model",
        "calendar_create": "Creating events safely takes extra AI checks",
        "files_read": "Reading documents sends long text to paid AI",
        "files_trash": "Deleting by voice runs extra safety checks on every file",
        "polished_dictation": "A full rewrite runs a bigger AI model on every dictation",
        "thinking_model": "The thinking model costs about ten times more per question",
        "app_control": "The Omi cursor looks and thinks at every step, and each step costs us",
        "background_jobs": "Long jobs run many AI steps in a row",
        "mac_scripts": "Scripts are still in beta and each one gets extra AI checks",
        "terminal_changes": "Commands that change things get an extra AI safety check",
        "coding_agents": "Coding jobs run long, paid AI sessions",
        "proactive": "Briefs and watchers keep working in the background all day",
        "extra_voices": "Natural voices are large models we host and keep improving",
        "wake_word": "Hands-free listening is still in beta and costly to tune",
        "speaker_bargein": "Talking over Omi on speakers is still in beta",
        "learning": "Learning from you runs extra AI after every task",
    ]

    /// Recap nouns (one, many).
    static let nouns: [String: (String, String)] = [
        "whatsapp": ("WhatsApp message", "WhatsApp messages"),
        "web_answers": ("web answer", "web answers"),
        "page_summary": ("page summary", "page summaries"),
        "screen_vision": ("screen look", "screen looks"),
        "email_send": ("email sent", "emails sent"),
        "calendar_create": ("event created", "events created"),
        "files_read": ("document read", "documents read"),
        "files_trash": ("file tidied", "files tidied"),
        "polished_dictation": ("polished dictation", "polished dictations"),
        "thinking_model": ("hard question", "hard questions"),
        "app_control": ("Omi cursor task", "Omi cursor tasks"),
        "background_jobs": ("long job", "long jobs"),
        "mac_scripts": ("Mac script", "Mac scripts"),
        "terminal_changes": ("terminal change", "terminal changes"),
        "coding_agents": ("coding job", "coding jobs"),
        "proactive": ("brief or nudge", "briefs and nudges"),
        "extra_voices": ("reply in a new voice", "replies in a new voice"),
        "wake_word": ("hands-free ask", "hands-free asks"),
        "speaker_bargein": ("interruption", "interruptions"),
        "learning": ("thing learned", "things learned"),
    ]
}

// MARK: - The card

/// The full locked card (one panel layer). `animated: false` shows the settled look at once (snapshots).
struct LockedFeatureCard: View {
    let info: LockedInfo
    var animated = true
    let onRequest: () -> Void
    let onSeePremium: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var morphed = false
    @State private var arrived = false

    private var still: Bool { !animated || reduceMotion }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .top, spacing: 11) {
                LockTile(symbol: tileSymbol, pastel: true, shimmer: !still && isLockedLook, size: 38)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(Paper.ui(13.5, .semibold)).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                    Text(detail).font(Paper.ui(11.5)).foregroundStyle(.secondary).lineSpacing(1.5)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            middle
            actions
        }
        .padding(.horizontal, 13).padding(.top, 13).padding(.bottom, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .topLeading) {
            // No confetti at all under Reduce Motion; a frozen burst only for snapshots.
            if case .approved = info.state, !reduceMotion { ConfettiBurst(animated: animated).allowsHitTesting(false) }
        }
        .offset(x: still || arrived ? 0 : 18)
        .opacity(still || arrived ? 1 : 0)
        .animation(.spring(duration: 0.45, bounce: 0.2), value: info.state)
        .task(id: info.feature.key) {
            guard !still else { return }
            withAnimation(.spring(duration: 0.5, bounce: 0.18)) { arrived = true }
            try? await Task.sleep(for: .milliseconds(520))
            withAnimation(.spring(duration: 0.45, bounce: 0.3)) { morphed = true }
        }
        .accessibilityElement(children: .contain)
    }

    private var isLockedLook: Bool {
        switch info.state { case .offer, .requested, .compact: true; default: false }
    }

    /// The feature's icon first, then the lock (or the state's own symbol).
    private var tileSymbol: String {
        switch info.state {
        case .approved: (still || morphed) ? "lock.open.fill" : "lock.fill"
        case .expired: (still || morphed) ? "hourglass.bottomhalf.filled" : FeatureCopy.icon(info.feature.key)
        default: (still || morphed) ? "lock.fill" : FeatureCopy.icon(info.feature.key)
        }
    }

    private var title: String {
        switch info.state {
        case .approved(let d): "Premium is on \u{00B7} \(d) \(d == 1 ? "day" : "days")"
        case .expired: "Your Premium week"
        default: LockedCopy.title(info.feature)
        }
    }

    private var detail: String {
        switch info.state {
        case .approved: "\(info.feature.title) and everything in Premium are yours. Enjoy it, and tell us what you think."
        case .expired: "You\u{2019}re back on Free, and everything you made is still here."
        default: LockedCopy.reason(info.feature)
        }
    }

    @ViewBuilder private var middle: some View {
        switch info.state {
        case .offer, .requested, .compact:
            FlowLayout(spacing: 5, lineSpacing: 5) {
                if info.foundingNumber != nil {
                    LockedPriceChip(text: "Founding \(Rupees.string(info.prices.foundingMonthly))/month" + gst, highlight: true)
                } else {
                    LockedPriceChip(text: "\(Rupees.string(info.prices.premiumMonthly))/month" + gst)
                    LockedPriceChip(text: "Student \(Rupees.string(info.prices.studentMonthly))", highlight: info.studentEligible)
                    LockedPriceChip(text: "Yearly \(Rupees.string(info.prices.premiumYearly))")
                }
            }
        case .approved:
            EmptyView()
        case .expired(let recap):
            RecapStats(items: Array(LockedCopy.recapItems(recap).prefix(3)))
                .accessibilityLabel(LockedCopy.recapLine(recap))
        }
    }

    private var gst: String { info.prices.gst == "extra" ? " + GST" : "" }

    @ViewBuilder private var actions: some View {
        HStack(spacing: 6) {
            if case .approved(let d) = info.state {
                // The countdown badge.
                HStack(spacing: 5) {
                    Image(systemName: "calendar").font(.system(size: 9.5, weight: .semibold))
                    Text("\(d) \(d == 1 ? "day" : "days") left").font(Paper.ui(11, .medium)).monospacedDigit()
                }
                .foregroundStyle(OmiColor.green)
                .padding(.horizontal, 9).frame(height: 22)
                .background(OmiColor.green.opacity(0.14), in: Capsule())
            }
            Spacer(minLength: 0)
            Button("See Premium", action: onSeePremium).buttonStyle(FillChipStyle())
            switch info.state {
            case .offer, .compact:
                Button("Request 7 days", action: onRequest).buttonStyle(PrimaryPillStyle()).keyboardShortcut(.defaultAction)
                    .transition(.blurRise(distance: 4, blur: 2))
            case .requested:
                HStack(spacing: 7) {
                    PulsingDot(color: Paper.accent, size: 6)
                    Text("Requested \u{00B7} we\u{2019}ll email you").font(Paper.ui(11.5, .medium)).foregroundStyle(.primary)
                }
                .padding(.horizontal, 10).frame(height: 24)
                .background(Paper.accent.opacity(0.12), in: Capsule())
                .transition(.blurRise(distance: 4, blur: 2))
            case .approved:
                EmptyView()
            case .expired:
                Button("Request again", action: onRequest).buttonStyle(PrimaryPillStyle()).keyboardShortcut(.defaultAction)
            }
        }
    }
}

/// The compact lock chip (repeat asks): tapping it opens the full card.
struct LockedChip: View {
    let info: LockedInfo
    let onOpen: () -> Void
    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 7) {
                LockTile(symbol: "lock.fill", pastel: true, shimmer: false, size: 20)
                Text(LockedCopy.title(info.feature)).font(Paper.ui(11.5, .medium)).foregroundStyle(.primary).lineLimit(1)
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
            }
            .padding(.leading, 5).padding(.trailing, 11).frame(height: 30)
            .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
        .accessibilityHint("Shows why, and how to get it")
    }
}

/// A rounded tile with a pastel gradient and the given symbol; `shimmer` sweeps a soft light across it.
struct LockTile: View {
    let symbol: String
    var pastel = true
    var shimmer = false
    var size: CGFloat = 38
    @State private var sweep: CGFloat = -1

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.3, style: .continuous)
        Image(systemName: symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(Color(hex: 0x3A3F5C))
            .contentTransition(.symbolEffect(.replace.downUp))
            .frame(width: size, height: size)
            .background(LinearGradient(colors: [Color(hex: 0xC9D5FE), Color(hex: 0xF7D3DE), Color(hex: 0xFCE7B2)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing), in: shape)
            .overlay {
                if shimmer {
                    GeometryReader { g in
                        LinearGradient(colors: [.white.opacity(0), .white.opacity(0.75), .white.opacity(0)],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: g.size.width * 0.55)
                            .rotationEffect(.degrees(20))
                            .offset(x: g.size.width * sweep)
                    }
                    .clipShape(shape)
                    .blendMode(.plusLighter)
                    .allowsHitTesting(false)
                }
            }
            .overlay(shape.strokeBorder(Color.white.opacity(0.55), lineWidth: 1))
            .shadow(color: Color(hex: 0xA5BBFC).opacity(0.45), radius: 6, y: 2)
            .onAppear {
                guard shimmer else { return }
                withAnimation(.easeInOut(duration: 1.5).delay(0.55).repeatCount(2, autoreverses: false)) { sweep = 1.4 }
            }
            .accessibilityHidden(true)
    }
}

struct LockedPriceChip: View {
    let text: String
    var highlight = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        Text(text).font(Paper.ui(10.5, highlight ? .semibold : .medium))
            .foregroundStyle(highlight ? AnyShapeStyle(Paper.accent) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 8).frame(height: 20)
            .background(highlight ? Paper.accent.opacity(scheme == .dark ? 0.22 : 0.10)
                                  : Color.primary.opacity(scheme == .dark ? 0.08 : 0.045), in: Capsule())
            .overlay(Capsule().strokeBorder(highlight ? Paper.accent.opacity(0.22) : Color.primary.opacity(0.06), lineWidth: 1))
    }
}

/// The expiry recap: up to three big numbers with their nouns.
struct RecapStats: View {
    let items: [(count: Int, noun: String)]
    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(item.count)").font(Paper.title(24)).monospacedDigit().foregroundStyle(.primary)
                    Text(item.noun).font(Paper.ui(10.5)).foregroundStyle(.secondary).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, i == 0 ? 0 : 10)
                .overlay(alignment: .leading) {
                    if i > 0 { Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 1).padding(.vertical, 4) }
                }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

/// A light, one-shot confetti burst from the tile (pastel bits, about 1.6 s). Frozen mid-burst when not animated.
struct ConfettiBurst: View {
    var animated = true
    @State private var start = Date()
    @State private var finished = false
    static let duration = 1.5

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !animated || finished)) { tl in
            let t = finished ? Self.duration : (animated ? tl.date.timeIntervalSince(start) : 0.42)
            Canvas(rendersAsynchronously: false) { ctx, size in
                guard t < Self.duration else { return }
                Self.draw(ctx, size: size, t: t)
            }
        }
        .frame(height: 150)
        .task {
            // Stop the clock once the burst is over: no idle 60 fps redraws.
            guard animated else { return }
            try? await Task.sleep(for: .seconds(Self.duration))
            finished = true
        }
        .accessibilityHidden(true)
    }

    static let colors: [Color] = [Color(hex: 0xA5BBFC), Color(hex: 0xF5BDBD), Color(hex: 0xFAD966), Color(hex: 0x9FD8A8),
                                  Color(hex: 0x78C2F5), Color(hex: 0xC9B8F0)]

    static func draw(_ ctx: GraphicsContext, size: CGSize, t: Double) {
        // From the tile's centre, all around it, in two loose rings; drifts down a little and fades.
        let origin = CGPoint(x: 13 + 19, y: 13 + 19)
        let fade = 1 - TK.lin(t, 0.7, duration)
        let pop = TK.out(t, 0, 0.12)
        for i in 0..<30 {
            // A fixed spread per bit (no randomness, so frames are repeatable).
            let jitter = sin(Double(i) * 12.9898) * 0.25
            let a = Double(i) * (2 * Double.pi / 30) + jitter
            let outer = i % 2 == 0
            let speed = (outer ? 62 : 34) + 22 * (0.5 + 0.5 * sin(Double(i) * 78.233))
            let k = 1 - pow(1 - min(1, t / 0.9), 3)
            let x = origin.x + CGFloat(cos(a) * speed * k * 1.35)
            let y = origin.y + CGFloat(sin(a) * speed * k * 0.85) + CGFloat(22 * t * t)
            var c = ctx
            c.opacity = fade * pop
            c.translateBy(x: x, y: y)
            c.rotate(by: .radians(Double(i) + t * (3 + Double(i % 4))))
            let color = colors[i % colors.count]
            if i % 3 == 0 {
                c.fill(Path(ellipseIn: CGRect(x: -2.2, y: -2.2, width: 4.4, height: 4.4)), with: .color(color))
            } else {
                c.fill(Path(roundedRect: CGRect(x: -3.5, y: -1.6, width: 7, height: 3.2), cornerRadius: 1.2), with: .color(color))
            }
        }
    }
}
