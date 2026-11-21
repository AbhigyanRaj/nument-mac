import AppKit
import SwiftUI

// "Paper": the approved look for setup, the island and Settings. Light paper surfaces, two inks, one small
// indigo accent, dark ink pills; Newsreader for titles, Figtree for UI, DM Mono for eyebrow labels.
// Colour appears only in real app icons, album art and the permission/Settings icon squares.

public enum Paper {
    // MARK: Surfaces and inks (light, with quiet dark partners for Settings)
    public static let canvas = OmiTheme.dyn(0xFCFCFC, 0x18181B)
    public static let surface = OmiTheme.dyn(0xFFFFFF, 0x1E1E22)
    public static let soft = OmiTheme.dyn(0xF5F5F5, 0x26262B)
    public static let softHover = OmiTheme.dyn(0xEDEDED, 0x303036)
    public static let hairline = OmiTheme.dyn(0xECECEC, 0x2F2F35)
    public static let ink = OmiTheme.dyn(0x1F1F1F, 0xF3F2EE)
    public static let ink2 = OmiTheme.dyn(0x3D3D3D, 0xD6D4CF)
    public static let ink3 = OmiTheme.dyn(0x6B6B6B, 0xA6A3AD)
    public static let ink4 = OmiTheme.dyn(0xA3A3A3, 0x6E6C75)
    /// The one accent: focus ring (10%), toggles, selected states, the keycap ring.
    public static let accent = Color(hex: 0x556ADC)
    public static let accentSoft = Color(hex: 0x556ADC).opacity(0.10)
    /// Primary button fill (bevelled) and its label.
    public static let button = Color(hex: 0x2A2C33)
    public static let buttonHover = Color(hex: 0x33353D)

    // MARK: Night glass (the island on a dark Mac)
    public static let night = Color(hex: 0x15141C)
    public static let nightLayer = Color(hex: 0x201F28)
    public static let nightInk = Color(hex: 0xF3F2EE)
    public static let nightInk2 = Color(hex: 0xA6A3AD)
    public static let nightLine = Color.white.opacity(0.08)

    // MARK: Motion
    /// ease-out-quart, ease-out-quint (CSS cubic-beziers).
    public static let outQuart = Animation.timingCurve(0.25, 1, 0.5, 1, duration: 0.4)
    public static func outQuint(_ d: Double = 0.42) -> Animation { .timingCurve(0.22, 1, 0.36, 1, duration: d) }

    // MARK: Type
    public enum Weight: Sendable { case regular, medium, semibold }

    /// Figtree (UI). Falls back to the system font if the bundled fonts didn't register.
    public static func ui(_ size: CGFloat, _ weight: Weight = .regular) -> Font {
        let name = switch weight { case .regular: "Figtree-Regular"; case .medium: "Figtree-Medium"; case .semibold: "Figtree-SemiBold" }
        guard has(name) else {
            return .system(size: size, weight: weight == .regular ? .regular : weight == .medium ? .medium : .semibold)
        }
        return .custom(name, fixedSize: size)
    }

    /// Newsreader 400 (titles). Falls back to the system serif.
    public static func title(_ size: CGFloat) -> Font {
        has("Newsreader16pt-Regular") || has("Newsreader") ? .custom("Newsreader", fixedSize: size) : .system(size: size, design: .serif)
    }

    /// DM Mono (eyebrow labels, small keys).
    public static func mono(_ size: CGFloat, medium: Bool = true) -> Font {
        let name = medium ? "DMMono-Medium" : "DMMono-Regular"
        return has(name) ? .custom(name, fixedSize: size) : .system(size: size, weight: medium ? .medium : .regular, design: .monospaced)
    }

    nonisolated(unsafe) private static var known: [String: Bool] = [:]
    private static let lock = NSLock()
    static func has(_ name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let k = known[name] { return k }
        let ok = NSFont(name: name, size: 12) != nil
        known[name] = ok
        return ok
    }
}

// MARK: - Text styles

public extension View {
    /// DM Mono 11 uppercase, +0.14em, ink3.
    func paperEyebrow(_ color: Color = Paper.ink3) -> some View {
        font(Paper.mono(11)).tracking(11 * 0.14).textCase(.uppercase).foregroundStyle(color)
    }
}

/// An eyebrow label ("STEP 3 OF 6").
public struct Eyebrow: View {
    let text: String
    public init(_ text: String) { self.text = text }
    public var body: some View { Text(text).paperEyebrow().accessibilityAddTraits(.isHeader) }
}

// MARK: - Buttons

