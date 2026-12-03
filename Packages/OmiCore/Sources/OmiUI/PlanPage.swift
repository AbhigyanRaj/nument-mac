import AppKit
import OmiFoundation
import SwiftUI

// Settings → Plan: the owner's plan and usage, what Free includes, what Premium adds (with prices and Request),
// and the coming-soon features with their teasers.
//
// Wiring (the app's core side), all on `SettingsModel.plan`:
//   plan.entitlements = <parsed /v1/me or /v1/heartbeat `access`>   // default .free
//   plan.today = PlanUsage(used: 1.2, cap: 5)                        // ₹; cap nil = no limit
//   plan.month = PlanUsage(used: 14.5, cap: 60)
//   plan.onRequestPremium = { feature in POST /v1/premium/request {feature} }   // "plan" from this page
//   plan.onWant = { feature in POST /v1/interest {feature} }
//   plan.onSeeAs = { plan in <admin preview: apply `entitlements.previewing(as:)` to the gate; nil = real admin> }
// The page updates optimistically (Requested, We'll let you know) until the next heartbeat confirms.

/// Spend against a cap, in rupees.
public struct PlanUsage: Sendable, Equatable {
    public var used: Double
    /// nil = no limit (admin).
    public var cap: Double?
    /// Optional note under the bar ("Resets at midnight").
    public var note: String?
    public init(used: Double, cap: Double?, note: String? = nil) { self.used = used; self.cap = cap; self.note = note }

    var fraction: Double? { cap.map { $0 > 0 ? min(1, max(0, used / $0)) : 1 } }
}

@MainActor @Observable
public final class PlanModel {
    /// The server's word on the plan. Defaults to Free (the safe default before the first heartbeat).
    public var entitlements: Entitlements = .free {
        didSet {
            if entitlements.request != oldValue.request { requestedNow = false }
            wantedNow.subtract(entitlements.interests)
        }
    }
    public var today: PlanUsage?
    public var month: PlanUsage?
    /// Admin "See the app as": the plan being previewed; nil = the admin's own view.
    public var seeAs: Entitlements.Plan?

    /// Request tapped: the feature key that led here, "plan" from the Plan page.
    public var onRequestPremium: (String) -> Void = { _ in }
    /// "I want this" on a coming-soon feature (its key).
    public var onWant: (String) -> Void = { _ in }
    /// Admin preview changed: the plan to see the app as, nil = back to Admin.
    public var onSeeAs: (Entitlements.Plan?) -> Void = { _ in }

    // View state.
    var expandedTeaser: String?
    var wantedNow: Set<String> = []
    var requestedNow = false

    public init() {}

    /// What the app should behave as: the real entitlements, or the admin's preview.
    public var shown: Entitlements {
        guard entitlements.isAdmin, let seeAs, seeAs != .admin else { return entitlements }
        return entitlements.previewing(as: seeAs)
    }

    func wants(_ key: String) -> Bool { entitlements.interests.contains(key) || wantedNow.contains(key) }

    func want(_ key: String) {
        guard !wants(key) else { return }
        wantedNow.insert(key)
        onWant(key)
    }

    var requestPending: Bool { requestedNow || entitlements.request?.status == .pending }

    func request() {
        requestedNow = true
        onRequestPremium("plan")
    }

    func setSeeAs(_ plan: Entitlements.Plan) {
        seeAs = plan == .admin ? nil : plan
        onSeeAs(seeAs)
    }

    /// Card → sheet with the matched-geometry spring (a plain fade under Reduce Motion).
    func openTeaser(_ key: String) { withAnimation(Self.reduceMotion ? .easeOut(duration: 0.2) : PlanPage.hero) { expandedTeaser = key } }
    func closeTeaser() { withAnimation(Self.reduceMotion ? .easeOut(duration: 0.18) : PlanPage.heroClose) { expandedTeaser = nil } }

    private static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
}

