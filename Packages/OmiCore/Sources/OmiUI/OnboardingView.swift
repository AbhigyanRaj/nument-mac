import AppKit
import SwiftUI

/// First-run onboarding (implementation.md Step 29.1). Permission checks/requests, voices, narration and music are
/// injected by the app; this file only draws.
@MainActor @Observable
public final class OnboardingModel {
    public enum Step: Int, CaseIterable, Sendable { case welcome, name, language, permissions, teach, keys, chrome, done }
    public var step: Step = .welcome {
        didSet {
            guard step != oldValue else { return }
            forward = step.rawValue > oldValue.rawValue
            onStep(step)
        }
    }
    /// The last step change went forward (content slides in from the right) or back.
    public private(set) var forward = true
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

    public var hasName: Bool { !name.trimmingCharacters(in: .whitespaces).isEmpty }

    public func next() { if let n = Step(rawValue: step.rawValue + 1) { step = n } }
    public func back() { if let p = Step(rawValue: step.rawValue - 1) { step = p } }
    /// Esc: back one step, or close the window on the first.
    public func escape() { step == .welcome ? close() : back() }

    /// Six numbered steps between Welcome and Done: progress segments filled, and the eyebrow.
    public var progress: Int { max(1, min(step.rawValue, 6)) }
    public var eyebrow: String {
        switch step {
        case .welcome: "Welcome"
        case .done: "All set"
        default: "Step \(step.rawValue) of 6"
        }
    }

    /// What Omi says on each step (short, warm, no dashes; at most 15 words).
    public func line(for step: Step) -> String {
        switch step {
        case .welcome: "Hi, I'm Omi. Let's get you set up. It takes about a minute."
        case .name: "First things first. What should I call you?"
        case .language: firstName.isEmpty ? "Pick a voice you like for me. Tap play to hear it."
            : "Nice to meet you, \(firstName). Pick a voice you like for me."
        case .permissions: "macOS will ask a few questions. Allow each one, and I'll take it from there."
        case .teach: "Read these three lines aloud, so only your voice can wake me."
        case .keys: "Now try your keys. Tap option, then control."
        case .chrome: "Want me in Chrome too? It's optional. You can skip it."
        case .done: firstName.isEmpty ? "You're all set. Tap option, or just say Hey Omi."
            : "You're all set, \(firstName). Tap option, or just say Hey Omi."
        }
    }
}

/// Setup (Paper): an 880×560 white window. Left, an eyebrow, a Newsreader title, one line of body and the step's
/// controls; right, a soft grey panel with a live mini scene. Omi narrates each step over soft music.
public struct OnboardingView: View {
    @Bindable var model: OnboardingModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Demo / check runs: never take keyboard focus.
    var passive: Bool
    public init(model: OnboardingModel, passive: Bool = false) { self.model = model; self.passive = passive }

    public static let size = CGSize(width: 880, height: 560)
    static let radius: CGFloat = 16

    public var body: some View {
        ZStack(alignment: .topLeading) {
            Paper.surface
            // Left column: x 56, y 96.
            StepColumn(model: model, passive: passive)
                .id(model.step)
                .transition(stepTransition)
                .frame(width: 372, alignment: .topLeading)
                .padding(.leading, 56).padding(.top, 96)
            // Right hero: 330×400, 36 from the right, 70 from the top.
            Hero(model: model)
                .frame(width: 330, height: 400)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .offset(x: Self.size.width - 36 - 330, y: 70)
            SetupProgress(filled: model.progress)
                .frame(maxWidth: .infinity).padding(.top, 18)
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .clipShape(RoundedRectangle(cornerRadius: Self.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Self.radius, style: .continuous).strokeBorder(Color(hex: 0x0F172A).opacity(0.08), lineWidth: 1))
        .environment(\.colorScheme, .light)
        .foregroundStyle(Paper.ink)
        .tint(Paper.accent)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : Paper.outQuint(0.42), value: model.step)
    }

