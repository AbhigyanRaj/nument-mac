import SwiftUI

/// Dictation capsule (implementation.md Step 4.5): next to the text cursor when the app reports it,
/// otherwise docked at the bottom centre of the screen.
@MainActor @Observable
public final class CapsuleModel {
    public enum Phase: Sendable, Equatable { case listening, finishing, inserted, failed(String) }
    public var phase: Phase = .listening
    public var level: Double = 0
    public var preview: String = ""
    /// Bottom-centre placement (no caret): a little roomier.
    public var docked = false
    /// A small label on the right while dictating ("Polished").
    public var badge: String?
    public var onCancel: () -> Void = {}
    public init() {}
}

public struct CapsuleView: View {
    @Bindable var model: CapsuleModel
    public init(model: CapsuleModel) { self.model = model }

    public var body: some View {
        HStack(spacing: 10) {
            indicator.frame(width: 26, height: 22)
            content
                .frame(minWidth: model.docked ? 150 : 96, maxWidth: model.docked ? 380 : 280, alignment: .leading)
            trailing
        }
        .padding(.leading, 12).padding(.trailing, 7)
        .frame(height: model.docked ? 40 : 34)
        .background(Color(hex: 0x141416).opacity(0.96), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.09)))
        .clipShape(Capsule())
        .fixedSize()
        .animation(.easeOut(duration: 0.18), value: model.phase)
        .animation(.easeOut(duration: 0.12), value: model.preview)
    }

    // MARK: Pieces

    @ViewBuilder private var indicator: some View {
        switch model.phase {
        case .listening: bars
        case .finishing: ProgressView().controlSize(.small).tint(.white).scaleEffect(0.75)
        case .inserted: Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(OmiTheme.accent)
        case .failed: Image(systemName: "exclamationmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Color(hex: 0xFF8A65))
        }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .listening:
            if model.preview.isEmpty {
                Text("Listening…").font(OmiTheme.body(13)).foregroundStyle(.white.opacity(0.55))
            } else {
                // Latest words, fading out on the left as the sentence grows.
                Text(String(model.preview.suffix(model.docked ? 70 : 48)))
                    .font(OmiTheme.body(13)).foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1).truncationMode(.head)
                    .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.14)],
                                         startPoint: .leading, endPoint: .trailing))
            }
        case .finishing: Text("Polishing…").font(OmiTheme.body(13)).foregroundStyle(.white.opacity(0.7))
        case .inserted: Text("Inserted").font(OmiTheme.body(13)).foregroundStyle(.white.opacity(0.9))
        case .failed(let why): Text(why).font(OmiTheme.body(13)).foregroundStyle(.white.opacity(0.9)).lineLimit(1)
        }
    }

    @ViewBuilder private var trailing: some View {
        if model.phase == .listening {
            HStack(spacing: 6) {
                if let badge = model.badge {
                    Text(badge).font(.system(size: 11, weight: .semibold)).foregroundStyle(OmiTheme.accent)
                        .padding(.horizontal, 7).frame(height: 20).background(OmiTheme.accent.opacity(0.18), in: Capsule())
                }
                Text("⌃").font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(0.75))
                    .frame(width: 20, height: 20).background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
                    .help("Tap Control to insert")
                Button(action: model.onCancel) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white.opacity(0.55))
                        .frame(width: 20, height: 20).background(.white.opacity(0.07), in: Circle())
                }.buttonStyle(.plain).accessibilityLabel("Cancel dictation").help("Cancel (esc)")
            }
        }
    }

    private var bars: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<5, id: \.self) { i in
                let base: [Double] = [0.45, 0.8, 1, 0.7, 0.4]
                Capsule().fill(OmiTheme.accent.opacity(0.95))
                    .frame(width: 3, height: max(3, 18 * base[i] * (0.18 + 0.82 * model.level)))
                    .animation(.easeOut(duration: 0.09), value: model.level)
            }
        }
    }
}
