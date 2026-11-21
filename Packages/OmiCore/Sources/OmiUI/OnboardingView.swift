import SwiftUI

/// First-run onboarding (implementation.md Step 29.1). Permission checks/requests are injected by the app.
@MainActor @Observable
public final class OnboardingModel {
    public enum Step: Int, CaseIterable, Sendable { case welcome, aboutYou, microphone, keyboard, voice, voiceID, chrome, tryIt, done }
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

    public func next() { if let n = Step(rawValue: step.rawValue + 1) { step = n } }
    public func back() { if let p = Step(rawValue: step.rawValue - 1) { step = p } }
}

public struct OnboardingView: View {
    @Bindable var model: OnboardingModel
    public init(model: OnboardingModel) { self.model = model }

    public var body: some View {
        HStack(spacing: 0) {
            art.frame(width: 430)
            VStack(alignment: .leading, spacing: 0) {
                dots.padding(.bottom, 28)
                Spacer(minLength: 0)
                content
                Spacer(minLength: 0)
            }
            .padding(48)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(OmiTheme.card)
        }
        .frame(minWidth: 900, maxWidth: .infinity, minHeight: 600, maxHeight: .infinity)
        .ignoresSafeArea()
        .tint(OmiTheme.accent)
        .animation(OmiTheme.morphAnimation, value: model.step)
    }

