import SwiftUI

/// Dictation capsule shown near the text caret (implementation.md Step 4.5).
@MainActor @Observable
public final class CapsuleModel {
    public enum Phase: Sendable, Equatable { case listening, finishing, inserted, failed(String) }
    public var phase: Phase = .listening
    public var level: Double = 0
    public var preview: String = ""
    public var onCancel: () -> Void = {}
    public init() {}
}

public struct CapsuleView: View {
    @Bindable var model: CapsuleModel
    public init(model: CapsuleModel) { self.model = model }

    public var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Glow(mode: .live, level: model.level).frame(width: 70, height: 50).opacity(0.9)
                bars
            }
            .frame(width: 34, height: 26)
            Text(label).font(OmiTheme.label(13)).foregroundStyle(.white.opacity(0.92)).lineLimit(1)
            if !model.preview.isEmpty, model.phase == .listening {
                Text(String(model.preview.suffix(60))).font(OmiTheme.body(13)).foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1).truncationMode(.head).frame(maxWidth: 260, alignment: .leading)
            }
            Button(action: model.onCancel) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(0.6))
                    .frame(width: 18, height: 18).background(.white.opacity(0.08), in: Circle())
            }.buttonStyle(.plain).accessibilityLabel("Cancel dictation")
        }
        .padding(.leading, 10).padding(.trailing, 8).frame(height: 38)
        .background(Color(hex: 0x161618), in: Capsule())
        .overlay(Capsule().strokeBorder(.white.opacity(0.1)))
        .clipShape(Capsule())
        .shadow(color: .black.opacity(0.5), radius: 14, y: 8)
        .padding(16)
        .animation(.easeOut(duration: 0.15), value: model.phase)
    }

    private var label: String {
        switch model.phase {
        case .listening: "Dictating · tap ⌃ to insert"
        case .finishing: "Cleaning up…"
        case .inserted: "Inserted"
        case .failed(let why): why
        }
    }

    private var bars: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<6, id: \.self) { i in
                let base: [Double] = [0.35, 0.75, 1, 0.55, 0.85, 0.35]
                Capsule().fill(.white).frame(width: 3, height: max(4, 16 * base[i] * (0.25 + 0.75 * model.level)))
            }
        }
    }
}
