import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Apple-native look for the panel, onboarding and Settings: system fonts and colours, Liquid Glass surfaces
// with a material fallback (Reduce Transparency). The dictation capsule keeps its own look (OmiTheme).

/// System type scale. Sizes follow macOS: 13 pt body, 11 pt footnotes.
public enum OmiType {
    public static func body(_ size: CGFloat = 13) -> Font { .system(size: scaled(size)) }
    public static func label(_ size: CGFloat = 13) -> Font { .system(size: scaled(size), weight: .medium) }
    public static func meta(_ size: CGFloat = 11.5) -> Font { .system(size: scaled(size)) }
    public static func title(_ size: CGFloat = 22) -> Font { .system(size: size * 0.78, weight: .bold) }
    public static let code = Font.system(size: 11.5, design: .monospaced)

    /// The older views were written for Figtree at roomier sizes; map them onto the system scale.
    static func scaled(_ size: CGFloat) -> CGFloat {
        switch size {
        case ..<12: size
        case ..<13: 11.5
        case ..<14: 12.5
        case ..<15: 13
        default: 14
        }
    }
}

/// Semantic colours (system, so light, dark and increased contrast all work).
public enum OmiColor {
    public static let primary = Color(nsColor: .labelColor)
    public static let secondary = Color(nsColor: .secondaryLabelColor)
    public static let tertiary = Color(nsColor: .tertiaryLabelColor)
    public static let separator = Color(nsColor: .separatorColor)
    /// Fill for grouped rows (System Settings style).
    public static let groupFill = OmiTheme.dyn(0xFFFFFF, 0x2A2A2D).opacity(0.72)
    public static let groupStroke = Color.primary.opacity(0.06)
    /// Quiet fill for chips, fields and secondary buttons.
    public static let fill = Color.primary.opacity(0.07)
    public static let fillStrong = Color.primary.opacity(0.11)
    public static let green = Color(nsColor: .systemGreen)
    public static let orange = Color(nsColor: .systemOrange)
    public static let red = Color(nsColor: .systemRed)
    public static let yellow = Color(nsColor: .systemYellow)
    public static let blue = Color(nsColor: .systemBlue)
    public static let indigo = Color(nsColor: .systemIndigo)
    public static let purple = Color(nsColor: .systemPurple)
    public static let pink = Color(nsColor: .systemPink)
    public static let teal = Color(nsColor: .systemTeal)
    public static let gray = Color(nsColor: .systemGray)
    /// Omi's brand orange (the app icon) and its soft amber partner for the voice bars.
    public static let brand = OmiTheme.dyn(0xEC8838, 0xF2994A)
    public static let amber = OmiTheme.dyn(0xF5B56E, 0xF8C27E)
}

/// The panel / setup / Settings palette: tinted glass, off-white text, one muted accent used sparingly.
/// Switch palettes here (or OMI_PALETTE=graphite|midnight|sage for mocks). The dictation capsule doesn't use it.
public struct OmiPalette: Sendable {
    public let name: String
    /// Glass tint (and the opaque surface under Reduce Transparency).
    public let tint: Color
    public let text: Color
    public let secondary: Color
    public let tertiary: Color
    /// The one accent: voice bars, live-chip dot, focus ring, small result glyphs.
    public let accent: Color
    /// Voice bars.
    public let voice: Color
    /// Primary action fill and its label.
    public let primaryFill: Color
    public let primaryText: Color
    /// How strongly the glass takes the tint (dark, light).
    let tintStrength: (dark: Double, light: Double)

    init(_ name: String, tint: (UInt32, UInt32), text: (UInt32, UInt32), secondary: (UInt32, UInt32),
         accent: (UInt32, UInt32), primaryFill: (UInt32, UInt32), primaryText: (UInt32, UInt32),
         tintStrength: (dark: Double, light: Double) = (0.62, 0.55)) {
        self.name = name
        self.tint = OmiTheme.dyn(tint.0, tint.1)
        self.text = OmiTheme.dyn(text.0, text.1)
        self.secondary = OmiTheme.dyn(secondary.0, secondary.1)
        self.tertiary = OmiTheme.dyn(secondary.0, secondary.1).opacity(0.7)
        self.accent = OmiTheme.dyn(accent.0, accent.1)
        self.voice = OmiTheme.dyn(accent.0, accent.1)
        self.primaryFill = OmiTheme.dyn(primaryFill.0, primaryFill.1)
        self.primaryText = OmiTheme.dyn(primaryText.0, primaryText.1)
        self.tintStrength = tintStrength
    }