/// Primary: a 28 pt (24 compact) dark pill with a bevel, white label. Hover lifts the shade 2%; press scales to
/// 0.975 (80 ms in, 400 ms ease-out-quart release).
public struct PaperPrimaryStyle: ButtonStyle {
    var compact = false
    var inverted = false
    public init(compact: Bool = false, inverted: Bool = false) { self.compact = compact; self.inverted = inverted }
    public func makeBody(configuration: Configuration) -> some View { StyleBody(configuration: configuration, compact: compact, inverted: inverted) }
    private struct StyleBody: View {
        let configuration: ButtonStyleConfiguration
        let compact: Bool
        let inverted: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false
        var body: some View {
            let fill = inverted ? Paper.nightInk.opacity(hover ? 0.92 : 1) : (hover && enabled ? Paper.buttonHover : Paper.button)
            configuration.label
                .font(Paper.ui(compact ? 12 : 13, .medium))
                .foregroundStyle(inverted ? Paper.night : .white)
                .padding(.horizontal, compact ? 11 : 14)
                .frame(height: compact ? 24 : 28)
                .background(fill, in: Capsule())
                .overlay {
                    if !inverted {
                        Capsule().strokeBorder(LinearGradient(stops: [
                            .init(color: .white.opacity(0.18), location: 0), .init(color: .white.opacity(0), location: 0.35),
                            .init(color: .black.opacity(0), location: 0.65), .init(color: .black.opacity(0.35), location: 1)],
                            startPoint: .top, endPoint: .bottom), lineWidth: 1)
                    }
                }
                .contentShape(Capsule())
                .opacity(enabled ? 1 : 0.32)
                .scaleEffect(configuration.isPressed ? 0.975 : 1)
                .animation(configuration.isPressed ? .easeOut(duration: 0.08) : Paper.outQuart, value: configuration.isPressed)
                .animation(.easeOut(duration: 0.15), value: hover)
                .animation(.easeOut(duration: 0.2), value: enabled)
                .onHover { hover = $0 }
        }
    }
}

/// Secondary: a soft grey pill (Allow, Set up, Record).
public struct PaperSoftStyle: ButtonStyle {
    var compact = true
    public init(compact: Bool = true) { self.compact = compact }
    public func makeBody(configuration: Configuration) -> some View { StyleBody(configuration: configuration, compact: compact) }
    private struct StyleBody: View {
        let configuration: ButtonStyleConfiguration
        let compact: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false
        var body: some View {
            configuration.label
                .font(Paper.ui(compact ? 12 : 13, .medium))
                .foregroundStyle(Paper.ink)
                .padding(.horizontal, compact ? 11 : 14)
                .frame(height: compact ? 24 : 28)
                .background(hover && enabled ? Paper.softHover : Paper.soft, in: Capsule())
                .contentShape(Capsule())
                .opacity(enabled ? 1 : 0.45)
                .scaleEffect(configuration.isPressed ? 0.975 : 1)
                .animation(configuration.isPressed ? .easeOut(duration: 0.08) : Paper.outQuart, value: configuration.isPressed)
                .animation(.easeOut(duration: 0.15), value: hover)
                .onHover { hover = $0 }
        }
    }
}

/// Quiet text button (Back, Skip, Not working?). ink3, ink on hover.
public struct PaperTextStyle: ButtonStyle {
    var size: CGFloat = 12
    public init(size: CGFloat = 12) { self.size = size }
    public func makeBody(configuration: Configuration) -> some View { StyleBody(configuration: configuration, size: size) }
    private struct StyleBody: View {
        let configuration: ButtonStyleConfiguration
        let size: CGFloat
        @State private var hover = false
        var body: some View {
            configuration.label
                .font(Paper.ui(size))
                .foregroundStyle(hover ? Paper.ink : Paper.ink3)
                .padding(.horizontal, 6).frame(minHeight: 24)
                .contentShape(Rectangle())
                .opacity(configuration.isPressed ? 0.6 : 1)
                .onHover { hover = $0 }
                .animation(.easeOut(duration: 0.15), value: hover)
        }
    }
}

// MARK: - Controls

/// A 30 pt text field frame: radius 8, hairline, indigo border and 3 pt ring at 10% when focused (150 ms).
public struct PaperFieldFrame: ViewModifier {
    let focused: Bool
    public init(focused: Bool) { self.focused = focused }
    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        content
            .font(Paper.ui(13))
            .padding(.horizontal, 10).frame(height: 30)
            .background(Paper.surface, in: shape)
            .overlay(shape.strokeBorder(focused ? Paper.accent : Paper.hairline, lineWidth: 1))
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Paper.accentSoft).padding(-3).opacity(focused ? 1 : 0))
            .animation(.easeOut(duration: 0.15), value: focused)
    }
}

