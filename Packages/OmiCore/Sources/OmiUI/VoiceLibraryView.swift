import SwiftUI

/// One voice in Settings → Voice → Voice library (filled by the app from OmiTTS's catalog; OmiUI stays
/// dependency-free).
public struct VoiceLibraryRow: Identifiable, Hashable, Sendable {
    public enum State: Hashable, Sendable {
        case builtIn, missing, notDownloaded, downloading(Double), ready, failed(String), comingSoon(String)
    }

    /// Voice id ("kokoro:af_heart").
    public let id: String
    public let packID: String
    public let name: String
    /// Model name ("Kokoro 82M").
    public let model: String
    public let badge: String?
    public let pros: String
    public let cons: String
    /// "97 MB"; empty for built-in voices.
    public let size: String
    public let licence: String
    /// Credit line required by the licence, if any.
    public let attribution: String?
    public var state: State
    public var isActive: Bool

    public init(id: String, packID: String, name: String, model: String, badge: String?, pros: String, cons: String,
                size: String, licence: String, attribution: String?, state: State, isActive: Bool) {
        self.id = id; self.packID = packID; self.name = name; self.model = model; self.badge = badge
        self.pros = pros; self.cons = cons; self.size = size; self.licence = licence; self.attribution = attribution
        self.state = state; self.isActive = isActive
    }

    var canSpeak: Bool { state == .ready || state == .builtIn }
}

extension SettingsView {
    /// Settings → Voice: the downloadable voices, then options for the voice in use.
    @ViewBuilder var voiceLibrarySection: some View {
        if !model.voiceLibrary.isEmpty {
            Text("Voice library").font(OmiTheme.body(13).weight(.semibold)).foregroundStyle(OmiTheme.tx3).padding(.top, 8)
            card {
                ForEach(model.voiceLibrary) { r in libraryRow(r) }
            }
            if model.activeVoiceEngine == "phonon" || model.activeVoiceEngine == "pocket" || model.activeVoiceEngine == "supertonic" {
                card {
                    switch model.activeVoiceEngine {
                    case "supertonic":
                        row("Quality vs speed", "\(model.activeVoiceName): fewer steps start sooner, more sound cleaner") {
                            Picker("", selection: $model.supertonicSteps) {
                                Text("Fast").tag(3)
                                Text("Balanced").tag(5)
                                Text("Best").tag(8)
                            }
                            .pickerStyle(.segmented).labelsHidden().frame(width: 220)
                        }
                    case "pocket":
                        row("Expressiveness", "\(model.activeVoiceName): calmer on the left, livelier on the right") {
                            Slider(value: $model.pocketExpressiveness, in: 0...1).frame(width: 200)
                        }
                    default:
                        row("Expressiveness", "\(model.activeVoiceName): calmer on the left, livelier on the right") {
                            Slider(value: $model.phononExpressiveness, in: 0...1).frame(width: 200)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func libraryRow(_ r: VoiceLibraryRow) -> some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(r.name).font(OmiTheme.body(14.5).weight(.medium)).foregroundStyle(OmiTheme.tx)
                    if let badge = r.badge { Badge(badge, tone: .indigo) }
                    if r.isActive { Badge("In use", tone: .green) }
                    Text([r.model, r.size, r.licence].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(OmiTheme.meta(12)).foregroundStyle(OmiTheme.tx4).lineLimit(1)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Label(r.pros, systemImage: "plus").labelStyle(TightLabel()).foregroundStyle(OmiTheme.tx3)
                    Label(r.cons, systemImage: "minus").labelStyle(TightLabel()).foregroundStyle(OmiTheme.tx4)
                }
                .font(OmiTheme.meta(12.5)).lineLimit(1)
                if case .failed(let message) = r.state {
                    Text(message).font(OmiTheme.meta(12.5)).foregroundStyle(OmiTheme.danger)
                } else if let credit = r.attribution, r.canSpeak {
                    Text(credit).font(OmiTheme.meta(11.5)).foregroundStyle(OmiTheme.tx4)
                }
            }
            Spacer(minLength: 8)
            libraryControls(r)
        }
        .padding(.vertical, 12)
        .overlay(alignment: .bottom) { Rectangle().fill(OmiTheme.line).frame(height: 1) }
    }

    @ViewBuilder private func libraryControls(_ r: VoiceLibraryRow) -> some View {
        HStack(spacing: 6) {
            switch r.state {
            case .notDownloaded:
                Button { model.onVoiceLibrary("download", r.id) } label: { Label("Download", systemImage: "arrow.down.circle") }
                    .buttonStyle(SoftButtonStyle())
            case .downloading(let p):
                ProgressView(value: p).progressViewStyle(.linear).tint(OmiTheme.accent).frame(width: 90)
                Text("\(Int(p * 100))%").font(OmiTheme.meta(12)).foregroundStyle(OmiTheme.tx3).monospacedDigit().frame(width: 34, alignment: .trailing)
                Button { model.onVoiceLibrary("cancel", r.id) } label: { Image(systemName: "xmark") }
                    .buttonStyle(SoftButtonStyle()).help("Stop download")
            case .failed:
                Button("Retry") { model.onVoiceLibrary("retry", r.id) }.buttonStyle(SoftButtonStyle())
            case .comingSoon(let why):
                Badge("Coming soon", tone: .gray).help(why)
            case .missing:
                Badge("Not installed", tone: .gray)
            case .ready, .builtIn:
                Button { model.onVoiceLibrary("preview", r.id) } label: { Image(systemName: "play.fill") }
                    .buttonStyle(SoftButtonStyle()).help("Preview")
                if !r.isActive {
                    Button("Use") { model.onVoiceLibrary("use", r.id) }.buttonStyle(SoftButtonStyle())
                }
                if r.state == .ready {
                    DeleteVoiceButton(name: r.model) { model.onVoiceLibrary("delete", r.id) }
                }
            }
        }
    }
}

/// Icon + text with less gap than the default label.
private struct TightLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.font(.system(size: 9, weight: .bold))
            configuration.title
        }
    }
}

/// Trash button that asks first (deleting means downloading again later).
private struct DeleteVoiceButton: View {
    let name: String
    let action: () -> Void
    @State private var asking = false

    var body: some View {
        Button { asking = true } label: { Image(systemName: "trash") }
            .buttonStyle(SoftButtonStyle()).help("Delete download")
            .confirmationDialog("Delete \(name)?", isPresented: $asking) {
                Button("Delete", role: .destructive, action: action)
            } message: {
                Text("Its voices stop working until you download it again.")
            }
    }
}
