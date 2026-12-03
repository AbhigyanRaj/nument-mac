import SwiftUI

// Drawing kit for the coming-soon teasers: timing curves, a small pen over GraphicsContext, the teaser palette and
// Omi's on-screen cursor (copied from App/Windows/OmiCursorOverlay.swift, which OmiUI can't import).

/// Timing helpers. Every teaser is a pure function of `t` (seconds into its loop), so a frame can be rendered
/// for any time (snapshots, the Reduce Motion still).
enum TK {
    static func clamp(_ x: Double) -> Double { min(max(x, 0), 1) }
    /// Linear 0 → 1 between `a` and `b`.
    static func lin(_ t: Double, _ a: Double, _ b: Double) -> Double { clamp((t - a) / max(b - a, 0.0001)) }
    /// Ease in-out (cubic).
    static func io(_ t: Double, _ a: Double, _ b: Double) -> Double {
        let x = lin(t, a, b)
        return x < 0.5 ? 4 * x * x * x : 1 - pow(-2 * x + 2, 3) / 2
    }
    /// Ease out (cubic).
    static func out(_ t: Double, _ a: Double, _ b: Double) -> Double { 1 - pow(1 - lin(t, a, b), 3) }
    /// Back-out: a small overshoot, for things that pop in.
    static func pop(_ t: Double, _ a: Double, _ b: Double) -> Double {
        let x = lin(t, a, b), c1 = 1.70158, c3 = c1 + 1
        return 1 + c3 * pow(x - 1, 3) + c1 * pow(x - 1, 2)
    }
    /// 0 → 1 → 0: in over `d` from `a`, out over `d` ending at `b`.
    static func span(_ t: Double, _ a: Double, _ b: Double, fade d: Double = 0.25) -> Double {
        min(out(t, a, a + d), 1 - lin(t, b - d, b))
    }
    static func lerp(_ a: CGFloat, _ b: CGFloat, _ k: Double) -> CGFloat { a + (b - a) * CGFloat(k) }
    static func lerp(_ a: CGPoint, _ b: CGPoint, _ k: Double) -> CGPoint { CGPoint(x: lerp(a.x, b.x, k), y: lerp(a.y, b.y, k)) }
    /// A point on a quadratic curve from `a` to `b` bending through `c`.
    static func curve(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, _ k: Double) -> CGPoint {
        let u = CGFloat(1 - k), v = CGFloat(k)
        return CGPoint(x: u * u * a.x + 2 * u * v * c.x + v * v * b.x, y: u * u * a.y + 2 * u * v * c.y + v * v * b.y)
    }
}

/// An sRGB colour as numbers, so the cursor can pick its label ink from the tint's brightness.
struct RGB: Sendable, Equatable {
    var r: Double, g: Double, b: Double
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    init(hex: UInt32) {
        r = Double((hex >> 16) & 0xFF) / 255; g = Double((hex >> 8) & 0xFF) / 255; b = Double(hex & 0xFF) / 255
    }
    var color: Color { Color(.sRGB, red: r, green: g, blue: b) }
    var luma: Double { 0.299 * r + 0.587 * g + 0.114 * b }
    /// Mixed toward `other` by `k` (0 = self).
    func mix(_ other: RGB, _ k: Double) -> RGB { RGB(r + (other.r - r) * k, g + (other.g - g) * k, b + (other.b - b) * k) }
}

/// Omi's cursor: the same pastel palette, notched arrow and flat name tag as `OmiCursorOverlay` / `CursorView`.
enum OmiCursorStyle {
    static let sky = RGB(0.47, 0.76, 0.96)
    static let butter = RGB(0.98, 0.85, 0.40)
    static let mint = RGB(0.45, 0.78, 0.50)
    static let blush = RGB(0.96, 0.74, 0.74)
    static let blue = RGB(0.27, 0.36, 0.95)
    static let coral = RGB(0.93, 0.45, 0.50)
    /// `OmiCursorOverlay.tint(for:)` order: sky is the main cursor, the rest go to parallel executors.
    static let palette: [RGB] = [sky, butter, mint, blush, blue, coral]

    /// `OmiCursorOverlay.ink(on:)`: a deep shade of the tint on light pastels, white on strong colours.
    static func ink(on tint: RGB) -> RGB {
        tint.luma > 0.6 ? tint.mix(RGB(0, 0, 0), 0.78) : RGB(1, 1, 1)
    }

