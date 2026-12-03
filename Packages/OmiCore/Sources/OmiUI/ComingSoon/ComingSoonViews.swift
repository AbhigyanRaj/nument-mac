import OmiFoundation
import SwiftUI

// Coming soon: small cards on the Plan page that expand (matched-geometry spring) into a sheet with a looping
// teaser, the blurb and "I want this". The sheet itself is drawn by SettingsView over the page pane, so it can grow
// out of the scroll view; both share the namespace SettingsView owns.

/// One frame of a teaser at time `t`.
public struct TeaserFrame: View {
    let id: String
    let t: Double
    let dark: Bool
    public init(id: String, t: Double, dark: Bool = false) { self.id = id; self.t = t; self.dark = dark }
    public var body: some View {
        Canvas(rendersAsynchronously: false) { ctx, size in
            TeaserScenes.draw(id, t: t, in: ctx, size: size, dark: dark)
        }
        .accessibilityHidden(true)
    }
}

/// A teaser that loops at up to 60 fps while `playing` (TimelineView + Canvas), and holds its poster frame when
/// paused or under Reduce Motion.
public struct TeaserAnimation: View {
    let id: String
    var playing: Bool
    @State private var start = Date()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    public init(id: String, playing: Bool = true) { self.id = id; self.playing = playing }

    public var body: some View {
        let dark = scheme == .dark
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !playing || reduceMotion)) { tl in
            let live = playing && !reduceMotion
            TeaserFrame(id: id, t: live ? tl.date.timeIntervalSince(start) : TeaserScenes.poster(id), dark: dark)
        }
        .onChange(of: playing) { _, now in if now { start = Date() } }
    }
}

/// A coming-soon card on the Plan page. The stage plays only while hovered, so a page of cards costs nothing.
struct ComingSoonCard: View {
    let feature: Entitlements.Feature
    let wanted: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                TeaserAnimation(id: feature.teaser ?? feature.key, playing: hover)
                    .frame(height: 92)
                    .frame(maxWidth: .infinity)
                    .clipShape(UnevenRoundedRectangle(topLeadingRadius: 11, topTrailingRadius: 11, style: .continuous))
                    .overlay(alignment: .bottom) { Rectangle().fill(Paper.hairline).frame(height: 1) }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(feature.title).font(Paper.ui(12.5, .medium)).foregroundStyle(Paper.ink).lineLimit(1)
                        Spacer(minLength: 0)
                        if wanted {
                            Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(Paper.accent)
                                .help("You asked for this")
                        }
                    }
                    Text(feature.blurb).font(Paper.ui(11)).foregroundStyle(Paper.ink3).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 28, alignment: .topLeading)
                }
                .padding(.horizontal, 11).padding(.top, 9).padding(.bottom, 11)
            }
            .background(Paper.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(hover ? Paper.accent.opacity(0.35) : Paper.hairline, lineWidth: 1))
            .shadow(color: Color(hex: 0x0F172A).opacity(hover ? 0.08 : 0), radius: 10, y: 4)
            .scaleEffect(hover ? 1.012 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(PressStyle())
        .onHover { h in withAnimation(.easeOut(duration: 0.18)) { hover = h } }
        .accessibilityLabel("\(feature.title), coming soon")
        .accessibilityHint("Shows a preview")
    }
}

/// The expanded teaser: the looping animation, title, blurb and "I want this".
struct ComingSoonSheet: View {
    let feature: Entitlements.Feature
    let wanted: Bool
    let onWant: () -> Void
    let onClose: () -> Void
    var playing = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TeaserAnimation(id: feature.teaser ?? feature.key, playing: playing)
                .aspectRatio(400 / 220, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .clipShape(UnevenRoundedRectangle(topLeadingRadius: 18, topTrailingRadius: 18, style: .continuous))
                .overlay(alignment: .bottom) { Rectangle().fill(Paper.hairline).frame(height: 1) }
            VStack(alignment: .leading, spacing: 7) {
                Eyebrow("Coming soon")
                Text(feature.title).font(Paper.title(27)).tracking(-0.5).foregroundStyle(Paper.ink)
                Text(feature.blurb).font(Paper.ui(13.5)).foregroundStyle(Paper.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .center, spacing: 14) {
                    Text(wanted ? "Thanks. You\u{2019}ll hear from us the day it ships."
                                : "Tell us you want it. The most asked-for ideas ship first.")
                        .font(Paper.ui(11.5)).foregroundStyle(Paper.ink3)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                    Spacer(minLength: 8)
                    WantButton(wanted: wanted, action: onWant)
                }
                .padding(.top, 10)
            }
            .padding(.horizontal, 24).padding(.top, 18).padding(.bottom, 22)
        }
        .frame(width: 540)
        .background(Paper.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Paper.hairline, lineWidth: 1))
        .overlay(alignment: .topTrailing) {
            Button(action: onClose) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Paper.ink2)
                    .frame(width: 24, height: 24)
                    .background(.regularMaterial, in: Circle())
                    .overlay(Circle().strokeBorder(Paper.hairline, lineWidth: 1))
            }
            .buttonStyle(PressStyle())
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("Close")
            .padding(12)
        }
        .shadow(color: Color(hex: 0x0F172A).opacity(0.18), radius: 34, y: 18)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(feature.title), coming soon")
    }
}

/// "I want this" (ink pill) that turns into "We'll let you know" (soft, with a check) once tapped.
struct WantButton: View {
    let wanted: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: wanted ? "checkmark" : "hand.raised.fill")
                    .font(.system(size: 10.5, weight: .bold))
                    .contentTransition(.symbolEffect(.replace))
                Text(wanted ? "We\u{2019}ll let you know" : "I want this")
                    .font(Paper.ui(13, .medium))
                    .contentTransition(.opacity)
            }
            .foregroundStyle(wanted ? Paper.ink : .white)
            .padding(.horizontal, 15).frame(height: 30)
            .background(wanted ? AnyShapeStyle(Paper.soft) : AnyShapeStyle(hover ? Paper.buttonHover : Paper.button), in: Capsule())
            .overlay(Capsule().strokeBorder(wanted ? Paper.hairline : Color.white.opacity(0.12), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(PressStyle())
        .disabled(wanted)
        .onHover { hover = $0 }
        .animation(.spring(duration: 0.4, bounce: 0.25), value: wanted)
        .accessibilityLabel(wanted ? "We\u{2019}ll let you know" : "I want this")
    }
}
