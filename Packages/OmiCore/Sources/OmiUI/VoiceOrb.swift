import SwiftUI

/// Omi's voice orb: a soft, glassy sphere of colour that breathes with the microphone level.
/// Listening reacts to `level`; thinking swirls; speaking pulses; idle rests. Static under Reduce Motion.
public struct VoiceOrb: View {
    public enum Mode: Sendable, Equatable { case idle, listening, thinking, speaking, alert, success }
    var mode: Mode
    var level: Double
    var size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(mode: Mode, level: Double = 0, size: CGFloat = 64) {
        self.mode = mode; self.level = level; self.size = size
    }

    public var body: some View {
        Group {
            if reduceMotion || mode == .idle && size < 30 {
                orb(t: 0)
            } else {
                TimelineView(.animation(minimumInterval: 1 / 60)) { ctx in
                    orb(t: ctx.date.timeIntervalSinceReferenceDate)
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var colors: [Color] {
        switch mode {
        case .alert: [Color(hex: 0xFFB340), Color(hex: 0xFF7A45), Color(hex: 0xFFD56B), Color(hex: 0xFF9F40)]
        case .success: [Color(hex: 0x34D399), Color(hex: 0x2DD4BF), Color(hex: 0x60A5FA), Color(hex: 0x34D399)]
        default: OmiColor.voice
        }
    }

    private var speed: Double {
        switch mode {
        case .idle: 0.25
        case .listening: 0.6 + level * 1.4
        case .thinking: 1.6
        case .speaking: 0.9
        case .alert, .success: 0.35
        }
    }

    /// 0…1 energy that drives scale and glow.
    private func energy(_ t: Double) -> Double {
        switch mode {
        case .listening: min(1, level)
        case .speaking: 0.35 + 0.25 * (sin(t * 7.1) * 0.5 + 0.5) * (sin(t * 2.3) * 0.5 + 0.5)
        case .thinking: 0.25 + 0.1 * sin(t * 2.4)
        default: 0.15
        }
    }

    private func orb(t: Double) -> some View {
        let e = energy(t)
        let angle = Angle.degrees((t * speed * 60).truncatingRemainder(dividingBy: 360))
        let c = colors
        return ZStack {
            // Halo
            Circle()
                .fill(AngularGradient(colors: c + [c[0]], center: .center, angle: angle))
                .scaleEffect(0.92 + e * 0.4)
                .blur(radius: size * 0.22)
                .opacity(0.55 + e * 0.35)
            // Body
            ZStack {
                AngularGradient(colors: c + [c[0]], center: .center, angle: angle)
                AngularGradient(colors: [c[2], c[0].opacity(0.0), c[3], c[1].opacity(0.0), c[2]], center: .center,
                                angle: -angle * 1.6)
                    .blendMode(.plusLighter).opacity(0.7)
            }
            .blur(radius: size * 0.08)
            .clipShape(Circle())
            .overlay {
                // Glassy highlight and rim
                Circle().fill(RadialGradient(colors: [.white.opacity(0.85), .white.opacity(0)],
                                             center: UnitPoint(x: 0.32, y: 0.24), startRadius: 0, endRadius: size * 0.42))
                    .blendMode(.softLight)
                Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.7), .white.opacity(0.05)],
                                                     startPoint: .top, endPoint: .bottom), lineWidth: max(0.5, size * 0.015))
            }
            .scaleEffect(0.86 + e * 0.14)
        }
        .compositingGroup()
    }
}