public extension Entitlements {
    /// The same owner seen as another plan (the admin's "See the app as"). Keeps `isAdmin`, so the switch stays.
    func previewing(as plan: Plan, now: Date = Date()) -> Entitlements {
        guard plan != .admin else { return Entitlements.everything.merging(self) }
        var e = self
        e.plan = plan
        let catalog = self.catalog.isEmpty ? FeatureCatalog.all : self.catalog
        e.features = Set(catalog.filter { $0.tier == .free || (plan != .free && $0.tier == .premium) }.map(\.key))
        e.premiumUntil = plan == .free ? nil : now.addingTimeInterval(7 * 86_400 - 60)
        e.studentEligible = plan == .student || studentEligible
        return e
    }

    /// `everything`, keeping this owner's own details (founding number, interests, prices).
    private func merging(_ other: Entitlements) -> Entitlements {
        var e = self
        e.foundingNumber = other.foundingNumber; e.interests = other.interests; e.prices = other.prices
        e.request = other.request; e.premiumTries = other.premiumTries
        if !other.catalog.isEmpty { e.catalog = other.catalog }
        return e
    }

    var catalogOrBuiltIn: [Feature] { catalog.isEmpty ? FeatureCatalog.all : catalog }
}

// MARK: - The page

struct PlanPage: View {
    @Bindable var model: PlanModel
    let space: Namespace.ID

    /// The coming-soon card → sheet spring.
    static let hero = Animation.spring(duration: 0.5, bounce: 0.18)
    static let heroClose = Animation.spring(duration: 0.38, bounce: 0.06)

    var body: some View {
        let e = model.shown
        let catalog = e.catalogOrBuiltIn
        VStack(alignment: .leading, spacing: 14) {
            PlanHero(entitlements: e, today: model.today, month: model.month, previewing: model.seeAs != nil)
            PremiumCard(model: model, entitlements: e, premium: catalog.filter { $0.tier == .premium })
            FreeIncluded(features: catalog.filter { $0.tier == .free })

            HStack(alignment: .firstTextBaseline) {
                SettingsChrome.groupHeader("Coming soon")
                Spacer()
                Text("Tap one to see it. Ask for the ones you want.").font(Paper.ui(11)).foregroundStyle(Paper.ink3)
            }
            .padding(.top, 6)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top), count: 3), spacing: 12) {
                ForEach(catalog.filter { $0.tier == .soon }) { f in
                    ZStack {
                        if model.expandedTeaser != f.key {
                            ComingSoonCard(feature: f, wanted: model.wants(f.key)) { model.openTeaser(f.key) }
                                .matchedGeometryEffect(id: "soon-" + f.key, in: space)
                                .transition(.opacity.animation(.easeOut(duration: 0.12)))
                        } else {
                            Color.clear
                        }
                    }
                    .frame(height: 162)
                }
            }

            if model.entitlements.isAdmin { seeAsCard.padding(.top, 10) }
        }
    }

    /// Admin only, at the bottom: see the app as another plan.
    private var seeAsCard: some View {
        SettingsChrome.card {
            SettingsChrome.row("See the app as", "Admin only. Preview what each plan sees, here and in Omi.", icon: "eye") {
                Picker("", selection: Binding(get: { model.seeAs ?? .admin }, set: { model.setSeeAs($0) })) {
                    ForEach(Entitlements.Plan.allCases, id: \.self) { p in Text(PlanHero.name(p)).tag(p) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 290)
            }
        }
    }
}

/// What Free always includes, as small chips with a check.
struct FreeIncluded: View {
    let features: [Entitlements.Feature]
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Eyebrow("Always free")
                Text("No limits on time, just a daily allowance.").font(Paper.ui(11.5)).foregroundStyle(Paper.ink3)
            }
            FlowLayout(spacing: 7, lineSpacing: 7) {
                ForEach(features) { f in
                    HStack(spacing: 6) {
                        Image(systemName: FeatureCopy.icon(f.key)).font(.system(size: 10, weight: .medium)).foregroundStyle(Paper.ink3)
                        Text(f.title).font(Paper.ui(12)).foregroundStyle(Paper.ink2)
                    }
                    .padding(.horizontal, 10).frame(height: 26)
                    .background(Paper.soft, in: Capsule())
                    .overlay(Capsule().strokeBorder(Paper.hairline, lineWidth: 1))
                    .help(f.blurb)
                }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Paper.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Paper.hairline, lineWidth: 1))
    }
}

