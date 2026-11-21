import AppKit
import SwiftUI

/// First-run onboarding (implementation.md Step 29.1). Permission checks/requests, voices, narration and music are
/// injected by the app; this file only draws.
@MainActor @Observable
public final class OnboardingModel {
    public enum Step: Int, CaseIterable, Sendable { case welcome, name, language, permissions, teach, keys, chrome, done }
    public var step: Step = .welcome {
        didSet { if step != oldValue { onStep(step) } }
    }
    /// Called whenever the step changes (narration, key monitor, mic meter).
    public var onStep: (Step) -> Void = { _ in }

    public var micAllowed = false
    public var inputMonitoringAllowed = false
    public var accessibilityAllowed = false
    public var screenAllowed = false
    public var requestScreen: () -> Void = {}
    public var triedIt = false
    public var name = ""
    /// "Send error reports" (off unless the owner ticks it on the last step).
    public var sendErrorReports = false

    // Languages and voices
    public struct VoiceOption: Identifiable, Sendable, Equatable {
        public let id: String, name: String, detail: String
        public init(id: String, name: String, detail: String) { self.id = id; self.name = name; self.detail = detail }
    }
    public var speaksHindi = false
    public var voices: [VoiceOption] = []
    public var chosenVoice = ""
    public var chooseVoice: (String) -> Void = { _ in }
    /// Hindi voices (Supertonic F1 / M1).
    public var hindiVoices: [VoiceOption] = []
    public var chosenHindiVoice = ""
    public var chooseHindiVoice: (String) -> Void = { _ in }
    /// Plays a short line in that voice (English or Hindi by the voice).
    public var previewVoice: (String) -> Void = { _ in }
    /// The voice whose preview is playing (its speech bubble pulses).
    public var previewing: String?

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

    // Sound: Omi's spoken guide and the ambient music.
    public var soundOn = true
    public var setSound: (Bool) -> Void = { _ in }
    /// Omi is saying this step's line.
    public var guideSpeaking = false

    /// Live microphone level (0…1) for the permissions and teach scenes.
    public var level: Double = 0
    /// Option / Control held right now (the keycaps light up), and whether each was felt at least once.
    public var optionDown = false { didSet { if optionDown { optionFelt = true } } }
    public var controlDown = false { didSet { if controlDown { controlFelt = true } } }
    public var optionFelt = false
    public var controlFelt = false

    public init() {}

    /// Microphone, Accessibility and Input Monitoring are needed; Screen Recording is optional.
    public var requiredPermissionsGranted: Bool { micAllowed && accessibilityAllowed && inputMonitoringAllowed }
    /// Closes the window without finishing (Esc / ⌘W).
    public var close: () -> Void = {}

    public var firstName: String {
        name.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? ""
    }

    public func next() { if let n = Step(rawValue: step.rawValue + 1) { step = n } }
    public func back() { if let p = Step(rawValue: step.rawValue - 1) { step = p } }

    /// What Omi says on each step (short, warm, no dashes).
    public func line(for step: Step) -> String {
        switch step {
        case .welcome: "Hi, I'm Omi. Let's get you set up, it takes about a minute."
        case .name: "First things first. What should I call you?"
        case .language: "Which languages do you speak? And pick a voice you like for me."
        case .permissions: "I need a few permissions to hear you and help on your Mac."
        case .teach: "Read these three lines aloud, so only your voice can wake me."
        case .keys: "Now try your keys. Press option, then control."
        case .chrome: "Want me in Chrome too? Set up a profile, or skip for now."
        case .done: firstName.isEmpty ? "You're all set. Tap option, or just say Hey Omi."
            : "You're all set, \(firstName). Tap option, or just say Hey Omi."
        }
    }
}

/// Setup: an airy light window. Left, a confident headline and the step's controls; right, a porthole onto a
/// slowly drifting dawn sky with a live mini scene for the step. Omi talks you through it over calm music.
public struct OnboardingView: View {
    @Bindable var model: OnboardingModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var forward = true
    public init(model: OnboardingModel) { self.model = model }