    /// 16 pt slide + fade, 420 ms ease-out-quint; fades only under Reduce Motion.
    private var stepTransition: AnyTransition {
        if reduceMotion { return .opacity }
        let d: CGFloat = model.forward ? 16 : -16
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(x: d)).animation(Paper.outQuint(0.42).delay(0.05)),
            removal: .opacity.combined(with: .offset(x: -d * 0.5)).animation(.easeIn(duration: 0.14)))
    }

    private var footer: some View {
        VStack {
            Spacer()
            HStack {
                if model.step != .welcome {
                    let from = model.step
                    Button { if model.step == from { model.back() } } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left").font(.system(size: 9.5, weight: .semibold))
                            Text("Back")
                        }
                    }
                    .buttonStyle(PaperTextStyle())
                    .keyboardShortcut(.cancelAction)
                    .help("Back (esc)")
                    .transition(.opacity)
                }
                // (Esc on the first step reaches the window, which closes setup; progress is kept.)
                Spacer()
                SpeakerButton(on: model.soundOn, speaking: model.guideSpeaking) {
                    model.soundOn.toggle(); model.setSound(model.soundOn)
                }
            }
            .padding(.leading, 16).padding(.trailing, 14).padding(.bottom, 12)
        }
    }
}

// MARK: - The left column, per step