// MARK: - Hero: plan, badges, usage

struct PlanHero: View {
    let entitlements: Entitlements
    let today: PlanUsage?
    let month: PlanUsage?
    var previewing = false

    var body: some View {
        let e = entitlements
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Eyebrow(previewing ? "Previewing as" : "Your plan")
                        if previewing { Badge("Preview", tone: .orange) }
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(Self.name(e.plan)).font(Paper.title(32)).tracking(-0.7).foregroundStyle(Paper.ink)
                        if let d = e.daysLeft() {
                            Badge(d == 1 ? "1 day left" : "\(d) days left", tone: d <= 2 ? .orange : .indigo)
                        }
                    }
                    Text(Self.line(e)).font(Paper.ui(12.5)).foregroundStyle(Paper.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if let n = e.foundingNumber { FoundingBadge(number: n) }
            }
            if today != nil || month != nil {
                VStack(spacing: 10) {
                    if let today { UsageBar(label: "Today", usage: today) }
                    if let month { UsageBar(label: "This month", usage: month) }
                }
                .padding(.top, 12)
                .overlay(alignment: .top) { Rectangle().fill(Paper.hairline).frame(height: 1) }
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .topTrailing) {
            if e.isPaidPlan || e.foundingNumber != nil { PastelWash() }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .background(Paper.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Paper.hairline, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    static func name(_ p: Entitlements.Plan) -> String {
        switch p { case .free: "Free"; case .student: "Student"; case .premium: "Premium"; case .admin: "Admin" }
    }

    static func line(_ e: Entitlements) -> String {
        switch e.plan {
        case .free: "Dictation, Omi and your Mac. Free for good."
        case .admin: "Everything Nument can do, with no limits."
        case .premium, .student:
            if let d = e.daysLeft() {
                d == 0 ? "Your Premium week ends today. Then back to Free; you keep everything you made."
                    : "Premium for \(d) more \(d == 1 ? "day" : "days"). Then back to Free; you keep everything you made."
            } else {
                "Everything in Premium."
            }
        }
    }
}

/// A soft pastel glow in the hero's corner for paid and founding owners.
struct PastelWash: View {
    var body: some View {
        // Radial gradients rather than blurred circles: the same softness, no offscreen blur pass.
        Canvas(rendersAsynchronously: false) { ctx, size in
            for (hex, x, y, r, a) in [(UInt32(0xA5BBFC), 0.86, 0.05, 170.0, 0.34), (0xF5BDBD, 0.45, -0.1, 140.0, 0.30),
                                      (0xFAD966, 1.0, 0.75, 130.0, 0.20)] {
                let c = CGPoint(x: size.width * x, y: size.height * y)
                ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                         with: .radialGradient(Gradient(colors: [Color(hex: hex).opacity(a), Color(hex: hex).opacity(0)]),
                                               center: c, startRadius: 0, endRadius: r))
            }
        }
        .frame(width: 360, height: 190)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct UsageBar: View {
    let label: String
    let usage: PlanUsage

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Text(label).font(Paper.ui(12.5)).foregroundStyle(Paper.ink2).frame(width: 82, alignment: .leading)
            if let f = usage.fraction {
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Paper.soft)
                        Capsule().fill(f > 0.85 ? Color(hex: 0xF59E0B) : Paper.accent)
                            .frame(width: max(6, g.size.width * f))
                    }
                }
                .frame(height: 6)
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "infinity").font(.system(size: 11, weight: .semibold)).foregroundStyle(Paper.accent)
                    Text("No limit").font(Paper.ui(12)).foregroundStyle(Paper.ink3)
                }
                Spacer(minLength: 0)
            }
            VStack(alignment: .trailing, spacing: 1) {
                Text(Self.amount(usage)).font(Paper.ui(12.5, .medium)).monospacedDigit().foregroundStyle(Paper.ink)
                if let n = usage.note { Text(n).font(Paper.ui(10.5)).foregroundStyle(Paper.ink4) }
            }
            .frame(minWidth: 96, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    /// "₹1.20 of ₹5", "₹3.40 used".
    static func amount(_ u: PlanUsage) -> String {
        guard let cap = u.cap else { return Rupees.string(u.used, decimals: true) + " used" }
        return Rupees.string(u.used, decimals: true) + " of " + Rupees.string(cap)
    }
}