    public static let size = CGSize(width: 1100, height: 720)
    static let radius: CGFloat = 28

    public var body: some View {
        ZStack {
            SetupBackdrop()
            HStack(alignment: .center, spacing: 0) {
                ZStack(alignment: .leading) {
                    StepColumn(model: model, go: go)
                        .id(model.step)
                        .transition(reduceMotion ? .opacity : .asymmetric(
                            insertion: .opacity.combined(with: .offset(y: 14)).animation(.easeOut(duration: 0.45).delay(0.08)),
                            removal: .opacity.animation(.easeIn(duration: 0.16))))
                }
                .frame(width: 452, alignment: .leading)
                .padding(.leading, 92)
                Spacer(minLength: 0)
                Porthole(model: model)
                    .padding(.trailing, 86)
            }
            .padding(.top, 10)
            VStack(spacing: 0) {
                SetupProgress(value: Double(model.step.rawValue + 1) / Double(OnboardingModel.Step.allCases.count))
                    .padding(.horizontal, 30).padding(.top, 22)
                Spacer()
                HStack {
                    if model.step != .welcome {
                        Button("Back") { go(false) }.buttonStyle(QuietButtonStyle())
                            .transition(.opacity)
                    }
                    Spacer()
                    SpeakerButton(on: model.soundOn, speaking: model.guideSpeaking) {
                        model.soundOn.toggle(); model.setSound(model.soundOn)
                    }
                }
                .padding(.horizontal, 22).padding(.bottom, 20)
            }
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .clipShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Self.radius, style: .continuous).strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5))
        .environment(\.colorScheme, .light)
        .foregroundStyle(SetupInk.text, SetupInk.secondary, SetupInk.tertiary)
        .tint(SetupInk.accent)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.5, dampingFraction: 0.88), value: model.step)
    }

    private func go(_ forward: Bool) {
        self.forward = forward
        forward ? model.next() : model.back()
    }
}

// MARK: - The left column, per step

