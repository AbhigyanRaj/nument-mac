import SwiftUI

/// One Chrome profile (from Chrome's Local State) in Settings → Chrome and onboarding.
public struct ChromeProfileRow: Identifiable, Sendable, Equatable {
    /// Chrome's profile folder ("Default", "Profile 1").
    public let id: String
    public var name: String
    public var email: String
    /// The Omi extension in this profile is talking to Omi.
    public var connected: Bool
    public init(id: String, name: String, email: String, connected: Bool) {
        self.id = id; self.name = name; self.email = email; self.connected = connected
    }
}

/// Chrome setup without the Web Store: per profile, "Set up" opens chrome://extensions in that profile and copies
/// the extension folder's path; a two-step card says what to click. The app fills `profiles` and refreshes
/// `connected` while the page is visible.
@MainActor @Observable
public final class ChromeSetupModel {
    public var profiles: [ChromeProfileRow] = []
    /// Profile folder whose instruction card is open.
    public var settingUp: String?
    public var chromeInstalled = true
    /// "Set up" for one profile (open Chrome there, copy the folder path).
    public var onSetUp: (String) -> Void = { _ in }
    /// Copies the extension folder path again.
    public var onCopyPath: () -> Void = {}
    public init() {}

    public var anyConnected: Bool { profiles.contains { $0.connected } }

    public func setUp(_ profile: String) {
        settingUp = profile
        onSetUp(profile)
    }
}

/// The profile rows plus the instruction card, shared by Settings and onboarding.
public struct ChromeProfilesList: View {
    @Bindable var model: ChromeSetupModel
    /// Onboarding: no card chrome around the rows, tighter spacing.
    var compact: Bool

    public init(model: ChromeSetupModel, compact: Bool = false) {
        self.model = model
        self.compact = compact
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 12) {
            if !model.chromeInstalled {
                message("Google Chrome isn't installed. Install it, then come back here.")
            } else if model.profiles.isEmpty {
                message("No Chrome profiles found yet. Open Chrome once, then come back here.")
            } else if compact {
                // Onboarding has a fixed window: scroll when there are many profiles.
                let estimate = CGFloat(model.profiles.count) * 47 + (model.settingUp == nil ? 0 : 150)
                ScrollView { rows }.frame(height: min(estimate, 290)).scrollBounceBehavior(.basedOnSize)
            } else {
                rows
            }
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(model.profiles) { p in
                VStack(alignment: .leading, spacing: 0) {
                    row(p)
                    if model.settingUp == p.id, !p.connected { instructions(p).padding(.bottom, 12) }
                }
                .overlay(alignment: .bottom) { Rectangle().fill(OmiColor.separator.opacity(0.7)).frame(height: 0.5) }
            }
        }
        .padding(.horizontal, compact ? 14 : 20).padding(.vertical, 2)
        .background(compact ? OmiColor.fill : OmiColor.groupFill, in: RoundedRectangle(cornerRadius: compact ? 14 : 12))
        .overlay(RoundedRectangle(cornerRadius: compact ? 14 : 12).strokeBorder(OmiColor.groupStroke, lineWidth: 0.5))
    }

    private func row(_ p: ChromeProfileRow) -> some View {
        HStack(spacing: 12) {
            Text(String(p.name.prefix(1)).uppercased())
                .font(OmiType.label(13)).foregroundStyle(Color.accentColor)
                .frame(width: 28, height: 28).background(Color.accentColor.opacity(0.14), in: Circle())
            VStack(alignment: .leading, spacing: 1) {
                Text(p.name).font(OmiType.body(compact ? 14 : 15).weight(.medium)).foregroundStyle(OmiColor.primary)
                Text(p.email.isEmpty ? "Not signed in" : p.email).font(OmiType.meta(12.5)).foregroundStyle(OmiColor.secondary)
            }
            Spacer()
            if p.connected {
                Badge("Connected ✓", tone: .green)
            } else {
                Button(model.settingUp == p.id ? "Open again" : "Set up") { model.setUp(p.id) }
                    .buttonStyle(SoftButtonStyle())
            }
        }
        .padding(.vertical, compact ? 9 : 12)
    }

    private func instructions(_ p: ChromeProfileRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Chrome is open on the extensions page in \(p.name). The folder path is copied.")
                .font(OmiType.meta(12.5)).foregroundStyle(OmiColor.secondary).fixedSize(horizontal: false, vertical: true)
            step(1) { Text("Turn on \(Text("Developer mode").bold()) (top right)") }
            step(2) { Text("Click \(Text("Load unpacked").bold()), press ⌘⇧G, paste (⌘V), Enter") }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting for Chrome to connect").font(OmiType.meta(12.5)).foregroundStyle(OmiColor.secondary)
                Spacer()
                Button("Copy path again", action: model.onCopyPath).buttonStyle(.link).font(OmiType.meta(12.5))
            }
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.14).opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.3)))
    }

    private func step(_ n: Int, _ text: () -> Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(n)").font(OmiType.label(12)).foregroundStyle(Color.accentColor)
                .frame(width: 20, height: 20).background(OmiColor.groupFill, in: Circle())
            text().font(OmiType.body(13.5)).foregroundStyle(OmiColor.primary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).font(OmiType.body()).foregroundStyle(OmiColor.secondary)
            .padding(.horizontal, compact ? 14 : 20).padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(compact ? OmiColor.fill : OmiColor.groupFill, in: RoundedRectangle(cornerRadius: compact ? 14 : 12))
            .overlay(RoundedRectangle(cornerRadius: compact ? 14 : 12).strokeBorder(OmiColor.groupStroke, lineWidth: 0.5))
    }
}