/// Rupee amounts in Indian grouping: ₹5, ₹1,999, ₹1,00,000, ₹0.42.
enum Rupees {
    static func string(_ v: Double, decimals: Bool = false) -> String {
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_IN")
        f.numberStyle = .decimal
        let whole = v.rounded() == v
        f.minimumFractionDigits = decimals && !whole ? 2 : 0
        f.maximumFractionDigits = decimals ? 2 : 0
        return "\u{20B9}" + (f.string(from: NSNumber(value: v)) ?? String(Int(v)))
    }
    static func string(_ v: Int) -> String { string(Double(v)) }
}

// MARK: - Premium: what it adds, Request, prices

/// One card: six highlights, Request (or the plan's state), one price line, and the full list on demand.
struct PremiumCard: View {
    @Bindable var model: PlanModel
    let entitlements: Entitlements
    let premium: [Entitlements.Feature]
    @State private var showAll = false

    static let highlights = ["whatsapp", "web_answers", "app_control", "email_send", "polished_dictation", "wake_word"]
    static let short: [String: String] = ["whatsapp": "WhatsApp", "web_answers": "Live web answers", "app_control": "Omi cursor",
                                          "email_send": "Send email", "polished_dictation": "Polished writing",
                                          "wake_word": "\u{201C}Omi\u{201D} wake word"]