    /// `CursorView.draw`: the arrow (0,0) (15,6) (7.5,7.5) (6,15) with its tip at `tip`, and the name pill 8 pt right
    /// and 16 pt below the tip. `scale` shrinks both for the small teaser stages.
    static func draw(_ ctx: GraphicsContext, tip: CGPoint, tint: RGB, label: String?, scale s: CGFloat = 1, opacity: Double = 1) {
        guard opacity > 0.01 else { return }
        var c = ctx
        c.opacity = opacity
        var shadowed = c
        shadowed.addFilter(.shadow(color: .black.opacity(0.18), radius: 1.6 * s, x: 0, y: 0.6 * s))
        var arrow = Path()
        arrow.addLines([(0, 0), (15, 6), (7.5, 7.5), (6, 15)].map { CGPoint(x: tip.x + $0.0 * s, y: tip.y + $0.1 * s) })
        arrow.closeSubpath()
        shadowed.fill(arrow, with: .color(tint.color))
        guard let label, !label.isEmpty else { return }
        let text = c.resolve(Text(label).font(.system(size: 12.5 * s, weight: .medium)).foregroundStyle(ink(on: tint).color))
        let size = text.measure(in: CGSize(width: 400, height: 60))
        let pill = CGRect(x: tip.x + 8 * s, y: tip.y + 16 * s, width: size.width + 20 * s, height: size.height + 8 * s)
        shadowed.fill(Path(roundedRect: pill, cornerRadius: pill.height / 2), with: .color(tint.color))
        c.draw(text, at: CGPoint(x: pill.minX + 10 * s, y: pill.midY), anchor: .leading)
    }

    /// The click ripple: a soft ring that grows from the tip and fades (450 ms).
    static func ripple(_ ctx: GraphicsContext, at p: CGPoint, tint: RGB, age: Double, scale s: CGFloat = 1) {
        guard age >= 0, age < 0.45 else { return }
        let k = age / 0.45
        let r = (5.5 + 16.5 * CGFloat(1 - pow(1 - k, 3))) * s
        let ring = Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
        ctx.fill(ring, with: .color(tint.color.opacity(0.18 * (1 - k))))
        ctx.stroke(ring, with: .color(tint.color.opacity(0.85 * (1 - k))), lineWidth: 1.6 * s)
    }
}

/// A cursor that glides between stops (arriving at each stop's time) and clicks where asked.
struct CursorTrack {
    struct Stop { var t: Double; var p: CGPoint; var click = false }
    var stops: [Stop]
    var travel: Double = 0.42

    func point(_ t: Double) -> CGPoint {
        guard var prev = stops.first else { return .zero }
        for s in stops.dropFirst() {
            if t < s.t {
                let start = max(prev.t, s.t - travel)
                return TK.lerp(prev.p, s.p, TK.io(t, start, s.t))
            }
            prev = s
        }
        return prev.p
    }

    func drawRipples(_ ctx: GraphicsContext, t: Double, tint: RGB, scale: CGFloat) {
        for s in stops where s.click { OmiCursorStyle.ripple(ctx, at: s.p, tint: tint, age: t - s.t, scale: scale) }
    }
}

/// Colours for the teaser stages (light and dark).
struct TeaserInk {
    let dark: Bool
    var ink: Color { dark ? Color(hex: 0xF3F2EE) : Color(hex: 0x1F1F1F) }
    var ink2: Color { dark ? Color(hex: 0xD6D4CF) : Color(hex: 0x3D3D3D) }
    var ink3: Color { dark ? Color(hex: 0xA6A3AD) : Color(hex: 0x6B6B6B) }
    var ink4: Color { dark ? Color(hex: 0x6E6C75) : Color(hex: 0xA3A3A3) }
    var surface: Color { dark ? Color(hex: 0x2A2A31) : .white }
    var soft: Color { dark ? Color(hex: 0x33333B) : Color(hex: 0xF4F4F7) }
    var hairline: Color { dark ? Color.white.opacity(0.09) : Color.black.opacity(0.07) }
    var placeholder: Color { dark ? Color(hex: 0x41414B) : Color(hex: 0xE7E7EE) }
    var accent: Color { dark ? Color(hex: 0x8C9BF2) : Color(hex: 0x556ADC) }
    var stageTop: Color { dark ? Color(hex: 0x1F1F26) : Color(hex: 0xF8F8FC) }
    var stageBottom: Color { dark ? Color(hex: 0x24222E) : Color(hex: 0xF2F0FA) }
    var green: Color { dark ? Color(hex: 0x4ADE80) : Color(hex: 0x16A34A) }
    var red: Color { Color(hex: 0xF0484E) }
}

