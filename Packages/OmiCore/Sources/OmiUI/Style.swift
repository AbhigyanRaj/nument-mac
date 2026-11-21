import AppKit
import SwiftUI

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
    /// Omi's voice colours (used by the orb and small accents).
    public static let voice: [Color] = [Color(hex: 0x5E8BFF), Color(hex: 0xA46BFF), Color(hex: 0xFF6FA8), Color(hex: 0xFFA25E)]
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
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: shape)
                .overlay(shape.strokeBorder(OmiColor.separator, lineWidth: 0.5))
        } else {
            content.glassEffect(Glass.regular.tint(tint).interactive(interactive), in: shape)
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
            .background(color.gradient, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// Wrapping layout for chips.
public struct FlowLayout: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat
    public init(spacing: CGFloat = 8, lineSpacing: CGFloat = 8) { self.spacing = spacing; self.lineSpacing = lineSpacing }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let h = rows.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(rows.count - 1, 0))
        let w = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? w, height: h)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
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
