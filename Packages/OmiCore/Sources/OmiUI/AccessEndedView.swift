import SwiftUI

/// Shown when Nument stops working for this tester: access revoked, or the server unreachable for over 72 hours.
/// Listening, dictation and the panel stay off until a later check succeeds.
@MainActor @Observable
public final class AccessNoticeModel {
    public enum Kind: Sendable, Equatable { case ended, unreachable }
    public var kind: Kind = .ended
    public var checking = false
    public var onRetry: () -> Void = {}
    public var onQuit: () -> Void = {}
    public init() {}

    public var title: String {
        switch kind {
        case .ended: "Your access to Nument has ended."
        case .unreachable: "Can\u{2019}t reach Nument"
        }
    }

    public var detail: String {
        switch kind {
        case .ended: "Contact the Nument team."
        case .unreachable: "Nument hasn\u{2019}t been able to check your access for 3 days, so it\u{2019}s paused. Connect to the internet and try again."
        }
    }
}

public struct AccessEndedView: View {
    @Bindable var model: AccessNoticeModel
    public init(model: AccessNoticeModel) { self.model = model }

    public static let size = CGSize(width: 440, height: 226)

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Eyebrow(model.kind == .ended ? "Access ended" : "Offline")
            Text(model.title)
                .font(Paper.title(24)).tracking(-0.48)
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 10)
                .accessibilityAddTraits(.isHeader)
            Text(model.detail)
                .font(Paper.ui(13)).foregroundStyle(Paper.ink3).lineSpacing(3.5)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            Spacer(minLength: 18)
            HStack(spacing: 10) {
                Button { model.onRetry() } label: {
                    HStack(spacing: 6) {
                        if model.checking { ProgressView().controlSize(.mini) }
                        Text(model.checking ? "Checking\u{2026}" : "Try again")
                    }
                }
                .buttonStyle(PaperPrimaryStyle())
                .disabled(model.checking)
                .keyboardShortcut(.defaultAction)
                Button("Quit Nument") { model.onQuit() }.buttonStyle(PaperTextStyle())
            }
        }
        .padding(.horizontal, 36).padding(.top, 36).padding(.bottom, 28)
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .background(Paper.surface)
        .environment(\.colorScheme, .light)
        .tint(Paper.accent)
    }
}