/// An 18 pt ink circle with a white check (granted / done). Springs in.
public struct PaperCheck: View {
    var size: CGFloat = 18
    public init(size: CGFloat = 18) { self.size = size }
    public var body: some View {
        Image(systemName: "checkmark")
            .font(.system(size: size * 0.5, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Paper.ink, in: Circle())
            .accessibilityLabel("Done")
    }
}

/// A rounded icon square: white SF Symbol on a flat system colour (System Settings style, no gradient).
public struct IconSquare: View {
    let symbol: String
    let color: Color
    var size: CGFloat
    public init(_ symbol: String, _ color: Color, size: CGFloat = 22) { self.symbol = symbol; self.color = color; self.size = size }
    public var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color, in: RoundedRectangle(cornerRadius: size * 0.27, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// A small switch (26×15): indigo when on.
public struct PaperSwitch: View {
    @Binding var isOn: Bool
    var label: String
    public init(isOn: Binding<Bool>, label: String) { _isOn = isOn; self.label = label }
    public var body: some View {
        Button { isOn.toggle() } label: {
            Capsule().fill(isOn ? Paper.accent : Paper.hairline)
                .frame(width: 26, height: 15)
                .overlay(alignment: isOn ? .trailing : .leading) {
                    Circle().fill(.white).frame(width: 11, height: 11).padding(2)
                        .shadow(color: .black.opacity(0.2), radius: 1, y: 0.5)
                }
                .animation(.spring(response: 0.28, dampingFraction: 0.75), value: isOn)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
    }
}

/// A 16 pt radio dot.
public struct PaperRadio: View {
    let on: Bool
    public init(on: Bool) { self.on = on }
    public var body: some View {
        Circle().strokeBorder(on ? Paper.ink : Paper.hairline, lineWidth: 1.5)
            .frame(width: 16, height: 16)
            .overlay { Circle().fill(Paper.ink).frame(width: 8, height: 8).scaleEffect(on ? 1 : 0.2).opacity(on ? 1 : 0) }
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: on)
            .accessibilityHidden(true)
    }
}

/// A real keycap (⌃ / ⌥): sinks 70 ms when pressed with an indigo ring, springs back over 700 ms.
public struct Keycap: View {
    let glyph: String
    let label: String
    let down: Bool
    var size: CGFloat
    public init(glyph: String, label: String, down: Bool, size: CGFloat = 64) {
        self.glyph = glyph; self.label = label; self.down = down; self.size = size
    }
    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.19, style: .continuous)
        VStack(spacing: size * 0.06) {
            Text(glyph).font(.system(size: size * 0.28, weight: .regular)).foregroundStyle(down ? Paper.accent : Paper.ink)
            Text(label).font(Paper.ui(size * 0.17)).foregroundStyle(Paper.ink3)
        }
        .frame(width: size, height: size)
        .background(shape.fill(LinearGradient(colors: [.white, Color(hex: 0xF4F5F7)], startPoint: .top, endPoint: .bottom)))
        .overlay(shape.strokeBorder(down ? Paper.accent : Color(hex: 0x0F172A).opacity(0.10), lineWidth: 1))
        .overlay(shape.inset(by: 1).stroke(LinearGradient(colors: [.white, .white.opacity(0)], startPoint: .top, endPoint: .center), lineWidth: 1).opacity(down ? 0 : 1))
        .background(shape.fill(Paper.accentSoft).padding(-3).opacity(down ? 1 : 0))
        .shadow(color: Color(hex: 0x0F172A).opacity(down ? 0.0 : 0.08), radius: 0, y: down ? 0 : 2)
        .shadow(color: Color(hex: 0x0F172A).opacity(down ? 0.03 : 0.06), radius: down ? 3 : 7, y: down ? 1 : 6)
        .offset(y: down ? 1.5 : 0)
        .scaleEffect(down ? 0.97 : 1)
        .animation(down ? .easeOut(duration: 0.07) : .spring(duration: 0.7, bounce: 0.35), value: down)
        .accessibilityElement().accessibilityLabel("\(label) key").accessibilityValue(down ? "pressed" : "")
    }
}

/// The SF Symbol for a modifier glyph ("⌥" → option, "⌃" → control).
public struct KeyGlyphSmall: View {
    let symbol: String
    public init(_ symbol: String) { self.symbol = symbol }
    public var body: some View {
        Image(systemName: symbol).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Paper.ink2)
            .frame(width: 20, height: 20)
            .background(Paper.surface, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Paper.hairline, lineWidth: 1))
            .shadow(color: .black.opacity(0.04), radius: 0, y: 1)
            .accessibilityHidden(true)
    }
}

// MARK: - Grouping

/// A hairline-bordered box of rows (Settings groups, setup lists).
public struct PaperGroup<Content: View>: View {
    var padding: CGFloat
    @ViewBuilder var content: Content
    public init(padding: CGFloat = 14, @ViewBuilder content: () -> Content) { self.padding = padding; self.content = content() }
    public var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Paper.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Paper.hairline, lineWidth: 1))
    }
}

// MARK: - Motion helpers

/// Rise + blur (layers, live words): `amount` 1 = 12 pt below and 4 pt blurred.
struct BlurRise: ViewModifier {
    let amount: Double
    var distance: CGFloat = 12
    var blur: CGFloat = 4
    func body(content: Content) -> some View {
        content.offset(y: distance * amount).blur(radius: blur * amount).opacity(1 - amount)
    }
}

extension AnyTransition {
    static func blurRise(distance: CGFloat = 12, blur: CGFloat = 4) -> AnyTransition {
        .modifier(active: BlurRise(amount: 1, distance: distance, blur: blur), identity: BlurRise(amount: 0, distance: distance, blur: blur))
    }
}
