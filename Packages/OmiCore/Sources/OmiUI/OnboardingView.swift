import SwiftUI

/// First-run onboarding (implementation.md Step 29.1). Permission checks/requests are injected by the app.
@MainActor @Observable
public final class OnboardingModel {
    public enum Step: Int, CaseIterable, Sendable { case welcome, microphone, keyboard, tryIt, aboutYou, done }
    public var step: Step = .welcome
    public var micAllowed = false
    public var inputMonitoringAllowed = false
    public var accessibilityAllowed = false
    public var triedIt = false
    public var name = ""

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
        .frame(width: 900, height: 600)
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
        .frame(width: 430, height: 600, alignment: .bottomLeading)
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
        case .microphone: "So Omi\ncan hear you."
        case .keyboard: "Two quick\nswitches."
        case .tryIt: "Say it.\nOmi does it."
        case .aboutYou: "A little\nabout you."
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
                promise("Remembers you", "People, plans and preferences — stored only on this Mac.")
                Button("Get started") { model.next() }.buttonStyle(InkButtonStyle()).padding(.top, 8)
            }
        case .microphone:
            VStack(alignment: .leading, spacing: 16) {
                lead("Omi listens only when you call it — “Hey Omi”, “Omi”, or a tap on Option.")
                permission("Microphone", "To hear you. Audio stays on this Mac.", allowed: model.micAllowed, action: "Allow", model.requestMic)
                nav(canContinue: model.micAllowed)
            }
        case .keyboard:
            VStack(alignment: .leading, spacing: 16) {
                lead("These let Omi notice your Option and Control taps and type for you. Omi turns on by itself as soon as you flip them.")
                permission("Input Monitoring", "To notice when you tap Option or Control.", allowed: model.inputMonitoringAllowed, action: "Open Settings", model.requestInputMonitoring)
                permission("Accessibility", "To type your dictation and press buttons in apps.", allowed: model.accessibilityAllowed, action: "Open Settings", model.openAccessibility)
                Text("Mail, Calendar and Screen Recording are asked later, only when you first use them.")
                    .font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3)
                nav(canContinue: model.inputMonitoringAllowed && model.accessibilityAllowed)
            }
        case .tryIt:
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) { Text("Tap").font(OmiTheme.title(28)); KeyCap("option"); Text("and say").font(OmiTheme.title(28)) }
                Text("“open Calculator”").font(OmiTheme.title(34)).tracking(-0.6)
                lead("Runs entirely on your Mac. Tap Control to dictate into any app, and tap it again to insert.")
                nav(canContinue: true, label: model.triedIt ? "Continue" : "Skip for now")
            }
        case .aboutYou:
            VStack(alignment: .leading, spacing: 16) {
                lead("What should Omi call you?")
                TextField("Your name", text: $model.name).textFieldStyle(.plain).font(OmiTheme.body(16))
                    .padding(.horizontal, 16).frame(height: 44).background(OmiTheme.soft, in: Capsule())
                Text("You can tell Omi more any time: “remember that…”").font(OmiTheme.meta(13)).foregroundStyle(OmiTheme.tx3)
                nav(canContinue: true)
            }
        case .done:
            VStack(alignment: .leading, spacing: 16) {
                lead("Say “Hey Omi” or tap Option any time. Tap Control to dictate. Add your AI provider in Settings → Providers for bigger tasks.")
                Button("Start using Omi") { model.finish(model.name) }.buttonStyle(InkButtonStyle())
            }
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