private struct StepColumn: View {
    @Bindable var model: OnboardingModel
    let go: (Bool) -> Void
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 40, weight: .semibold)).tracking(-0.8)
                .foregroundStyle(SetupInk.text)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            Text(subtitle)
                .font(.system(size: 17)).foregroundStyle(SetupInk.secondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 12)
            controls.padding(.top, 30)
            HStack(spacing: 22) {
                primary
                secondary
            }
            .padding(.top, 30)
            if model.step == .done {
                Toggle(isOn: $model.sendErrorReports) {
                    Text("Send error reports when something fails. Names masked, never audio.")
                        .font(.system(size: 12)).foregroundStyle(SetupInk.tertiary)
                }
                .toggleStyle(.checkbox).controlSize(.small)
                .padding(.top, 22)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: copy

    private var title: String {
        switch model.step {
        case .welcome: "Meet Omi"
        case .name: "What should Omi call you?"
        case .language: "Which languages do you speak?"
        case .permissions: "Let Omi hear and help"
        case .teach: "Teach Omi your voice"
        case .keys: "Try your two keys"
        case .chrome: "Bring Omi into Chrome"
        case .done: model.firstName.isEmpty ? "You're all set" : "You're all set, \(model.firstName)"
        }
    }

    private var subtitle: String {
        switch model.step {
        case .welcome: "Your Mac, by voice. Ask for anything and Omi gets it done, right where you are."
        case .name: "Omi uses it when it talks to you. Your first name is plenty."
        case .language: "Omi understands both, even mixed in one sentence. Then pick how Omi sounds."
        case .permissions: "macOS asks once for each. Everything Omi hears stays on this Mac."
        case .teach: "Say each line once, so only you can wake Omi."
        case .keys: "Tap \u{2325} option to talk to Omi. Tap \u{2303} control to dictate into any app."
        case .chrome: "Optional. Omi can read pages, switch tabs and play videos for you."
        case .done: "Omi lives in your menu bar. Call it any time, from any app."
        }
    }

    // MARK: controls

    @ViewBuilder private var controls: some View {
        switch model.step {
        case .welcome: welcomeControls
        case .name: nameControls
        case .language: languageControls
        case .permissions: permissionControls
        case .teach: teachControls
        case .keys: keyControls
        case .chrome: chromeControls
        case .done: doneControls
        }
    }

    private var welcomeControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            featureLine("com.spotify.client", "Play music, open files and folders")
            featureLine("net.whatsapp.WhatsApp", "Send messages, read the day's chats")
            featureLine("com.apple.iCal", "Check your calendar, set reminders")
        }
    }

    private func featureLine(_ app: String, _ text: String) -> some View {
        HStack(spacing: 12) {
            AppIcon(app, size: 30, fallback: ("sparkles", SetupInk.accent))
                .shadow(color: .black.opacity(0.08), radius: 3, y: 1)
            Text(text).font(.system(size: 15)).foregroundStyle(SetupInk.text.opacity(0.82))
        }
    }

    private var nameControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Your name").font(.system(size: 13, weight: .medium)).foregroundStyle(SetupInk.secondary)
            TextField("", text: $model.name, prompt: Text("e.g. Abhigyan").foregroundStyle(SetupInk.tertiary))
                .textFieldStyle(.plain)
                .font(.system(size: 17))
                .focused($nameFocused)
                .onSubmit { if hasName { go(true) } }
                .modifier(SetupField(focused: nameFocused))
        }
        .padding(20)
        .setupCard()
        .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { nameFocused = true } }
    }

    private var languageControls: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                LanguageChip(title: "English", native: "English", on: true, locked: true) {}
                LanguageChip(title: "Hindi", native: "हिन्दी", on: model.speaksHindi) {
                    model.speaksHindi.toggle()
                    if model.speaksHindi, model.chosenHindiVoice.isEmpty, let f = model.hindiVoices.first {
                        model.chosenHindiVoice = f.id; model.chooseHindiVoice(f.id)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("Omi's voice").font(.system(size: 13, weight: .medium)).foregroundStyle(SetupInk.secondary)
                HStack(spacing: 10) {
                    ForEach(model.voices) { v in
                        VoiceTile(voice: v, chosen: model.chosenVoice == v.id, playing: model.previewing == v.id) {
                            model.chosenVoice = v.id; model.chooseVoice(v.id); model.previewVoice(v.id)
                        }
                    }
                }
                if model.speaksHindi, !model.hindiVoices.isEmpty {
                    Text("Hindi voice").font(.system(size: 13, weight: .medium)).foregroundStyle(SetupInk.secondary)
                        .padding(.top, 6)
                    HStack(spacing: 10) {
                        ForEach(model.hindiVoices) { v in
                            VoiceTile(voice: v, chosen: model.chosenHindiVoice == v.id, playing: model.previewing == v.id) {
                                model.chosenHindiVoice = v.id; model.chooseHindiVoice(v.id); model.previewVoice(v.id)
                            }
                        }
                    }
                    .transition(.opacity.combined(with: .offset(y: -6)))
                }
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: model.speaksHindi)
    }

    private var permissionControls: some View {
        VStack(spacing: 0) {
            PermissionRow(symbol: "mic.fill", color: Color(hex: 0xFF9F0A), title: "Microphone", reason: "So Omi can hear you",
                          granted: model.micAllowed, action: model.requestMic)
            divider
            PermissionRow(symbol: "accessibility", color: Color(hex: 0x0A84FF), title: "Accessibility", reason: "To type, click and switch apps",
                          granted: model.accessibilityAllowed, action: model.openAccessibility)
            divider
            PermissionRow(symbol: "keyboard.fill", color: Color(hex: 0x8E8E93), title: "Input Monitoring", reason: "To feel your \u{2325} and \u{2303} taps",
                          granted: model.inputMonitoringAllowed, action: model.requestInputMonitoring)
            divider
            PermissionRow(symbol: "rectangle.dashed.badge.record", color: Color(hex: 0xBF5AF2), title: "Screen Recording",
                          reason: "Optional, to see what's on screen", granted: model.screenAllowed, action: model.requestScreen)
        }
        .padding(.horizontal, 18)
        .setupCard()
    }

    private var divider: some View { Rectangle().fill(SetupInk.hairline).frame(height: 0.5).padding(.leading, 46) }

    private var teachControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { i in
                    if i > 0 { divider }
                    TeachRow(index: i, model: model)
                }
            }
            .padding(.horizontal, 18)
            .setupCard()
            Text(model.enrollMessage.isEmpty ? " " : model.enrollMessage)
                .font(.system(size: 13)).foregroundStyle(SetupInk.secondary)
                .contentTransition(.opacity)
                .padding(.leading, 4)
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: model.enrolled)
        .animation(.easeOut(duration: 0.2), value: model.recordingIndex)
    }

    private var keyControls: some View {
        VStack(spacing: 0) {
            KeyRow(key: "\u{2325}", name: "Option", detail: "Tap to talk to Omi", felt: model.optionFelt)
            divider
            KeyRow(key: "\u{2303}", name: "Control", detail: "Tap to dictate anywhere", felt: model.controlFelt)
        }
        .padding(.horizontal, 18)
        .setupCard()
    }

    @ViewBuilder private var chromeControls: some View {
        let c = model.chrome
        if c.chromeInstalled, !c.profiles.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                VStack(spacing: 0) {
                    ForEach(Array(c.profiles.prefix(3).enumerated()), id: \.element.id) { i, p in
                        if i > 0 { divider }
                        ChromeProfileLine(profile: p, settingUp: c.settingUp == p.id) { c.setUp(p.id) }
                    }
                }
                .padding(.horizontal, 18)
                .setupCard()
                if let id = c.settingUp, let p = c.profiles.first(where: { $0.id == id }), !p.connected {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "info.circle.fill").foregroundStyle(SetupInk.accent).font(.system(size: 14))
                        Text("In Chrome, turn on Developer mode, click Load unpacked, then press \u{2318}\u{21E7}G and \u{2318}V. The folder path is already copied.")
                            .font(.system(size: 12.5)).foregroundStyle(SetupInk.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .transition(.opacity)
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: c.profiles)
            .animation(.easeOut(duration: 0.2), value: c.settingUp)
        } else {
            HStack(spacing: 14) {
                AppIcon("com.google.Chrome", size: 36, fallback: ("globe", OmiColor.blue))
                Text(c.chromeInstalled ? "Open Chrome once, then come back." : "Chrome isn't installed. You can add it later in Settings.")
                    .font(.system(size: 14)).foregroundStyle(SetupInk.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if c.chromeInstalled {
                    Button("Open", action: model.openChromeExtensions).buttonStyle(SmallGlassButtonStyle())
                }
            }
            .padding(18)
            .setupCard()
        }
    }

    private var doneControls: some View {
        VStack(spacing: 0) {
            TipRow(leading: AnyView(KeyGlyph("\u{2325}")), title: "Tap option and speak", detail: "Omi acts in the app you're in")
            divider
            TipRow(leading: AnyView(Image(systemName: "waveform").font(.system(size: 14, weight: .semibold)).foregroundStyle(SetupInk.accent)
                        .frame(width: 30, height: 30).background(SetupInk.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))),
                   title: "Or just say \u{201C}Hey Omi\u{201D}", detail: "Hands free, from across the room")
            divider
            TipRow(leading: AnyView(KeyGlyph("\u{2303}")), title: "Tap control to dictate", detail: "Type with your voice in any text field")
        }
        .padding(.horizontal, 18)
        .setupCard()
    }

    // MARK: buttons

    private var hasName: Bool { !model.name.trimmingCharacters(in: .whitespaces).isEmpty }

    @ViewBuilder private var primary: some View {
        switch model.step {
        case .welcome: pill("Get started") { go(true) }
        case .name: pill("Continue", enabled: hasName) { go(true) }
        case .permissions: pill("Continue", enabled: model.requiredPermissionsGranted) { go(true) }
        case .done: pill("Start using Omi") { model.finish(model.name) }
        default: pill("Continue") { go(true) }
        }
    }

    @ViewBuilder private var secondary: some View {
        switch model.step {
        case .name where !hasName: quiet("Skip for now") { go(true) }
        case .teach where !model.enrolled.allSatisfy({ $0 }): quiet("Skip for now") { go(true) }
        case .chrome where !(model.chromeConnected || model.chrome.anyConnected): quiet("Skip for now") { go(true) }
        case .keys where !(model.optionFelt || model.controlFelt): quiet("Not working?") { model.requestInputMonitoring() }
        default: EmptyView()
        }
    }

    private func pill(_ title: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title) }
            .buttonStyle(GlassPillStyle())
            .disabled(!enabled)
            .keyboardShortcut(.defaultAction)
    }

    private func quiet(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(QuietButtonStyle())
    }
}