    var body: some View {
        let e = entitlements
        let on = e.isPaidPlan
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Eyebrow("Premium")
                    Text(Self.title(e)).font(Paper.title(24)).tracking(-0.5).foregroundStyle(Paper.ink)
                    Text(Self.subtitle(e)).font(Paper.ui(12.5)).foregroundStyle(Paper.ink3).fixedSize(horizontal: false, vertical: true)
                    if e.premiumTries > 0 && !on {
                        Text("You asked for \(e.premiumTries) Premium \(e.premiumTries == 1 ? "thing" : "things") this week.")
                            .font(Paper.ui(12, .medium)).foregroundStyle(Paper.accent).padding(.top, 2)
                    }
                }
                Spacer(minLength: 8)
                control(e).padding(.top, 4)
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(Self.highlights, id: \.self) { key in tile(key, on: on) }
            }

            if showAll {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 18, alignment: .leading), count: 2), alignment: .leading, spacing: 9) {
                    ForEach(premium.filter { !Self.highlights.contains($0.key) }) { f in
                        HStack(spacing: 8) {
                            Image(systemName: FeatureCopy.icon(f.key)).font(.system(size: 10, weight: .medium)).foregroundStyle(Paper.ink3)
                                .frame(width: 16)
                            Text(f.title).font(Paper.ui(12)).foregroundStyle(Paper.ink2).lineLimit(1)
                        }
                        .help(f.blurb)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if let price = Self.priceLine(e) {
                    Text(price).font(Paper.ui(11.5)).foregroundStyle(Paper.ink3).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button {
                    withAnimation(.spring(duration: 0.35, bounce: 0.1)) { showAll.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text(showAll ? "Show less" : "See all \(premium.count)")
                        Image(systemName: "chevron.down").font(.system(size: 8.5, weight: .bold)).rotationEffect(.degrees(showAll ? 180 : 0))
                    }
                    .font(Paper.ui(11.5, .medium)).foregroundStyle(Paper.ink2)
                }
                .buttonStyle(PressStyle())
            }
            .padding(.top, 12)
            .overlay(alignment: .top) { Rectangle().fill(Paper.hairline).frame(height: 1) }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .topTrailing) { if on { PastelWash() } }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .background(Paper.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Paper.hairline, lineWidth: 1))
    }

    private func tile(_ key: String, on: Bool) -> some View {
        HStack(spacing: 9) {
            Image(systemName: FeatureCopy.icon(key)).font(.system(size: 12, weight: .medium))
                .foregroundStyle(on ? Paper.accent : Paper.ink2)
                .frame(width: 30, height: 30)
                .background(on ? Paper.accentSoft : Paper.soft, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text(Self.short[key] ?? key).font(Paper.ui(12.5, .medium)).foregroundStyle(Paper.ink).lineLimit(1)
            Spacer(minLength: 0)
            Group { if on { IncludedMark() } else { LockMark() } }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Paper.soft.opacity(0.55), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func control(_ e: Entitlements) -> some View {
        if e.plan == .admin {
            Badge("All on", tone: .green)
        } else if e.isPaidPlan {
            Badge(e.plan == .student ? "Student is on" : "Premium is on", tone: .green)
        } else if model.requestPending {
            RequestedPill()
        } else {
            VStack(alignment: .trailing, spacing: 6) {
                Button("Request 7 days free") { withAnimation(.spring(duration: 0.4, bounce: 0.2)) { model.request() } }
                    .buttonStyle(InkButtonStyle())
                Text(e.request?.status == .declined ? "Not this time. You can ask again." : "We\u{2019}ll email you when it\u{2019}s on.")
                    .font(Paper.ui(10.5)).foregroundStyle(Paper.ink4)
            }
        }
    }

    static func title(_ e: Entitlements) -> String {
        switch e.plan {
        case .admin: "Everything is on"
        case .premium: "Premium is on"
        case .student: "Student is on"
        case .free: "Do more with Omi"
        }
    }

    static func subtitle(_ e: Entitlements) -> String {
        switch e.plan {
        case .admin: "Every Premium feature, with no limits."
        case .premium, .student: "Every Premium feature is unlocked, with a bigger daily allowance."
        case .free: "WhatsApp, live answers from the web, and Omi working your apps for you. Free for 7 days while we launch."
        }
    }

    /// One line of prices, or nil for admin. Students and founding members see their own price.
    static func priceLine(_ e: Entitlements) -> String? {
        let p = e.prices
        let gst = p.gst == "extra" ? " + GST" : ""
        if e.plan == .admin { return nil }
        let later = e.isPaidPlan ? "After your week: " : "Later: "
        if let n = e.foundingNumber {
            return later + "\(Rupees.string(p.foundingMonthly))/month\(gst) for life, as Founding member #\(n). Others pay \(Rupees.string(p.premiumMonthly))."
        }
        if e.plan == .student {
            return later + "\(Rupees.string(p.studentMonthly))/month\(gst) with your student price."
        }
        let student = e.studentEligible ? " \u{00B7} Students \(Rupees.string(p.studentMonthly))" : ""
        return later + "\(Rupees.string(p.premiumMonthly))/month\(gst)\(student) \u{00B7} Yearly \(Rupees.string(p.premiumYearly)), 2 months free."
    }
}


/// "Requested · we'll email you" with a pulsing dot.
struct RequestedPill: View {
    var body: some View {
        HStack(spacing: 8) {
            PulsingDot(color: Paper.accent)
            Text("Requested \u{00B7} we\u{2019}ll email you").font(Paper.ui(12.5, .medium)).foregroundStyle(Paper.ink)
        }
        .padding(.horizontal, 13).frame(height: 28)
        .background(Paper.accentSoft, in: Capsule())
        .overlay(Capsule().strokeBorder(Paper.accent.opacity(0.18), lineWidth: 1))
        .transition(.scale(scale: 0.9).combined(with: .opacity))
        .accessibilityElement(children: .combine)
    }
}

/// A dot with a soft ring that breathes out (static under Reduce Motion).
struct PulsingDot: View {
    var color: Color
    var size: CGFloat = 7
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var on = false
    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
            .background {
                Circle().fill(color.opacity(0.35)).frame(width: size, height: size)
                    .scaleEffect(on ? 2.6 : 1).opacity(on ? 0 : 0.9)
            }
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) { on = true }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Small marks and badges

/// The plan badge ("Free", "Student · 5 days left", "Admin"), plus the founding number.
public struct PlanBadge: View {
    let entitlements: Entitlements
    public init(entitlements: Entitlements) { self.entitlements = entitlements }
    public var body: some View {
        HStack(spacing: 5) {
            Badge(entitlements.badge(), tone: entitlements.isPaidPlan ? .indigo : .gray)
            if let n = entitlements.foundingNumber { Badge("Founding #\(n)", tone: .orange) }
        }
    }
}

/// "Founding member #37": a warm pastel badge with a star.
struct FoundingBadge: View {
    let number: Int
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "star.fill").font(.system(size: 9.5, weight: .bold)).foregroundStyle(Color(hex: 0xB7791F))
            Text("Founding member #\(number)").font(Paper.ui(11.5, .semibold)).foregroundStyle(Color(hex: 0x7A4E0E))
        }
        .padding(.horizontal, 11).frame(height: 26)
        .background(LinearGradient(colors: [Color(hex: 0xFFF1C9), Color(hex: 0xFFE0C2)], startPoint: .leading, endPoint: .trailing),
                    in: Capsule())
        .overlay(Capsule().strokeBorder(Color(hex: 0xE9B65B).opacity(0.45), lineWidth: 1))
        .help("One of Nument\u{2019}s first 100 members")
        .accessibilityLabel("Founding member number \(number)")
    }
}