    init(name: String, tint: Color, text: Color, secondary: Color, tertiary: Color, accent: Color, voice: Color,
         primaryFill: Color, primaryText: Color, tintStrength: (dark: Double, light: Double)) {
        self.name = name; self.tint = tint; self.text = text; self.secondary = secondary; self.tertiary = tertiary
        self.accent = accent; self.voice = voice; self.primaryFill = primaryFill; self.primaryText = primaryText
        self.tintStrength = tintStrength
    }

    // (light, dark) pairs.
    public static let graphite = OmiPalette("graphite", tint: (0xF6F3EE, 0x1C1B1A), text: (0x1F1C18, 0xF4F1EA),
                                            secondary: (0x6E665E, 0xA8A29E), accent: (0x9C7F4E, 0xD4BE98),
                                            primaryFill: (0x2A2724, 0xF4F1EA), primaryText: (0xF6F3EE, 0x1C1B1A))
    public static let midnight = OmiPalette("midnight", tint: (0xF2F5F8, 0x141922), text: (0x141922, 0xEEF2F6),
                                            secondary: (0x5E6B78, 0x9AA5B1), accent: (0x4F7BAA, 0x8FB3D9),
                                            primaryFill: (0x1C2430, 0xEEF2F6), primaryText: (0xF2F5F8, 0x141922))
    public static let sage = OmiPalette("sage", tint: (0xF3F5F1, 0x161816), text: (0x171A17, 0xF1F3EF),
                                        secondary: (0x626A60, 0xA3A9A1), accent: (0x5F8562, 0x9DB89F),
                                        primaryFill: (0x1E221E, 0xF1F3EF), primaryText: (0xF3F5F1, 0x161816))

    /// Native: untinted glass and system label colours, with Omi's brand orange as the one accent
    /// (primary actions, focus, voice bars).
    public static let native = OmiPalette(name: "native", tint: Color(nsColor: .windowBackgroundColor),
                                          text: Color(nsColor: .labelColor), secondary: Color(nsColor: .secondaryLabelColor),
                                          tertiary: Color(nsColor: .tertiaryLabelColor), accent: OmiColor.brand,
                                          voice: OmiColor.brand,
                                          primaryFill: OmiColor.brand, primaryText: .white, tintStrength: (0, 0))

    /// The palette in use (OMI_PALETTE=graphite|midnight|sage for experiments). Default: native.
    public static let current: OmiPalette = {
        switch ProcessInfo.processInfo.environment["OMI_PALETTE"] ?? UserDefaults.standard.string(forKey: "ui.palette") {
        case "graphite": graphite
        case "midnight": midnight
        case "sage", "ink-sage": sage
        default: native
        }
    }()
}

/// Which Liquid Glass variant surfaces use: OMI_GLASS_STYLE (or the hidden default `ui.glassStyle`) =
/// native (regular, untinted) | clear | warm | cool (a barely-there tint, 8% at most) | opaque (no glass).
public enum OmiGlassStyle: String, Sendable {
    case native, clear, warm, cool

    public static let current: OmiGlassStyle = {
        let raw = ProcessInfo.processInfo.environment["OMI_GLASS_STYLE"] ?? UserDefaults.standard.string(forKey: "ui.glassStyle")
        return raw.flatMap(OmiGlassStyle.init(rawValue:)) ?? .native
    }()

    func glass(palette p: OmiPalette, dark: Bool, tint: Color?, interactive: Bool) -> Glass {
        var g: Glass = self == .clear ? .clear : .regular
        if let tint {
            g = g.tint(tint)
        } else {
            switch self {
            case .warm: g = g.tint(Color(hex: 0xFFB070).opacity(0.08))
            case .cool: g = g.tint(Color(hex: 0x7FB2FF).opacity(0.08))
            case .native, .clear:
                if p.tintStrength.dark > 0 { g = g.tint(p.tint.opacity(dark ? p.tintStrength.dark : p.tintStrength.light)) }
            }
        }
        return g.interactive(interactive)
    }
}

public extension View {
    /// Text hierarchy from the palette: `.primary/.secondary/.tertiary` styles resolve to its off-whites.
    func omiPaletteText(_ p: OmiPalette = .current) -> some View {
        foregroundStyle(p.text, p.secondary, p.tertiary).tint(p.accent)
    }
}

public enum OmiMotion {
    public static let morph = Animation.spring(duration: 0.38, bounce: 0.12)
    public static let quick = Animation.spring(duration: 0.22, bounce: 0.1)
}