// MARK: - Rows

private struct LanguageChip: View {
    let title: String, native: String
    let on: Bool
    var locked = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(on ? AnyShapeStyle(SetupInk.accentFill) : AnyShapeStyle(Color.white))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(on ? Color.clear : SetupInk.hairlineStrong, lineWidth: 1))
                    if on { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(.white) }
                }
                .frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(SetupInk.text)
                    Text(native).font(.system(size: 13)).foregroundStyle(SetupInk.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).frame(height: 62)
            .frame(maxWidth: .infinity)
            .background(on ? SetupInk.accent.opacity(0.07) : Color.white.opacity(0.9),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(on ? SetupInk.accent.opacity(0.45) : SetupInk.hairline, lineWidth: 1))
            .shadow(color: Color(hex: 0x5A4A3A).opacity(0.05), radius: 8, y: 3)
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(PressScaleStyle())
        .disabled(locked)
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: on)
    }
}

private struct VoiceTile: View {
    let voice: OnboardingModel.VoiceOption
    let chosen: Bool
    let playing: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(voice.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(SetupInk.text)
                    Spacer(minLength: 4)
                    Image(systemName: playing ? "speaker.wave.2.fill" : "play.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(chosen ? .white : SetupInk.secondary)
                        .symbolEffect(.variableColor.iterative, options: .repeating, isActive: playing)
                        .frame(width: 22, height: 22)
                        .background(chosen ? AnyShapeStyle(SetupInk.accentFill) : AnyShapeStyle(Color.black.opacity(0.05)), in: Circle())
                }
                Text(voice.detail).font(.system(size: 12)).foregroundStyle(SetupInk.secondary).lineLimit(1)
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(chosen ? SetupInk.accent.opacity(0.07) : Color.white.opacity(0.9),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(chosen ? SetupInk.accent.opacity(0.5) : SetupInk.hairline, lineWidth: 1))
            .shadow(color: Color(hex: 0x5A4A3A).opacity(0.05), radius: 8, y: 3)
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(PressScaleStyle())
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: chosen)
    }
}