/// A thin wrapper over GraphicsContext with the shapes the teasers share.
struct Pen {
    var ctx: GraphicsContext
    let ink: TeaserInk

    func opacity(_ a: Double) -> Pen { var p = self; p.ctx.opacity = ctx.opacity * a; return p }

    func text(_ s: String, _ p: CGPoint, size: CGFloat, weight: Paper.Weight = .regular, color: Color? = nil,
              anchor: UnitPoint = .leading) {
        ctx.draw(Text(s).font(Paper.ui(size, weight)).foregroundStyle(color ?? ink.ink), at: p, anchor: anchor)
    }

    func symbol(_ name: String, _ p: CGPoint, size: CGFloat, weight: Font.Weight = .semibold, color: Color, anchor: UnitPoint = .center) {
        ctx.draw(Text(Image(systemName: name)).font(.system(size: size, weight: weight)).foregroundStyle(color), at: p, anchor: anchor)
    }

    func fill(_ r: CGRect, radius: CGFloat, _ color: Color) {
        ctx.fill(Path(roundedRect: r, cornerRadius: radius, style: .continuous), with: .color(color))
    }

    func stroke(_ r: CGRect, radius: CGFloat, _ color: Color, width: CGFloat = 1) {
        ctx.stroke(Path(roundedRect: r.insetBy(dx: width / 2, dy: width / 2), cornerRadius: radius, style: .continuous),
                   with: .color(color), lineWidth: width)
    }

    func circle(_ c: CGPoint, _ r: CGFloat, _ color: Color) {
        ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)), with: .color(color))
    }

    /// A placeholder line of text.
    func bar(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, h: CGFloat = 5, _ color: Color? = nil) {
        guard w > 0.5 else { return }
        fill(CGRect(x: x, y: y - h / 2, width: w, height: h), radius: h / 2, color ?? ink.placeholder)
    }

    /// A soft drop shadow under a card.
    func shadow(_ r: CGRect, radius: CGFloat, strength: Double = 1) {
        var c = ctx
        c.addFilter(.shadow(color: .black.opacity((ink.dark ? 0.35 : 0.09) * strength), radius: 9, x: 0, y: 5))
        c.fill(Path(roundedRect: r, cornerRadius: radius, style: .continuous), with: .color(ink.surface))
    }

    /// A mini Mac window: surface, hairline, traffic lights and a title.
    func window(_ r: CGRect, title: String, radius: CGFloat = 9) {
        shadow(r, radius: radius)
        fill(r, radius: radius, ink.surface)
        stroke(r, radius: radius, ink.hairline)
        for (i, hex) in [UInt32(0xFF5F57), 0xFEBC2E, 0x28C840].enumerated() {
            circle(CGPoint(x: r.minX + 9 + CGFloat(i) * 8, y: r.minY + 9), 2.6, Color(hex: hex).opacity(0.9))
        }
        text(title, CGPoint(x: r.midX, y: r.minY + 9), size: 8, weight: .medium, color: ink.ink3, anchor: .center)
        ctx.fill(Path(CGRect(x: r.minX, y: r.minY + 18, width: r.width, height: 1)), with: .color(ink.hairline))
    }

    /// Omi's mark: three rounded bars (short, tall, short), with an optional live wobble.
    func omiMark(_ c: CGPoint, height h: CGFloat, color: Color, t: Double? = nil) {
        for (i, f) in [0.5, 1.0, 0.5].enumerated() {
            var k = f
            if let t { k = f * (0.75 + 0.25 * sin(t * 7 + Double(i) * 1.9)) }
            let w = h * 0.22, bh = h * CGFloat(k)
            let x = c.x + CGFloat(i - 1) * h * 0.42 - w / 2
            fill(CGRect(x: x, y: c.y - bh / 2, width: w, height: bh), radius: w / 2, color)
        }
    }
}
