import AppKit
import SwiftUI

// Back-compat for macOS 14 and 15: Liquid Glass (26), MeshGradient and Color.mix (15) fall back to close lookalikes.

extension Color {
    func omiMix(with other: Color, by t: Double) -> Color {
        if #available(macOS 15.0, *) { return mix(with: other, by: t) }
        let a = NSColor(self).usingColorSpace(.sRGB) ?? .gray, b = NSColor(other).usingColorSpace(.sRGB) ?? .gray
        return Color(nsColor: a.blended(withFraction: CGFloat(t), of: b) ?? a)
    }
}

extension View {
    @ViewBuilder func omiGlassID(_ id: some Hashable & Sendable, in ns: Namespace.ID) -> some View {
        if #available(macOS 26.0, *) { glassEffectID(id, in: ns) } else { self }
    }

    /// Plain glass in `shape`; frosted material before macOS 26.
    @ViewBuilder func omiPlainGlass<S: Shape>(interactive: Bool, in shape: S) -> some View {
        if #available(macOS 26.0, *) { glassEffect(Glass.regular.interactive(interactive), in: shape) } else { omiFrosted(in: shape) }
    }

    func omiFrosted<S: Shape>(in shape: S) -> some View {
        background(.regularMaterial, in: shape)
            .overlay(shape.stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
    }
}

struct OmiGlassContainer<Content: View>: View {
    let spacing: CGFloat
    @ViewBuilder let content: () -> Content
    var body: some View {
        if #available(macOS 26.0, *) { GlassEffectContainer(spacing: spacing, content: content) } else { content() }
    }
}