struct IncludedMark: View {
    var body: some View {
        Image(systemName: "checkmark").font(.system(size: 8.5, weight: .bold)).foregroundStyle(Paper.surface)
            .frame(width: 18, height: 18).background(Paper.ink, in: Circle())
            .accessibilityLabel("Included")
    }
}

struct LockMark: View {
    var body: some View {
        Image(systemName: "lock.fill").font(.system(size: 8.5, weight: .semibold)).foregroundStyle(Paper.ink3)
            .frame(width: 18, height: 18).background(Paper.soft, in: Circle())
            .overlay(Circle().strokeBorder(Paper.hairline, lineWidth: 1))
            .accessibilityLabel("Premium")
    }
}

/// In place of a Premium control: a small lock chip that opens Settings → Plan.
struct PremiumLockChip: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: "lock.fill").font(.system(size: 8.5, weight: .semibold))
                Text("Premium").font(Paper.ui(11.5, .medium))
            }
            .foregroundStyle(Paper.ink2)
            .padding(.horizontal, 10).frame(height: 22)
            .background(Paper.soft, in: Capsule())
            .overlay(Capsule().strokeBorder(Paper.hairline, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
        .help("Part of Premium. See your plan.")
    }
}

/// An SF Symbol per feature key (Plan rows, the locked card's tile).
enum FeatureCopy {
    static func icon(_ key: String) -> String {
        switch key {
        case "dictation": "mic"
        case "omi": "waveform"
        case "gmail_read": "envelope"
        case "calendar_view": "calendar"
        case "files": "folder"
        case "media": "play.rectangle"
        case "meetings": "person.2.wave.2"
        case "memory": "brain.head.profile"
        case "dev_basics": "terminal"
        case "connectors": "puzzlepiece.extension"
        case "whatsapp": "message"
        case "web_answers": "globe"
        case "page_summary": "doc.text.magnifyingglass"
        case "screen_vision": "eye"
        case "email_send": "paperplane"
        case "calendar_create": "calendar.badge.plus"
        case "files_read": "doc.text"
        case "files_trash": "trash"
        case "polished_dictation": "wand.and.stars"
        case "thinking_model": "brain"
        case "app_control": "cursorarrow.rays"
        case "background_jobs": "clock.arrow.2.circlepath"
        case "mac_scripts": "scroll"
        case "terminal_changes": "terminal"
        case "coding_agents": "chevron.left.forwardslash.chevron.right"
        case "proactive": "sun.horizon"
        case "extra_voices": "speaker.wave.2"
        case "wake_word": "ear"
        case "speaker_bargein": "speaker.wave.3"
        case "learning": "sparkles"
        default: "star"
        }
    }
}
