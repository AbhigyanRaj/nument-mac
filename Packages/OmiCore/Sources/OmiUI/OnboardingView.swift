import SwiftUI

/// First-run onboarding (implementation.md Step 29.1). Permission checks/requests are injected by the app.
@MainActor @Observable
public final class OnboardingModel {
    public enum Step: Int, CaseIterable, Sendable { case welcome, permissions, voice, chrome, tryIt, done }
    public var step: Step = .welcome
    public var micAllowed = false
    public var inputMonitoringAllowed = false
    public var accessibilityAllowed = false
    public var screenAllowed = false
    public var requestScreen: () -> Void = {}
    public var triedIt = false
    public var name = ""
    /// "Send error reports" (off unless the owner ticks it on the last step).
    public var sendErrorReports = false
    // Voice
    public struct VoiceOption: Identifiable, Sendable, Equatable {
        public let id: String, name: String, detail: String
        public init(id: String, name: String, detail: String) { self.id = id; self.name = name; self.detail = detail }
    }
    public var voices: [VoiceOption] = []
    public var chosenVoice = ""
    public var previewVoice: (String) -> Void = { _ in }
    public var chooseVoice: (String) -> Void = { _ in }
    // Voice ID (3 short phrases; also tunes the wake word to your voice)
    public static let enrollPhrases = ["Hey Omi, what's on my calendar today?", "Omi, play some music.", "Hey Omi, remind me to call Mom at six."]
    public var enrollAvailable = false
    public var enrolled: [Bool] = [false, false, false]
    public var recordingIndex: Int?
    public var enrollMessage = ""
    public var recordPhrase: (Int) -> Void = { _ in }
    // Chrome
    public var chromeConnected = false
    public var openChromeExtensions: () -> Void = {}
    public var revealExtension: () -> Void = {}
    /// Per-profile setup (the same rows as Settings → Chrome).
    public var chrome = ChromeSetupModel()

    public var requestMic: () -> Void = {}
    public var requestInputMonitoring: () -> Void = {}
    public var openAccessibility: () -> Void = {}
    public var finish: (String) -> Void = { _ in }
    public init() {}

    /// Microphone, Accessibility and Input Monitoring are needed; Screen Recording is optional.
    public var requiredPermissionsGranted: Bool { micAllowed && accessibilityAllowed && inputMonitoringAllowed }
    /// Closes the window without finishing (Esc / ⌘W).
    public var close: () -> Void = {}

    public func next() { if let n = Step(rawValue: step.rawValue + 1) { step = n } }
    public func back() { if let p = Step(rawValue: step.rawValue - 1) { step = p } }
}

/// Setup: one glass surface (the window itself), six quiet steps. Each step: a large symbol, a title, one
/// sentence, at most one interactive element, and one primary button at the bottom.
public struct OnboardingView: View {
    @Bindable var model: OnboardingModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @State private var forward = true
    public init(model: OnboardingModel) { self.model = model }

    public static let size = CGSize(width: 620, height: 520)
    static let radius: CGFloat = 30

