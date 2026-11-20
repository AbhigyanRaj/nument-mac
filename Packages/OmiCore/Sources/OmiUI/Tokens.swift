import AppKit
import CoreText
import SwiftUI

/// Design tokens (implementation.md Step 4.2): Sarvam-kit look adapted for a native Mac app.
public enum OmiTheme {
    // MARK: Colors (light / dark)
    public static let bg = dyn(0xFCFCFC, 0x161618)
    public static let card = dyn(0xFFFFFF, 0x1C1C1F)
    public static let soft = dyn(0xF5F5F5, 0x2A2A2E)
    public static let line = dyn(0xF0F0F0, 0x2A2A2E)
    public static let line2 = dyn(0xE6E6E6, 0x3A3A3F)
    public static let tx = dyn(0x1F1F1F, 0xF4F4F5)
    public static let tx2 = dyn(0x3D3D3D, 0xD4D4D8)
    public static let tx3 = dyn(0x666666, 0xA1A1AA)
    public static let tx4 = dyn(0x999999, 0x71717A)
    public static let accent = dyn(0x556ADC, 0x7C8CF0)
    public static let accentSoft = dyn(0xEEF2FD, 0x23264A)
    public static let accentLine = dyn(0xD2DFF9, 0x343A6E)
    public static let success = dyn(0x16A34A, 0x4ADE80)
    public static let successSoft = dyn(0xF0FDF4, 0x14301F)
    public static let warning = dyn(0xA16207, 0xFBBF24)
    public static let warningSoft = dyn(0xFEFCE8, 0x3A2E0B)
    public static let danger = dyn(0xDC2626, 0xF87171)
    public static let dangerSoft = dyn(0xFEF2F2, 0x3B1414)
    public static let orange = Color(hex: 0xF9730C)
    public static let apricot = Color(hex: 0xFFB053)
    public static let periwinkle = Color(hex: 0xA5BBFC)
    public static let inkTop = Color(hex: 0x3A3F5C)
    public static let inkBottom = Color(hex: 0x1E2033)

    // MARK: Type
    public static func spoken(_ size: CGFloat = 26) -> Font { .custom(newsreader, size: size) }
    public static func title(_ size: CGFloat = 30) -> Font { .custom(newsreader, size: size) }
    public static func body(_ size: CGFloat = 14.5) -> Font { .custom(figtree, size: size) }
    public static func label(_ size: CGFloat = 13) -> Font { .custom(figtree, size: size).weight(.medium) }
    public static func meta(_ size: CGFloat = 12.5) -> Font { .custom(figtree, size: size) }
    public static let code = Font.system(size: 12.5, design: .monospaced)

    public static let newsreader = "Newsreader"
    public static let figtree = "Figtree"

    // MARK: Shape & motion
    public static let panelWidth: CGFloat = 420
    public static let panelRadius: CGFloat = 24
    public static let cardRadius: CGFloat = 16
    public static let openAnimation = Animation.spring(duration: 0.22, bounce: 0.15)
    public static let morphAnimation = Animation.spring(duration: 0.24, bounce: 0.1)

    /// Registers bundled fonts (call once at launch). Falls back to system fonts silently.
    @MainActor public static func registerFonts(in bundle: Bundle = .main) {
        let dir = bundle.resourceURL?.appendingPathComponent("Fonts")
        for name in ["Newsreader.ttf", "Figtree.ttf"] {
            guard let url = dir?.appendingPathComponent(name) else { continue }
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    static func dyn(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light)
        })
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

extension Color {
    init(hex: UInt32) { self.init(nsColor: NSColor(hex: hex)) }
}

// MARK: - Small shared views

/// Omi's mark: three rounded bars (short / tall / short).
public struct OmiMark: View {
    var color: Color
    var height: CGFloat
    public init(color: Color = OmiTheme.tx, height: CGFloat = 12) { self.color = color; self.height = height }
    public var body: some View {
        HStack(spacing: height * 0.2) {
            ForEach([0.5, 1.0, 0.5], id: \.self) { f in
                Capsule().fill(color).frame(width: height * 0.22, height: height * f)
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

public struct InkButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(OmiTheme.label(14))
            .foregroundStyle(.white)
            .padding(.horizontal, 16).frame(height: 34)
            .background(LinearGradient(colors: [OmiTheme.inkTop, OmiTheme.inkBottom], startPoint: .top, endPoint: .bottom), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
            .scaleEffect(configuration.isPressed ? 0.975 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

public struct SoftButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(OmiTheme.label(13))
            .foregroundStyle(OmiTheme.tx)
            .padding(.horizontal, 13).frame(height: 30)
            .background(OmiTheme.soft, in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

public struct Badge: View {
    public enum Tone: Sendable { case orange, green, yellow, indigo, gray, red }
    let text: String
    let tone: Tone
    public init(_ text: String, tone: Tone) { self.text = text; self.tone = tone }
    public var body: some View {
        let (fg, bg): (Color, Color) = switch tone {
        case .orange: (Color(hex: 0xB45309), Color(hex: 0xFFF4EA))
        case .green: (OmiTheme.success, OmiTheme.successSoft)
        case .yellow: (OmiTheme.warning, OmiTheme.warningSoft)
        case .indigo: (OmiTheme.accent, OmiTheme.accentSoft)
        case .gray: (OmiTheme.tx3, OmiTheme.soft)
        case .red: (OmiTheme.danger, OmiTheme.dangerSoft)
        }
        Text(text).font(OmiTheme.label(12)).foregroundStyle(fg)
            .padding(.horizontal, 9).frame(height: 22)
            .background(bg, in: Capsule())
    }
}

public struct KeyCap: View {
    let text: String
    public init(_ text: String) { self.text = text }
    public var body: some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(OmiTheme.tx3)
            .padding(.horizontal, 6).frame(minWidth: 22, minHeight: 20)
            .background(OmiTheme.card, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(OmiTheme.line2))
    }
}