// MARK: - Glass

public extension View {
    /// Liquid Glass in `shape`, or an opaque material when Reduce Transparency is on.
    func omiGlass<S: InsettableShape>(in shape: S, tint: Color? = nil, interactive: Bool = false) -> some View {
        modifier(OmiGlass(shape: shape, tint: tint, interactive: interactive))
    }
}

struct OmiGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    let tint: Color?
    let interactive: Bool
    @Environment(\.colorScheme) private var scheme

    static var opaque: Bool { ProcessInfo.processInfo.environment["OMI_GLASS_STYLE"] == "opaque" }

    func body(content: Content) -> some View {
        // Liquid Glass adapts to Reduce Transparency by itself (frostier, more opaque); the opaque fallback is only
        // for OMI_GLASS_STYLE=opaque.
        if Self.opaque {
            content
                .background(OmiPalette.current.name == "native" ? Color(nsColor: .windowBackgroundColor) : OmiPalette.current.tint, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
        } else {
            content.glassEffect(OmiGlassStyle.current.glass(palette: .current, dark: scheme == .dark, tint: tint, interactive: interactive),
                                in: shape)
        }
    }
}

/// A grouped, inset section like System Settings: rounded fill, hairline dividers between rows.
public struct InsetGroup<Content: View>: View {
    var padding: CGFloat
    @ViewBuilder var content: Content
    public init(padding: CGFloat = 14, @ViewBuilder content: () -> Content) { self.padding = padding; self.content = content() }
    public var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .padding(.horizontal, padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(OmiColor.groupFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(OmiColor.groupStroke, lineWidth: 0.5))
    }
}

/// Hairline between rows inside a group.
public struct RowDivider: View {
    public init() {}
    public var body: some View { Rectangle().fill(OmiColor.separator.opacity(0.6)).frame(height: 0.5) }
}

/// A real app icon (by bundle id), or a coloured symbol tile when the app isn't installed.
public struct AppIcon: View {
    let bundleID: String
    let size: CGFloat
    let fallback: (String, Color)
    public init(_ bundleID: String, size: CGFloat = 28, fallback: (String, Color) = ("app.fill", OmiColor.gray)) {
        self.bundleID = bundleID; self.size = size; self.fallback = fallback
    }
    public var body: some View {
        if let icon = Self.icon(bundleID) {
            Image(nsImage: icon).resizable().interpolation(.high).frame(width: size, height: size).accessibilityHidden(true)
        } else {
            SymbolTile(fallback.0, color: fallback.1, size: size * 0.86).frame(width: size, height: size)
        }
    }
    @MainActor static var cache: [String: NSImage] = [:]
    @MainActor static func icon(_ id: String) -> NSImage? {
        if let i = cache[id] { return i }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        let i = NSWorkspace.shared.icon(forFile: url.path)
        cache[id] = i
        return i
    }
}

/// The system folder icon.
public struct FolderIcon: View {
    let size: CGFloat
    public init(size: CGFloat = 40) { self.size = size }
    public var body: some View {
        Image(nsImage: NSWorkspace.shared.icon(for: .folder)).resizable().frame(width: size, height: size).accessibilityHidden(true)
    }
}

/// A rounded-square SF Symbol tile (System Settings sidebar style).
public struct SymbolTile: View {
    let symbol: String
    let color: Color
    var size: CGFloat
    public init(_ symbol: String, color: Color, size: CGFloat = 22) { self.symbol = symbol; self.color = color; self.size = size }
    public var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.55, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(
                LinearGradient(colors: [color.mix(with: .white, by: 0.18), color], startPoint: .top, endPoint: .bottom),
                in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.04)], startPoint: .top, endPoint: .bottom),
                              lineWidth: 0.5))
            .accessibilityHidden(true)
    }
}

/// Wrapping layout for chips.
public struct FlowLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat
    var alignment: HorizontalAlignment
    public init(spacing: CGFloat = 8, lineSpacing: CGFloat = 8, alignment: HorizontalAlignment = .leading) {
        self.spacing = spacing; self.lineSpacing = lineSpacing; self.alignment = alignment
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let h = rows.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(rows.count - 1, 0))
        let w = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? w, height: h)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = alignment == .trailing ? bounds.maxX - row.width : bounds.minX
            for i in row.items {
                let s = subviews[i].sizeThatFits(.unspecified)
                subviews[i].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(s))
                x += s.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row { var items: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for i in subviews.indices {
            let s = subviews[i].sizeThatFits(.unspecified)
            let extra = rows[rows.count - 1].items.isEmpty ? s.width : s.width + spacing
            if rows[rows.count - 1].width + extra > width, !rows[rows.count - 1].items.isEmpty {
                rows.append(Row())
            }
            let r = rows.count - 1
            rows[r].width += rows[r].items.isEmpty ? s.width : s.width + spacing
            rows[r].height = max(rows[r].height, s.height)
            rows[r].items.append(i)
        }
        return rows.filter { !$0.items.isEmpty }
    }
}