private struct StepColumn: View {
    @Bindable var model: OnboardingModel
    let passive: Bool
    @FocusState private var nameFocused: Bool
    @State private var help = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Eyebrow(model.eyebrow)
            Text(title)
                .font(Paper.title(26)).tracking(-0.52)
                .lineSpacing(-1)
                .foregroundStyle(Paper.ink)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 10)
                .accessibilityAddTraits(.isHeader)
            bodyText
                .font(Paper.ui(13)).foregroundStyle(Paper.ink3)
                .lineSpacing(3.5)
                .frame(maxWidth: 340, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
            controls.padding(.top, controlsGap)
            HStack(spacing: 10) {
                primary
                secondary
            }
            .padding(.top, 22)
            if help, let h = helpText {
                helpLine(h).padding(.top, 12).transition(.opacity.combined(with: .offset(y: -4)))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.easeOut(duration: 0.2), value: help)
    }

    private var controlsGap: CGFloat { model.step == .welcome ? 22 : 18 }

    // MARK: copy

    private var title: String {
        switch model.step {
        case .welcome: "Talk to your Mac.\nIt talks back."
        case .name: "What should I call you?"
        case .language: "Pick Omi\u{2019}s voice"
        case .permissions: "Let Omi hear and help"
        case .teach: "Teach Omi your voice"
        case .keys: "Try your two keys"
        case .chrome: "Omi in Chrome"
        case .done: "Say \u{201C}Hey Omi\u{201D}\nwhenever you need me."
        }
    }

    @ViewBuilder private var bodyText: some View {
        switch model.step {
        case .welcome: Text("Omi listens when you call it, does the task, and remembers what matters. About a minute to set up.")
        case .name: Text("Omi uses it when it talks to you. You can change it later.")
        case .language: Text("You can change it anytime. Hindi replies use their own voice.")
        case .permissions: Text("macOS asks once for each. Everything stays on this Mac.")
        case .teach: Text("Read each line aloud once, so only your voice can wake Omi.")
        case .keys:
            Text("Tap ") + Text("\u{2325} Option").foregroundStyle(Paper.ink).font(Paper.ui(13, .medium))
                + Text(" to talk and ") + Text("\u{2303} Control").foregroundStyle(Paper.ink).font(Paper.ui(13, .medium))
                + Text(" to dictate. They light up when Omi feels them.")
        case .chrome: Text("Optional. Omi can read pages, switch tabs and play videos for you.")
        case .done: Text("I\u{2019}ll sit in your menu bar. Right-click it for settings.")
        }
    }

    private var helpText: String? {
        switch model.step {
        case .permissions: "Already on? In System Settings, turn Omi off and on again, then come back here."
        case .keys: "Omi needs Input Monitoring to feel the keys. Turn it on for Omi, then try again."
        default: nil
        }
    }

    private func helpLine(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "info.circle").font(.system(size: 11)).foregroundStyle(Paper.ink3)
            VStack(alignment: .leading, spacing: 4) {
                Text(text).font(Paper.ui(12)).foregroundStyle(Paper.ink3).fixedSize(horizontal: false, vertical: true)
                if model.step == .keys {
                    Button("Open Input Monitoring") { model.requestInputMonitoring() }
                        .buttonStyle(PaperTextStyle()).padding(.leading, -6).foregroundStyle(Paper.accent)
                }
            }
        }
        .frame(maxWidth: 340, alignment: .leading)
    }

    // MARK: controls

    @ViewBuilder private var controls: some View {
        switch model.step {
        case .welcome: welcomeControls
        case .name: nameControls
        case .language: LanguageControls(model: model)
        case .permissions: permissionControls
        case .teach: TeachControls(model: model)
        case .keys: EmptyView()
        case .chrome: ChromeControls(model: model)
        case .done: doneControls
        }
    }

    private var welcomeControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            feature("option", "Tap Option to talk")
            feature("control", "Tap Control to dictate")
            feature("waveform", "Say \u{201C}Hey Omi\u{201D} anytime")
        }
    }

    private func feature(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 10) {
            KeyGlyphSmall(symbol)
            Text(text).font(Paper.ui(12.5)).foregroundStyle(Paper.ink2)
        }
    }

    private var nameControls: some View {
        TextField("", text: $model.name, prompt: Text("Your first name").foregroundStyle(Paper.ink4))
            .textFieldStyle(.plain)
            .focused($nameFocused)
            .onSubmit { if model.hasName, model.step == .name { model.next() } }
            .modifier(PaperFieldFrame(focused: nameFocused))
            .frame(width: 260)
            .accessibilityLabel("Your first name")
            .onAppear {
                guard !passive else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { nameFocused = true }
            }
    }

    private var permissionControls: some View {
        VStack(spacing: 0) {
            PermissionRow(symbol: "mic.fill", color: Color(hex: 0xFF3B30), title: "Microphone", reason: "Hear you",
                          granted: model.micAllowed, action: model.requestMic)
            rule
            PermissionRow(symbol: "accessibility", color: Color(hex: 0x0A84FF), title: "Accessibility", reason: "Type and click",
                          granted: model.accessibilityAllowed, action: model.openAccessibility)
            rule
            PermissionRow(symbol: "keyboard", color: Color(hex: 0x8E8E93), title: "Input Monitoring", reason: "Your \u{2325} and \u{2303} keys",
                          granted: model.inputMonitoringAllowed, action: model.requestInputMonitoring)
            rule
            PermissionRow(symbol: "rectangle.dashed.badge.record", color: Color(hex: 0xAF52DE), title: "Screen Recording",
                          reason: "Optional", granted: model.screenAllowed, action: model.requestScreen)
        }
        .frame(width: 380)
    }

    private var rule: some View { Rectangle().fill(Paper.hairline).frame(height: 1) }

    private var doneControls: some View {
        HStack(spacing: 8) {
            PaperSwitch(isOn: $model.sendErrorReports, label: "Send anonymous error reports")
            Text("Send anonymous error reports").font(Paper.ui(12)).foregroundStyle(Paper.ink3)
                .onTapGesture { model.sendErrorReports.toggle() }
        }
        .help("When a task fails: tool errors and timings with names masked. Never audio or your messages.")
    }

    // MARK: buttons

    @ViewBuilder private var primary: some View {
        switch model.step {
        case .welcome: pill("Get started") { model.next() }
        case .name: pill("Continue", enabled: model.hasName) { model.next() }
        case .permissions: pill("Continue", enabled: model.requiredPermissionsGranted) { model.next() }
        case .keys: pill(model.optionFelt || model.controlFelt ? "Works" : "Continue") { model.next() }
        case .done: pill("Done") { model.finish(model.name) }
        default: pill("Continue") { model.next() }
        }
    }

    @ViewBuilder private var secondary: some View {
        switch model.step {
        case .name where !model.hasName: quiet("Skip") { model.next() }
        case .teach where !model.enrolled.allSatisfy({ $0 }): quiet("Skip for now") { model.next() }
        case .permissions where !model.requiredPermissionsGranted: quiet("Not working?") { help.toggle() }
        case .keys where !(model.optionFelt && model.controlFelt): quiet("Not working?") { help.toggle() }
        default: EmptyView()
        }
    }

    /// The step's primary action (Return). Acts once per step even if Return also reached a text field.
    private func pill(_ title: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        let from = model.step
        return Button { if model.step == from { action() } } label: { Text(title).contentTransition(.opacity) }
            .buttonStyle(PaperPrimaryStyle())
            .disabled(!enabled)
            .keyboardShortcut(.defaultAction)
    }

    private func quiet(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(PaperTextStyle())
    }
}

