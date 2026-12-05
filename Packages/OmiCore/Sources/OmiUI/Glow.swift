import SwiftUI

/// The signature sunrise glow at the top of the panel. Reacts to the mic level while listening.
public struct Glow: View {
    public enum Mode: Sendable, Equatable { case live, calm, cool, warm }
    var mode: Mode
    var level: Double          // 0…1, already smoothed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(mode: Mode, level: Double = 0) { self.mode = mode; self.level = level }

    public var body: some View {
        Group {
            if mode == .live && !reduceMotion {
                TimelineView(.animation(minimumInterval: 1 / 30)) { ctx in
                    gradient(phase: ctx.date.timeIntervalSinceReferenceDate)
                }
            } else {
                gradient(phase: 0)
            }
        }
        .blur(radius: 34)
        .opacity(opacity)
        .mask(LinearGradient(stops: [.init(color: .black, location: 0.35), .init(color: .clear, location: 0.92)],
                             startPoint: .top, endPoint: .bottom))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var opacity: Double {
        switch mode {
        case .live: 0.6 + 0.35 * level
        case .calm: 0.38
        case .cool, .warm: 0.7
        }
    }

    private var colors: [Color] {
        switch mode {
        case .live, .calm: [OmiTheme.orange, OmiTheme.apricot, OmiTheme.periwinkle]
        case .cool: [OmiTheme.periwinkle, Color(hex: 0xC7D2FE), OmiTheme.periwinkle]
        case .warm: [Color(hex: 0xFBBF24), OmiTheme.apricot, Color(hex: 0xFBBF24)]
        }
    }

    @ViewBuilder private func gradient(phase: Double) -> some View {
        if #available(macOS 15.0, *) { mesh(phase: phase) } else {
            LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
                .hueRotation(.degrees(sin(phase) * 8)).scaleEffect(x: 1.25, y: 1 + level * 0.25)
        }
    }

    @available(macOS 15.0, *)
    private func mesh(phase: Double) -> some View {
        let s = Float(sin(phase * 1.3) * 0.06 * (0.4 + level))
        let c = Float(cos(phase * 0.9) * 0.05 * (0.4 + level))
        return MeshGradient(width: 3, height: 2, points: [
            [0, 0], [0.5 + s, 0], [1, 0],
            [0, 1], [0.5 + c, 1], [1, 1],
        ], colors: [
            colors[0], colors[1], colors[2],
            colors[0].opacity(0.6), colors[1].opacity(0.6), colors[2].opacity(0.6),
        ])
        .scaleEffect(x: 1.25, y: 1 + level * 0.25)
    }
}