private struct PermissionRow: View {
    let symbol: String, color: Color, title: String, reason: String
    let granted: Bool
    let action: () -> Void
    var body: some View {
        HStack(spacing: 14) {
            SymbolTile(symbol, color: color, size: 32)
                .shadow(color: color.opacity(0.25), radius: 4, y: 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(SetupInk.text)
                Text(reason).font(.system(size: 12.5)).foregroundStyle(SetupInk.secondary)
            }
            Spacer(minLength: 8)
            ZStack(alignment: .trailing) {
                if granted {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 24)).symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color(hex: 0x0A84FF))
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                } else {
                    Button("Allow", action: action).buttonStyle(SmallGlassButtonStyle()).transition(.opacity)
                }
            }
            .frame(width: 80, alignment: .trailing)
            .animation(.spring(response: 0.35, dampingFraction: 0.62), value: granted)
        }
        .frame(height: 64)
    }
}

private struct TeachRow: View {
    let index: Int
    @Bindable var model: OnboardingModel
    var body: some View {
        let done = model.enrolled[index]
        let current = model.enrolled.firstIndex(of: false) == index
        let recording = model.recordingIndex == index
        HStack(spacing: 14) {
            ZStack {
                Circle().fill(done ? AnyShapeStyle(Color(hex: 0x0A84FF)) : AnyShapeStyle(current ? SetupInk.accent.opacity(0.14) : Color.black.opacity(0.04)))
                if done {
                    Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                } else {
                    Text("\(index + 1)").font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(current ? SetupInk.accentDeep : SetupInk.tertiary)
                }
            }
            .frame(width: 28, height: 28)
            Text("\u{201C}\(OnboardingModel.enrollPhrases[index])\u{201D}")
                .font(.system(size: 14.5, weight: current ? .medium : .regular))
                .foregroundStyle(done || current ? SetupInk.text : SetupInk.tertiary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if current {
                Button { model.recordPhrase(index) } label: {
                    HStack(spacing: 6) {
                        if recording {
                            LevelDots(level: model.level).frame(width: 22, height: 12)
                        } else {
                            Circle().fill(Color(hex: 0xFF453A)).frame(width: 8, height: 8)
                        }
                        Text(recording ? "Listening" : "Record")
                    }
                }
                .buttonStyle(SmallGlassButtonStyle())
                .disabled(model.recordingIndex != nil || !model.enrollAvailable)
            }
        }
        .frame(minHeight: 62)
    }
}

private struct KeyRow: View {
    let key: String, name: String, detail: String
    let felt: Bool
    var body: some View {
        HStack(spacing: 14) {
            KeyGlyph(key)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 15, weight: .medium)).foregroundStyle(SetupInk.text)
                Text(detail).font(.system(size: 12.5)).foregroundStyle(SetupInk.secondary)
            }
            Spacer()
            ZStack {
                if felt {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 24)).symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color(hex: 0x0A84FF))
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                } else {
                    Text("Press it").font(.system(size: 12.5)).foregroundStyle(SetupInk.tertiary).transition(.opacity)
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.6), value: felt)
        }
        .frame(height: 64)
    }
}