// MARK: - Step controls

private struct LanguageControls: View {
    @Bindable var model: OnboardingModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Text("I speak").font(Paper.ui(12)).foregroundStyle(Paper.ink3).padding(.trailing, 4)
                LanguageChip(title: "English", on: true, locked: true) {}
                LanguageChip(title: "Hindi  \u{0939}\u{093F}\u{0928}\u{094D}\u{0926}\u{0940}", on: model.speaksHindi) {
                    model.speaksHindi.toggle()
                    if model.speaksHindi, model.chosenHindiVoice.isEmpty, let f = model.hindiVoices.first {
                        model.chosenHindiVoice = f.id; model.chooseHindiVoice(f.id)
                    } else if !model.speaksHindi {
                        model.chosenHindiVoice = ""; model.chooseHindiVoice("")   // off: no Hindi voice left selected
                    }
                }
            }
            VStack(spacing: 0) {
                ForEach(model.voices) { v in
                    VoiceRow(name: v.name, detail: v.detail.lowercased(), chosen: model.chosenVoice == v.id,
                             playing: model.previewing == v.id,
                             select: { model.chosenVoice = v.id; model.chooseVoice(v.id); model.previewVoice(v.id) },
                             play: { model.previewVoice(v.id) })
                }
                if model.speaksHindi, !model.hindiVoices.isEmpty {
                    HindiRow(model: model).transition(.opacity.combined(with: .offset(y: -6)))
                }
            }
            .frame(width: 380)
        }
        .animation(.easeOut(duration: 0.22), value: model.speaksHindi)
    }
}

/// A small bordered toggle chip (24 pt). Selected: indigo hairline and a 10% wash.
private struct LanguageChip: View {
    let title: String
    let on: Bool
    var locked = false
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if on { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Paper.accent) }
                Text(title).font(Paper.ui(12, on ? .medium : .regular)).foregroundStyle(on ? Paper.ink : Paper.ink2)
            }
            .padding(.horizontal, 10).frame(height: 24)
            .background(on ? Paper.accentSoft : (hover ? Paper.soft : Paper.surface), in: Capsule())
            .overlay(Capsule().strokeBorder(on ? Paper.accent.opacity(0.45) : Paper.hairline, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 && !locked }
        .help(locked ? "Omi always understands English" : "")
        .animation(.easeOut(duration: 0.15), value: on)
        .accessibilityValue(on ? "selected" : "")
    }
}

private struct VoiceRow: View {
    let name: String, detail: String
    let chosen: Bool
    let playing: Bool
    let select: () -> Void
    let play: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Button(action: select) {
                HStack(spacing: 10) {
                    PaperRadio(on: chosen)
                    Text(name).font(Paper.ui(13, chosen ? .medium : .regular)).foregroundStyle(Paper.ink)
                    Text(detail).font(Paper.ui(11.5)).foregroundStyle(Paper.ink3).lineLimit(1)
                    Spacer(minLength: 4)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(name), \(detail)")
            .accessibilityValue(chosen ? "selected" : "")
            PlayButton(playing: playing, action: play)
        }
        .frame(height: 40)
        .overlay(alignment: .bottom) { Rectangle().fill(Paper.hairline).frame(height: 1) }
    }
}