// MARK: - Demo backdrop (mock screenshots only)

/// A macOS-like desktop (wallpaper, menu bar, a dark code editor) for OMI_DEMO_BACKDROP=1 mock screenshots, so the
/// glass visibly blurs real content inside one capturable window. `content` sits under the menu bar's right edge.
public struct DemoBackdrop<Content: View>: View {
    var content: Content
    var alignment: Alignment
    public init(alignment: Alignment = .topTrailing, @ViewBuilder content: () -> Content) {
        self.content = content(); self.alignment = alignment
    }
    @Environment(\.colorScheme) private var scheme

    public var body: some View {
        ZStack(alignment: .topLeading) {
            wallpaper
            editor.frame(width: 640, height: 470).offset(x: 70, y: 70)
            VStack(spacing: 0) {
                menuBar
                content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
            }
        }
        .clipped()
    }

    private var wallpaper: some View {
        let dark = scheme == .dark
        return ZStack {
            LinearGradient(colors: dark ? [Color(hex: 0x0E1A3A), Color(hex: 0x1B2D5C), Color(hex: 0x0F4A5A)]
                                        : [Color(hex: 0xB9D3F2), Color(hex: 0xDCE7F7), Color(hex: 0xA8DCD9)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle().fill(dark ? Color(hex: 0x3B2C7A) : Color(hex: 0xC9B8F0)).frame(width: 520).blur(radius: 120).offset(x: -260, y: 260)
            Circle().fill(dark ? Color(hex: 0x0E7C86) : Color(hex: 0x8FE0D8)).frame(width: 460).blur(radius: 120).offset(x: 360, y: 240)
        }
    }

    private var menuBar: some View {
        HStack(spacing: 18) {
            Image(systemName: "apple.logo").font(.system(size: 13, weight: .semibold))
            Text("Code").font(.system(size: 13, weight: .bold))
            ForEach(["File", "Edit", "View", "Go"], id: \.self) { Text($0).font(.system(size: 13)) }
            Spacer()
            Image(systemName: "wifi").font(.system(size: 12, weight: .semibold))
            Image(systemName: "battery.75percent").font(.system(size: 13))
            Image(systemName: "waveform").font(.system(size: 12, weight: .bold))
            Text("Sat 22 Nov  12:41").font(.system(size: 13, weight: .medium))
        }
        .foregroundStyle(scheme == .dark ? .white : .black)
        .padding(.horizontal, 16).frame(height: 28)
        .background(scheme == .dark ? Color.black.opacity(0.35) : Color.white.opacity(0.35))
    }

    private var editor: some View {
        let colors: [Color] = [Color(hex: 0xC97B5A), Color(hex: 0xA07CD6), Color(hex: 0x8DB360), Color(hex: 0x5E9FD1), Color(hex: 0x6B8DB8)]
        let widths: [CGFloat] = [0.42, 0.6, 0.7, 0.55, 0.38, 0.5, 0.33, 0.62, 0.48, 0.72, 0.4, 0.58, 0.66, 0.3, 0.52, 0.45]
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                ForEach([0xFF5F57, 0xFEBC2E, 0x28C840], id: \.self) { Circle().fill(Color(hex: UInt32($0))).frame(width: 12, height: 12) }
                Spacer()
            }
            .padding(14)
            VStack(alignment: .leading, spacing: 11) {
                ForEach(Array(widths.enumerated()), id: \.offset) { i, w in
                    Capsule().fill(colors[i % colors.count].opacity(0.85))
                        .frame(width: 560 * w, height: 7)
                        .padding(.leading, CGFloat([0, 0, 24, 24, 48, 24, 0, 24, 48, 48, 24, 0, 24, 48, 24, 0][i]))
                }
            }
            .padding(.horizontal, 22)
            Spacer()
        }
        .background(Color(hex: 0x1E1F24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.08)))
        .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
    }
}