    private var art: some View {
        VStack(alignment: .leading, spacing: 14) {
            Spacer()
            OmiMark(height: 34)
            Text(headline).font(OmiTheme.title(50)).tracking(-1.2).foregroundStyle(OmiTheme.tx)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(44)
        .frame(width: 430, alignment: .bottomLeading)
        .frame(maxHeight: .infinity, alignment: .bottomLeading)
        .background {
            ZStack {
                OmiTheme.bg
                Glow(mode: model.step == .tryIt ? .live : .calm, level: 0.5)
                    .frame(width: 620, height: 620).offset(x: 40, y: -140)
                    .opacity(model.step == .tryIt ? 1 : 2.2)
            }
        }
        .clipped()
    }

    private var headline: String {
        switch model.step {
        case .welcome: "Your Mac,\nby voice."
        case .aboutYou: "First,\nhello."
        case .microphone: "So Omi\ncan hear you."
        case .keyboard: "Two quick\nswitches."
        case .voice: "Pick\na voice."
        case .voiceID: "Teach Omi\nyour voice."
        case .chrome: "Omi in\nChrome."
        case .tryIt: "Say it.\nOmi does it."
        case .done: "You're\nall set."
        }
    }

    private var dots: some View {
        HStack(spacing: 6) {
            ForEach(OnboardingModel.Step.allCases, id: \.self) { s in
                Capsule().fill(s.rawValue <= model.step.rawValue ? OmiTheme.tx : OmiTheme.line2).frame(width: 22, height: 4)
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.step {
        case .welcome:
            VStack(alignment: .leading, spacing: 18) {
                lead("Say what you want done. Omi does it, right here on your Mac.")
                promise("Runs on your Mac", "Your voice is processed on this Mac and never saved.")
                promise("Asks before anything risky", "Sending, deleting and paying always wait for your OK.")
                promise("Remembers you", "People, plans and preferences, stored only on this Mac.")
                Button("Get started") { model.next() }.buttonStyle(InkButtonStyle()).padding(.top, 8)
            }
        case .microphone:
            VStack(alignment: .leading, spacing: 16) {
                lead("Omi listens only when you call it, “Hey Omi”, “Omi”, or a tap on Option.")
                permission("Microphone", "To hear you. Audio stays on this Mac.", allowed: model.micAllowed, action: "Allow", model.requestMic)
                nav(canContinue: model.micAllowed)
            }
        case .keyboard:
            VStack(alignment: .leading, spacing: 16) {
                lead("These let Omi notice your Option and Control taps and type for you. Omi turns on by itself as soon as you flip them.")
                permission("Input Monitoring", "To notice when you tap Option or Control.", allowed: model.inputMonitoringAllowed, action: "Open Settings", model.requestInputMonitoring)
                permission("Accessibility", "To type your dictation and press buttons in apps.", allowed: model.accessibilityAllowed, action: "Open Settings", model.openAccessibility)
                permission("Screen Recording", "So Omi can see and work in any app for you (optional).", allowed: model.screenAllowed, action: "Allow", model.requestScreen)
                Text("Mail and Calendar are asked later, only when you first use them.")
                    .font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3)
                nav(canContinue: model.inputMonitoringAllowed && model.accessibilityAllowed)
            }
        case .voice:
            VStack(alignment: .leading, spacing: 12) {
                lead("How should Omi sound? You can change it any time in Settings.")
                ForEach(model.voices) { v in
                    HStack(spacing: 12) {
                        Image(systemName: model.chosenVoice == v.id ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(model.chosenVoice == v.id ? OmiTheme.accent : OmiTheme.tx4).font(.system(size: 17))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(v.name).font(OmiTheme.body(15).weight(.medium)).foregroundStyle(OmiTheme.tx)
                            Text(v.detail).font(OmiTheme.body(13)).foregroundStyle(OmiTheme.tx3)
                        }
                        Spacer()
                        Button { model.previewVoice(v.id) } label: { Image(systemName: "play.fill") }.buttonStyle(SoftButtonStyle())
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(OmiTheme.bg, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(model.chosenVoice == v.id ? OmiTheme.accentLine : OmiTheme.line))
                    .contentShape(Rectangle())
                    .onTapGesture { model.chosenVoice = v.id; model.chooseVoice(v.id); model.previewVoice(v.id) }
                }
                nav(canContinue: true)
            }
        case .voiceID:
            VStack(alignment: .leading, spacing: 12) {
                lead("Say these three lines so only you can wake Omi. It also tunes “Omi” to how you say it.")
                ForEach(0..<3, id: \.self) { i in
                    HStack(spacing: 12) {
                        Image(systemName: model.enrolled[i] ? "checkmark.circle.fill" : (model.recordingIndex == i ? "waveform.circle.fill" : "mic.circle"))
                            .foregroundStyle(model.enrolled[i] || model.recordingIndex == i ? OmiTheme.accent : OmiTheme.tx4).font(.system(size: 20))
                        Text("“\(OnboardingModel.enrollPhrases[i])”").font(OmiTheme.body(15)).foregroundStyle(OmiTheme.tx)
                        Spacer()
                        if !model.enrolled[i] {
                            Button(model.recordingIndex == i ? "Listening…" : "Record") { model.recordPhrase(i) }
                                .buttonStyle(InkButtonStyle()).disabled(model.recordingIndex != nil || !model.enrollAvailable)
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(OmiTheme.bg, in: RoundedRectangle(cornerRadius: 14))
                }
                if !model.enrollMessage.isEmpty {
                    Text(model.enrollMessage).font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3)
                }
                nav(canContinue: true, label: model.enrolled.allSatisfy { $0 } ? "Continue" : "Skip for now")
            }
        case .chrome:
            VStack(alignment: .leading, spacing: 14) {
                lead("Optional: let Omi read pages, switch tabs and play YouTube in Chrome.")
                if model.chrome.chromeInstalled, !model.chrome.profiles.isEmpty {
                    ChromeProfilesList(model: model.chrome, compact: true)
                    Text("Click Set up for each profile you use.").font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3)
                } else {
                    stepRow(1, "Open Chrome's extensions page and switch on Developer mode.") {
                        Button("Open in Chrome", action: model.openChromeExtensions).buttonStyle(SoftButtonStyle())
                    }
                    stepRow(2, "Click “Load unpacked” and pick the Omi extension folder.") {
                        Button("Show folder", action: model.revealExtension).buttonStyle(SoftButtonStyle())
                    }
                    stepRow(3, "Do it once in each Chrome profile you use.") { EmptyView() }
                    if model.chromeConnected { Badge("Chrome connected", tone: .green) }
                }
                nav(canContinue: true, label: model.chromeConnected || model.chrome.anyConnected ? "Continue" : "Skip for now")
            }
        case .tryIt:
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) { Text("Tap").font(OmiTheme.title(28)); KeyCap("option"); Text("and say").font(OmiTheme.title(28)) }
                Text("“what's the time?”").font(OmiTheme.title(34)).tracking(-0.6)
                lead("Then just keep talking, Omi listens for a follow-up. Tap Control to dictate into any app, and tap it again to insert.")
                nav(canContinue: true, label: model.triedIt ? "Continue" : "Skip for now")
            }
        case .aboutYou:
            VStack(alignment: .leading, spacing: 16) {
                lead("What should Omi call you?")
                TextField("Your name", text: $model.name).textFieldStyle(.plain).font(OmiTheme.body(16))
                    .padding(.horizontal, 16).frame(height: 44).background(OmiTheme.soft, in: Capsule())
                Text("You can tell Omi more any time: “remember that…”").font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3)
                nav(canContinue: !model.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        case .done:
            VStack(alignment: .leading, spacing: 12) {
                tip("“Hey Omi” or tap Option", "Ask anything, then keep talking. Say “stop” or tap Option to interrupt; “thanks” or Esc when done.")
                tip("Tap Control", "Dictate into any app; tap again to insert. Double-tap to paste your last dictation.")
                tip("“That was wrong”", "Saves a report so it gets fixed.")
                tip("Settings", "Voices, speed, memory and privacy. Right-click the menu-bar icon.")
                Toggle(isOn: $model.sendErrorReports) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Send error reports").font(OmiTheme.body(15).weight(.medium)).foregroundStyle(OmiTheme.tx)
                        Text("When a task fails or gets stuck: timings and error codes, names masked. Never audio or messages.")
                            .font(OmiTheme.body(13.5)).foregroundStyle(OmiTheme.tx3).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.checkbox).padding(.top, 4)
                Button("Start using Omi") { model.finish(model.name) }.buttonStyle(InkButtonStyle()).padding(.top, 6)
            }
        }
    }

    private func stepRow<T: View>(_ n: Int, _ text: String, @ViewBuilder trailing: () -> T) -> some View {
        HStack(spacing: 12) {
            Text("\(n)").font(OmiTheme.body(13).weight(.semibold)).foregroundStyle(OmiTheme.tx)
                .frame(width: 24, height: 24).background(OmiTheme.soft, in: Circle())
            Text(text).font(OmiTheme.body(14.5)).foregroundStyle(OmiTheme.tx2).fixedSize(horizontal: false, vertical: true)
            Spacer()
            trailing()
        }
    }
    private func tip(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(OmiTheme.body(15).weight(.medium)).foregroundStyle(OmiTheme.tx)
            Text(detail).font(OmiTheme.body(13.5)).foregroundStyle(OmiTheme.tx3)
        }
    }
    private func lead(_ t: String) -> some View {
        Text(t).font(OmiTheme.title(24)).tracking(-0.4).lineSpacing(3).foregroundStyle(OmiTheme.tx)
            .fixedSize(horizontal: false, vertical: true)
    }
    private func promise(_ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(OmiTheme.accent).font(.system(size: 18))
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(OmiTheme.body(15).weight(.medium)).foregroundStyle(OmiTheme.tx)
                Text(detail).font(OmiTheme.body(14)).foregroundStyle(OmiTheme.tx3)
            }
        }
    }
    private func permission(_ title: String, _ why: String, allowed: Bool, action: String, _ run: @escaping () -> Void) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(OmiTheme.body(15).weight(.medium)).foregroundStyle(OmiTheme.tx)
                Text(why).font(OmiTheme.body(13.5)).foregroundStyle(OmiTheme.tx3)
            }
            Spacer()
            if allowed { Badge("Allowed", tone: .green) } else { Button(action, action: run).buttonStyle(InkButtonStyle()) }
        }
        .padding(16)
        .background(OmiTheme.bg, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(allowed ? OmiTheme.line : OmiTheme.accentLine))
    }
    private func nav(canContinue: Bool, label: String = "Continue") -> some View {
        HStack {
            Button("Back") { model.back() }.buttonStyle(SoftButtonStyle())
            Spacer()
            Button(label) { model.next() }.buttonStyle(InkButtonStyle()).disabled(!canContinue).opacity(canContinue ? 1 : 0.4)
        }.padding(.top, 10)
    }
}