private struct PlayButton: View {
    let playing: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: playing ? "speaker.wave.2.fill" : "play.fill")
                    .font(.system(size: playing ? 9.5 : 8, weight: .semibold))
                    .symbolEffect(.variableColor.iterative, options: .repeating, isActive: playing)
                    .frame(width: 13)
                Text(playing ? "Playing" : "Play")
            }
        }
        .buttonStyle(PaperTextStyle())
        .accessibilityLabel(playing ? "Playing preview" : "Play preview")
    }
}

private struct HindiRow: View {
    @Bindable var model: OnboardingModel
    var body: some View {
        let playing = model.previewing.map { id in model.hindiVoices.contains { $0.id == id } } ?? false
        HStack(spacing: 10) {
            Image(systemName: "character.bubble").font(.system(size: 11)).foregroundStyle(Paper.ink3).frame(width: 16)
            Text("Hindi").font(Paper.ui(13)).foregroundStyle(Paper.ink)
            HStack(spacing: 4) {
                ForEach(model.hindiVoices) { v in
                    let on = model.chosenHindiVoice == v.id
                    Button { model.chosenHindiVoice = v.id; model.chooseHindiVoice(v.id); model.previewVoice(v.id) } label: {
                        Text(v.name).font(Paper.ui(11.5, on ? .medium : .regular)).foregroundStyle(on ? Paper.ink : Paper.ink3)
                            .padding(.horizontal, 8).frame(height: 20)
                            .background(on ? Paper.surface : .clear, in: Capsule())
                            .overlay(Capsule().strokeBorder(on ? Paper.hairline : .clear, lineWidth: 1))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(v.detail)
                    .accessibilityLabel("Hindi voice \(v.name), \(v.detail)")
                }
            }
            .padding(2).background(Paper.soft, in: Capsule())
            Text("for Hindi replies").font(Paper.ui(11.5)).foregroundStyle(Paper.ink3).lineLimit(1)
            Spacer(minLength: 4)
            PlayButton(playing: playing) { model.previewVoice(model.chosenHindiVoice.isEmpty ? (model.hindiVoices.first?.id ?? "") : model.chosenHindiVoice) }
        }
        .frame(height: 40)
        .overlay(alignment: .bottom) { Rectangle().fill(Paper.hairline).frame(height: 1) }
    }
}

private struct PermissionRow: View {
    let symbol: String, color: Color, title: String, reason: String
    let granted: Bool
    let action: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            IconSquare(symbol, color)
            VStack(alignment: .leading, spacing: 0) {
                Text(title).font(Paper.ui(13, .medium)).foregroundStyle(Paper.ink)
                Text(reason).font(Paper.ui(11.5)).foregroundStyle(Paper.ink3).lineLimit(1)
            }
            Spacer(minLength: 6)
            ZStack(alignment: .trailing) {
                if granted {
                    PaperCheck().transition(.scale(scale: 0.4).combined(with: .opacity))
                } else {
                    Button("Allow", action: action).buttonStyle(PaperSoftStyle()).transition(.opacity)
                        .accessibilityLabel("Allow \(title)")
                }
            }
            .frame(width: 64, alignment: .trailing)
            .animation(.spring(response: 0.35, dampingFraction: 0.62), value: granted)
        }
        .frame(height: 40)
        .accessibilityElement(children: .contain)
        .accessibilityValue(granted ? "allowed" : "not allowed")
    }
}

private struct TeachControls: View {
    @Bindable var model: OnboardingModel
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                ForEach(0..<3, id: \.self) { i in TeachRow(index: i, model: model) }
            }
            .frame(width: 380)
            Text(model.enrollMessage.isEmpty ? " " : model.enrollMessage)
                .font(Paper.ui(11.5)).foregroundStyle(Paper.ink3)
                .contentTransition(.opacity)
        }
        .animation(.easeOut(duration: 0.2), value: model.enrolled)
        .animation(.easeOut(duration: 0.2), value: model.recordingIndex)
    }
}