    public var body: some View {
        VStack(spacing: 0) {
            topBar
            ZStack {
                page
                    .id(model.step)
                    .transition(reduceMotion ? .opacity : .asymmetric(
                        insertion: .opacity.combined(with: .offset(x: forward ? 40 : -40)),
                        removal: .opacity.combined(with: .offset(x: forward ? -40 : 40))))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .omiGlass(in: RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
        .omiPaletteText()
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.45, dampingFraction: 0.86), value: model.step)
    }

    private func go(_ forward: Bool) {
        self.forward = forward
        forward ? model.next() : model.back()
    }

    // MARK: chrome

    private var topBar: some View {
        ZStack {
            HStack {
                if model.step != .welcome {
                    Button { go(false) } label: {
                        Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold)).foregroundStyle(.tertiary)
                            .frame(width: 30, height: 30).contentShape(Circle())
                    }
                    .buttonStyle(HoverCircleStyle()).accessibilityLabel("Back")
                    .transition(.opacity)
                }
                Spacer()
            }
            progress
        }
        .padding(.horizontal, 16).padding(.top, 14)
        .frame(height: 48)
    }

    private var progress: some View {
        HStack(spacing: 4) {
            ForEach(OnboardingModel.Step.allCases, id: \.self) { s in
                Capsule()
                    .fill(s.rawValue <= model.step.rawValue ? AnyShapeStyle(.primary) : AnyShapeStyle(.quaternary))
                    .frame(width: 18, height: 3)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Step \(model.step.rawValue + 1) of \(OnboardingModel.Step.allCases.count)")
    }

    // MARK: steps

    @ViewBuilder private var page: some View {
        switch model.step {
        case .welcome:
            step("waveform", "Hi, I'm Omi", "Your Mac, by voice. What should I call you?") {
                VStack(spacing: 6) {
                    TextField("Your name", text: $model.name)
                        .textFieldStyle(.plain).font(.system(size: 18)).multilineTextAlignment(.center)
                        .frame(width: 240)
                        .onSubmit { if hasName { go(true) } }
                    Rectangle().fill(.quaternary).frame(width: 240, height: 1)
                }
            } bottom: {
                primary("Continue", enabled: hasName) { go(true) }
            }
        case .permissions:
            step("lock.shield", "A few permissions", "Omi asks once. Everything stays on this Mac.") {
                VStack(spacing: 11) {
                    permissionRow("mic", "Microphone", "To hear you", granted: model.micAllowed, run: model.requestMic)
                    permissionRow("accessibility", "Accessibility", "To type and click", granted: model.accessibilityAllowed,
                                  run: model.openAccessibility)
                    permissionRow("keyboard", "Input Monitoring", "To notice your keys", granted: model.inputMonitoringAllowed,
                                  run: model.requestInputMonitoring)
                    permissionRow("rectangle.dashed", "Screen Recording", "Optional, to see apps", granted: model.screenAllowed,
                                  run: model.requestScreen)
                }
                .frame(width: 400)
            } bottom: {
                primary("Continue", enabled: model.requiredPermissionsGranted) { go(true) }
            }
        case .voice:
            step("person.wave.2", "Your voice", "Pick how Omi sounds, then teach it how you sound.") {
                VStack(spacing: 22) {
                    HStack(spacing: 8) {
                        ForEach(model.voices) { v in voiceChip(v) }
                    }
                    teachLine
                }
            } bottom: {
                let taught = model.enrolled.allSatisfy { $0 }
                if !taught { skipBalance }
                primary("Continue") { go(true) }
                if !taught { skip { go(true) } }
            }
        case .chrome:
            step("globe", "Omi in Chrome", "Optional. Read pages, switch tabs, play YouTube.") {
                chromeRows.frame(width: 420)
            } bottom: {
                let connected = model.chromeConnected || model.chrome.anyConnected
                if !connected { skipBalance }
                primary("Continue") { go(true) }
                if !connected { skip { go(true) } }
            }
        case .tryIt:
            step("sparkles", "Try it", "Say \u{201C}Hey Omi\u{201D}, or tap a key.") {
                HStack(spacing: 28) {
                    keycap("\u{2325}", "Talk")
                    keycap("\u{2303}", "Dictate")
                }
                .overlay(alignment: .bottom) {
                    if model.triedIt {
                        Label("Nice.", systemImage: "checkmark.circle.fill").font(.system(size: 12, weight: .medium))
                            .foregroundStyle(OmiColor.green).offset(y: 30).transition(.opacity)
                    }
                }
            } bottom: {
                primary("Continue") { go(true) }
            }
        case .done:
            step("checkmark.circle", "You're all set", "Omi lives in your menu bar.", symbolColor: OmiColor.green) {
                EmptyView()
            } bottom: {
                primary("Done") { model.finish(model.name) }
            } footer: {
                Toggle(isOn: $model.sendErrorReports) {
                    Text("Send error reports when something fails. Names masked, never audio.")
                        .font(.system(size: 11)).foregroundStyle(.tertiary)
                }
                .toggleStyle(.checkbox).controlSize(.small)
            }
        }
    }

    private var hasName: Bool { !model.name.trimmingCharacters(in: .whitespaces).isEmpty }

    // MARK: layout

    private func step<C: View, B: View, F: View>(
        _ symbol: String, _ title: String, _ sentence: String, symbolColor: Color? = nil,
        @ViewBuilder content: () -> C, @ViewBuilder bottom: () -> B, @ViewBuilder footer: () -> F = { EmptyView() }
    ) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 8).frame(maxHeight: 26)
            BouncingSymbol(name: symbol, color: symbolColor).frame(height: 72)
            Text(title).font(.system(size: 30, weight: .semibold)).tracking(-0.4)
                .multilineTextAlignment(.center).padding(.top, 20)
            Text(sentence).font(.system(size: 14)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: 400).padding(.top, 8)
                .fixedSize(horizontal: false, vertical: true)
            content().padding(.top, 26)
            Spacer(minLength: 16)
            HStack(spacing: 16) { bottom() }
                .frame(maxWidth: .infinity)
            footer().padding(.top, 14)
        }
        .padding(.horizontal, 48).padding(.bottom, 30)
    }

    /// Primary action: white on dark, near-black on light. Never blue.
    private func primary(_ title: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title) }
            .buttonStyle(SetupPillStyle())
            .disabled(!enabled)
            .keyboardShortcut(.defaultAction)
    }

    /// Quiet "Skip" to the right of the primary button (optional steps only).
    private func skip(_ action: @escaping () -> Void) -> some View {
        Button("Skip", action: action).buttonStyle(.plain).font(.system(size: 13)).foregroundStyle(.secondary)
            .frame(width: 44, alignment: .leading)
    }

    /// Keeps the primary pill centred when a Skip sits beside it.
    private var skipBalance: some View { Color.clear.frame(width: 44, height: 1) }

    private func permissionRow(_ symbol: String, _ name: String, _ reason: String, granted: Bool,
                               run: @escaping () -> Void) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 17, weight: .regular)).symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary).frame(width: 26)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 14, weight: .medium))
                Text(reason).font(.system(size: 12)).foregroundStyle(.tertiary)
            }
            Spacer()
            ZStack(alignment: .trailing) {
                if granted {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 20)).foregroundStyle(OmiColor.green)
                        .transition(.scale(scale: 0.5).combined(with: .opacity))
                } else {
                    Button("Allow", action: run).buttonStyle(FillChipStyle(height: 28))
                        .transition(.opacity)
                }
            }
            .frame(width: 70, alignment: .trailing)
            .animation(.spring(response: 0.35, dampingFraction: 0.7), value: granted)
        }
    }

    private func voiceChip(_ v: OnboardingModel.VoiceOption) -> some View {
        let chosen = model.chosenVoice == v.id
        return Button {
            model.chosenVoice = v.id; model.chooseVoice(v.id); model.previewVoice(v.id)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: chosen ? "speaker.wave.2.fill" : "play.fill").font(.system(size: 10, weight: .semibold))
                Text(v.name).font(.system(size: 13, weight: .medium))
            }
            .foregroundStyle(chosen ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 14).frame(height: 32)
            .background(Color.primary.opacity(chosen ? 0.14 : 0.06), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(v.detail)
    }

    /// One line at a time: the next phrase to say, a Record capsule and how many are done.
    @ViewBuilder private var teachLine: some View {
        let next = model.enrolled.firstIndex(of: false)
        VStack(spacing: 10) {
            Text("Teach Omi your voice").font(.system(size: 12, weight: .medium)).foregroundStyle(.tertiary)
            if let i = next {
                Text("\u{201C}\(OnboardingModel.enrollPhrases[i])\u{201D}").font(.system(size: 15))
                    .multilineTextAlignment(.center).contentTransition(.opacity)
                HStack(spacing: 10) {
                    Button(model.recordingIndex == i ? "Listening" : "Record") { model.recordPhrase(i) }
                        .buttonStyle(FillChipStyle(height: 28))
                        .disabled(model.recordingIndex != nil || !model.enrollAvailable)
                    HStack(spacing: 4) {
                        ForEach(0..<3, id: \.self) { k in
                            Circle().fill(model.enrolled[k] ? AnyShapeStyle(OmiColor.green) : AnyShapeStyle(.quaternary))
                                .frame(width: 6, height: 6)
                        }
                    }
                }
            } else {
                Label("Omi knows your voice", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .medium)).foregroundStyle(OmiColor.green)
            }
            if !model.enrollMessage.isEmpty {
                Text(model.enrollMessage).font(.system(size: 11.5)).foregroundStyle(.tertiary)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: model.enrolled)
    }

    @ViewBuilder private var chromeRows: some View {
        let c = model.chrome
        if c.chromeInstalled, !c.profiles.isEmpty {
            VStack(spacing: 14) {
                ForEach(c.profiles.prefix(4)) { p in
                    HStack(spacing: 12) {
                        Text(String(p.name.prefix(1)).uppercased()).font(.system(size: 13, weight: .semibold))
                            .frame(width: 30, height: 30).background(Color.primary.opacity(0.1), in: Circle())
                        VStack(alignment: .leading, spacing: 1) {
                            Text(p.name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                            Text(p.email.isEmpty ? "Not signed in" : p.email).font(.system(size: 12)).foregroundStyle(.tertiary).lineLimit(1)
                        }
                        Spacer()
                        if p.connected {
                            Image(systemName: "checkmark.circle.fill").font(.system(size: 20)).foregroundStyle(OmiColor.green)
                                .transition(.scale(scale: 0.5).combined(with: .opacity))
                        } else if c.settingUp == p.id {
                            ProgressView().controlSize(.small)
                        } else {
                            Button("Set up") { c.setUp(p.id) }.buttonStyle(FillChipStyle(height: 28))
                        }
                    }
                }
                if let id = c.settingUp, let p = c.profiles.first(where: { $0.id == id }), !p.connected {
                    Text("In Chrome: turn on Developer mode, click Load unpacked, then \u{2318}\u{21E7}G and \u{2318}V. The folder path is copied.")
                        .font(.system(size: 11.5)).foregroundStyle(.tertiary).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: c.profiles)
            .animation(.easeOut(duration: 0.2), value: c.settingUp)
        } else {
            VStack(spacing: 12) {
                Text(c.chromeInstalled ? "Open Chrome once, then come back." : "Chrome isn't installed.")
                    .font(.system(size: 13)).foregroundStyle(.tertiary)
                if c.chromeInstalled {
                    Button("Open Extensions", action: model.openChromeExtensions).buttonStyle(FillChipStyle(height: 28))
                }
            }
        }
    }

    private func keycap(_ key: String, _ label: String) -> some View {
        VStack(spacing: 10) {
            Text(key).font(.system(size: 30, weight: .regular))
                .frame(width: 76, height: 76)
                .omiGlass(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            Text(label).font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
        }
    }
}

/// Setup's primary pill: white on dark, near-black on light.
struct SetupPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { SetupPillBody(configuration: configuration) }
    private struct SetupPillBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.colorScheme) private var scheme
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                .frame(minWidth: 200).frame(height: 40)
                .padding(.horizontal, 8)
                .background(scheme == .dark ? Color.white : Color(hex: 0x1D1D1F), in: Capsule())
                .opacity(enabled ? (configuration.isPressed ? 0.85 : 1) : 0.3)
                .scaleEffect(configuration.isPressed ? 0.98 : 1)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
        }
    }
}

/// The step's large symbol; bounces once when the step appears (not under Reduce Motion).
struct BouncingSymbol: View {
    let name: String
    let color: Color?
    @State private var bump = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Image(systemName: name)
            .font(.system(size: 60, weight: .light))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.primary))
            .symbolEffect(.bounce, value: bump)
            .onAppear {
                guard !reduceMotion else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { bump += 1 }
            }
            .accessibilityHidden(true)
    }
}