private struct TipRow: View {
    let leading: AnyView
    let title: String, detail: String
    var body: some View {
        HStack(spacing: 14) {
            leading
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15, weight: .medium)).foregroundStyle(SetupInk.text)
                Text(detail).font(.system(size: 12.5)).foregroundStyle(SetupInk.secondary)
            }
            Spacer(minLength: 0)
        }
        .frame(height: 58)
    }
}

private struct ChromeProfileLine: View {
    let profile: ChromeProfileRow
    let settingUp: Bool
    let setUp: () -> Void
    var body: some View {
        HStack(spacing: 14) {
            ChromeAvatar(profile: profile, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.name).font(.system(size: 15, weight: .medium)).foregroundStyle(SetupInk.text).lineLimit(1)
                Text(profile.email.isEmpty ? "Not signed in" : profile.email).font(.system(size: 12.5)).foregroundStyle(SetupInk.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            ZStack(alignment: .trailing) {
                if profile.connected {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 24)).symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color(hex: 0x0A84FF))
                        .transition(.scale(scale: 0.4).combined(with: .opacity))
                } else if settingUp {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Set up", action: setUp).buttonStyle(SmallGlassButtonStyle())
                }
            }
            .frame(width: 80, alignment: .trailing)
        }
        .frame(height: 62)
    }
}