private struct TeachRow: View {
    let index: Int
    @Bindable var model: OnboardingModel
    var body: some View {
        let done = model.enrolled[index]
        let current = model.enrolled.firstIndex(of: false) == index
        let recording = model.recordingIndex == index
        HStack(spacing: 10) {
            ZStack {
                if done { PaperCheck().transition(.scale(scale: 0.4).combined(with: .opacity)) } else {
                    Text("\(index + 1)").font(Paper.ui(10.5, .medium))
                        .foregroundStyle(current ? Paper.ink : Paper.ink4)
                        .frame(width: 18, height: 18)
                        .overlay(Circle().strokeBorder(current ? Paper.ink.opacity(0.5) : Paper.hairline, lineWidth: 1))
                }
            }
            .frame(width: 18)
            .animation(.spring(response: 0.35, dampingFraction: 0.62), value: done)
            Text("\u{201C}\(OnboardingModel.enrollPhrases[index])\u{201D}")
                .font(Paper.ui(12.5))
                .foregroundStyle(done || current ? Paper.ink : Paper.ink4)
                .lineLimit(1).minimumScaleFactor(0.85)
            Spacer(minLength: 6)
            if current {
                Button { model.recordPhrase(index) } label: {
                    HStack(spacing: 5) {
                        if recording { LevelDots(level: model.level).frame(width: 12, height: 10) } else {
                            Circle().fill(Color(hex: 0xFF3B30)).frame(width: 6, height: 6)
                        }
                        Text(recording ? "Listening" : "Record")
                    }
                }
                .buttonStyle(PaperSoftStyle())
                .disabled(model.recordingIndex != nil || !model.enrollAvailable)
                .transition(.opacity)
            }
        }
        .frame(height: 40)
        .overlay(alignment: .bottom) { Rectangle().fill(Paper.hairline).frame(height: 1) }
    }
}

private struct ChromeControls: View {
    @Bindable var model: OnboardingModel
    var body: some View {
        let c = model.chrome
        if c.chromeInstalled, !c.profiles.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                VStack(spacing: 0) {
                    ForEach(c.profiles.prefix(4)) { p in
                        ChromeProfileLine(profile: p, settingUp: c.settingUp == p.id) { c.setUp(p.id) }
                    }
                }
                .frame(width: 380)
                if let id = c.settingUp, let p = c.profiles.first(where: { $0.id == id }), !p.connected {
                    Text("In Chrome: turn on Developer mode, click Load unpacked, then press \u{2318}\u{21E7}G and \u{2318}V. The folder path is copied.")
                        .font(Paper.ui(11.5)).foregroundStyle(Paper.ink3)
                        .frame(maxWidth: 360, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: c.profiles)
            .animation(.easeOut(duration: 0.2), value: c.settingUp)
        } else {
            HStack(spacing: 10) {
                Text(c.chromeInstalled ? "Open Chrome once, then come back." : "Chrome isn\u{2019}t installed. You can add it later in Settings.")
                    .font(Paper.ui(12.5)).foregroundStyle(Paper.ink3)
                if c.chromeInstalled {
                    Button("Open Chrome", action: model.openChromeExtensions).buttonStyle(PaperSoftStyle())
                }
            }
        }
    }
}

private struct ChromeProfileLine: View {
    let profile: ChromeProfileRow
    let settingUp: Bool
    let setUp: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            ChromeAvatar(profile: profile, size: 22)
            VStack(alignment: .leading, spacing: 0) {
                Text(profile.name).font(Paper.ui(13, .medium)).foregroundStyle(Paper.ink).lineLimit(1)
                Text(profile.email.isEmpty ? "Not signed in" : profile.email).font(Paper.ui(11.5)).foregroundStyle(Paper.ink3).lineLimit(1)
            }
            Spacer(minLength: 6)
            ZStack(alignment: .trailing) {
                if profile.connected {
                    PaperCheck().transition(.scale(scale: 0.4).combined(with: .opacity))
                } else if settingUp {
                    ProgressView().controlSize(.mini)
                } else {
                    Button("Set up", action: setUp).buttonStyle(PaperSoftStyle())
                }
            }
            .frame(width: 64, alignment: .trailing)
            .animation(.spring(response: 0.35, dampingFraction: 0.62), value: profile.connected)
        }
        .frame(height: 40)
        .overlay(alignment: .bottom) { Rectangle().fill(Paper.hairline).frame(height: 1) }
    }
}
