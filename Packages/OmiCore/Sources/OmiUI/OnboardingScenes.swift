import AppKit
import SwiftUI

// Setup furniture and the hero's live mini scenes (Paper): a soft grey panel holding a small white Mac window
// with Omi's dark island pill, keycaps that light up, a mini System Settings card.

// MARK: - Window furniture

/// Six 22×3 pt segments, top centre. Filled segments are ink; a newly filled one draws in from the left.
struct SetupProgress: View {
    let filled: Int
    var count = OnboardingModel.numberedSteps
    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<count, id: \.self) { i in
                Capsule().fill(Paper.hairline)
                    .overlay(alignment: .leading) {
                        Capsule().fill(Paper.ink).scaleEffect(x: i < filled ? 1 : 0.001, anchor: .leading)
                    }
                    .frame(width: 22, height: 3)
            }
        }
        .animation(Paper.outQuint(0.42), value: filled)
        .accessibilityElement().accessibilityLabel("Setup progress").accessibilityValue("Step \(filled) of \(count)")
    }
}

/// Mutes / unmutes Omi's voice guide and the music.
struct SpeakerButton: View {
    let on: Bool
    let speaking: Bool
    let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Image(systemName: on ? "speaker.wave.2" : "speaker.slash")
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(hover ? Paper.ink : Paper.ink3)
                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: on && speaking)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(on ? "Mute Omi\u{2019}s voice and music" : "Turn sound on")
        .accessibilityLabel(on ? "Mute sound" : "Turn sound on")
    }
}

/// Three tiny level bars (Record button while listening).
struct LevelDots: View {
    let level: Double
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { i in
                    Capsule().fill(Paper.ink)
                        .frame(width: 2.5, height: 3 + 7 * min(1, level) * (0.6 + 0.4 * abs(sin(t * 7 + Double(i) * 1.3))))
                }
            }
        }
    }
}

/// A Chrome profile's real picture (from the profile folder), else an initial on a quiet tile.
struct ChromeAvatar: View {
    let profile: ChromeProfileRow
    let size: CGFloat
    var body: some View {
        if let img = Self.picture(profile.id) {
            Image(nsImage: img).resizable().scaledToFill().frame(width: size, height: size).clipShape(Circle())
        } else {
            let hues: [UInt32] = [0x556ADC, 0x0A84FF, 0x34C759, 0xAF52DE, 0xFF9500]
            let c = Color(hex: hues[abs(profile.id.hashValue) % hues.count])
            Text(String(profile.name.prefix(1)).uppercased())
                .font(Paper.ui(size * 0.45, .semibold)).foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(c, in: Circle())
        }
    }
    @MainActor private static var cache: [String: NSImage?] = [:]
    @MainActor static func picture(_ id: String) -> NSImage? {
        if let c = cache[id] { return c }
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome/\(id)/Google Profile Picture.png")
        let img = NSImage(contentsOf: url)
        cache[id] = img
        return img
    }
}

@MainActor private var omiIcon: NSImage { NSApp?.applicationIconImage ?? NSImage() }

// MARK: - The hero

/// The right-hand panel: soft grey, 330×400, a live mini scene per step that cross-fades on step change.
struct Hero: View {
    @Bindable var model: OnboardingModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            Paper.soft
            scene
                .id(sceneKey)
                .transition(reduceMotion ? .opacity : .asymmetric(
                    insertion: .opacity.combined(with: .scale(scale: 0.97)).animation(Paper.outQuint(0.5).delay(0.08)),
                    removal: .opacity.animation(.easeIn(duration: 0.16))))
        }
        .accessibilityHidden(true)
    }

    /// Steps that share a scene (pill in a window) keep it, so only the words change.
    private var sceneKey: String {
        switch model.step {
        case .signIn, .consent, .name, .language, .done: "window"
        case .tour: "tour\(model.tourPage)"
        default: "\(model.step.rawValue)"
        }
    }

    @ViewBuilder private var scene: some View {
        switch model.step {
        case .signIn, .consent, .name, .language, .done: WindowScene(model: model)
        case .permissions: PermissionScene(model: model)
        case .teach: TeachScene(model: model)
        case .keys: KeysScene(option: model.optionDown, control: model.controlDown,
                              optionFelt: model.optionFelt, controlFelt: model.controlFelt, assistant: model.assistant)
        case .chrome: ChromeScene(chrome: model.chrome)
        case .tour: TourScene(page: model.tourPage, t: model.tourPosterTime)
        }
    }
}

/// A small white Mac window (230×150): three grey dots, a hairline, faint lines of text.
struct MiniWindow<Overlay: View>: View {
    var width: CGFloat = 230
    var height: CGFloat = 150
    @ViewBuilder var overlay: Overlay
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { _ in Circle().fill(Color(hex: 0xE5E7EB)).frame(width: 6, height: 6) }
            }
            .padding(.leading, 8).frame(height: 16)
            Rectangle().fill(Paper.hairline).frame(height: 1)
            VStack(alignment: .leading, spacing: 7) {
                ForEach(0..<4, id: \.self) { i in
                    Capsule().fill(Color(hex: 0xF2F2F2)).frame(width: [118, 150, 96, 132][i], height: 4)
                }
            }
            .padding(.leading, 14).padding(.top, 60)
            Spacer(minLength: 0)
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .background(Color.white, in: shape)
        .overlay(alignment: .topTrailing) { overlay }
        .shadow(color: Color(hex: 0x0F172A).opacity(0.10), radius: 15, y: 10)
        .shadow(color: Color(hex: 0x0F172A).opacity(0.04), radius: 1, y: 0.5)
    }
}

/// Omi's dark island pill in miniature: optional icon, voice bars, a few words.
struct MiniPill: View {
    var text: String
    var level: Double
    var live: Bool
    var icon = false
    var body: some View {
        HStack(spacing: 7) {
            if icon { Image(nsImage: omiIcon).resizable().interpolation(.high).frame(width: 15, height: 15) }
            MiniBars(level: level, live: live)
            Text(text).font(Paper.ui(10.5, .medium)).foregroundStyle(.white).lineLimit(1)
                .contentTransition(.interpolate)
        }
        .padding(.leading, icon ? 6 : 10).padding(.trailing, 10).frame(height: 26)
        .background(Paper.night, in: Capsule())
        .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: text)
    }
}

/// Seven thin white bars: breathing at rest, speech-like while Omi talks or you speak.
struct MiniBars: View {
    var level: Double
    var live: Bool
    var count = 7
    var color: Color = .white
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let base: [Double] = [0.45, 0.8, 0.6, 1, 0.55, 0.85, 0.5, 0.7, 0.4]
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { ctx in
            let t = reduceMotion ? 0 : ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<count, id: \.self) { i in
                    let b = Self.base[i % Self.base.count]
                    let breathe = 0.55 + 0.15 * sin(t * 1.6 + Double(i) * 0.7)
                    let speech = 0.25 + 0.75 * min(1, level) * (0.6 + 0.4 * sin(t * (7 + Double(i)) + Double(i) * 1.9))
                    Capsule().fill(color.opacity(0.92))
                        .frame(width: 2, height: max(2, 13 * b * (live ? speech : breathe)))
                }
            }
            .frame(height: 13)
        }
    }
}

/// A gentle synthetic speech level (Omi talking in a scene).
struct SpeechLevel<Content: View>: View {
    var active: Bool
    @ViewBuilder var content: (Double) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || !active)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            content(active ? 0.45 + 0.55 * abs(sin(t * 3.6)) * abs(sin(t * 1.4 + 0.8)) : 0)
        }
    }
}

// MARK: - Scenes

/// Welcome, name, voice and done: the mini window with Omi's pill saying hello, the words following the step.
private struct WindowScene: View {
    @Bindable var model: OnboardingModel
    var body: some View {
        let talking = model.guideSpeaking || model.previewing != nil
        SpeechLevel(active: talking) { level in
            MiniWindow {
                MiniPill(text: line, level: level, live: talking, icon: model.step == .signIn || model.step == .done)
                    .padding(.top, 26).padding(.trailing, 10)
            }
        }
    }

    private var line: String {
        switch model.step {
        case .name: return model.firstName.isEmpty ? "Hi there, I\u{2019}m \(model.assistant)." : "Hi \(model.firstName), I\u{2019}m \(model.assistant)."
        case .language:
            if let p = model.previewing, model.hindiVoices.contains(where: { $0.id == p }) { return "\u{0928}\u{092E}\u{0938}\u{094D}\u{0924}\u{0947}" }
            let v = model.voices.first { $0.id == model.chosenVoice }?.name ?? model.assistant
            return "Hi, I\u{2019}m \(v)."
        case .done: return model.firstName.isEmpty ? "Ready when you are." : "Ready when you are, \(model.firstName)."
        case .consent: return "Thanks for testing."
        default: return "Hey, I\u{2019}m \(model.assistant)."
        }
    }
}

/// Where to click: the microphone prompt, then a mini System Settings card whose Omi switch turns on.
private struct PermissionScene: View {
    @Bindable var model: OnboardingModel
    var body: some View {
        ZStack {
            switch stage {
            case 0: MicPrompt().transition(.opacity.combined(with: .scale(scale: 0.97)))
            case 1: MiniPane(pane: "Accessibility", granted: false).transition(.opacity.combined(with: .scale(scale: 0.97)))
            case 2: MiniPane(pane: "Input Monitoring", granted: false).transition(.opacity.combined(with: .scale(scale: 0.97)))
            default: MiniPane(pane: "Screen Recording", granted: true).transition(.opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .animation(.spring(response: 0.5, dampingFraction: 0.86), value: stage)
    }

    private var stage: Int {
        [model.micAllowed, model.accessibilityAllowed, model.inputMonitoringAllowed].firstIndex(of: false) ?? 3
    }
}

/// "Privacy & Security › <pane>": Omi's row with a switch that turns on in a slow loop (or stays on).
private struct MiniPane: View {
    let pane: String
    let granted: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { ctx in
            let c = ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3.6)
            let on = granted || reduceMotion || (c > 1.3 && c < 3.2)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Text("Privacy & Security").foregroundStyle(Paper.ink3)
                    Image(systemName: "chevron.right").font(.system(size: 7, weight: .semibold)).foregroundStyle(Paper.ink4)
                    Text(granted ? "All set" : pane).foregroundStyle(Paper.ink3)
                }
                .font(Paper.ui(10))
                row(icon: AnyView(IconSquare("app.dashed", Color(hex: 0xC7C7CC), size: 16)), name: "Other app", on: false, faded: true)
                    .padding(.top, 10)
                Rectangle().fill(Paper.hairline).frame(height: 1)
                row(icon: AnyView(Image(nsImage: omiIcon).resizable().interpolation(.high).frame(width: 16, height: 16)), name: "Nument", on: on, faded: false)
                Text(granted ? "Everything Nument needs is on." : "Turn on Nument, then come back.")
                    .font(Paper.ui(10.5)).foregroundStyle(Paper.ink3).padding(.top, 8)
            }
            .padding(12)
            .frame(width: 250, alignment: .leading)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .shadow(color: Color(hex: 0x0F172A).opacity(0.10), radius: 15, y: 10)
        }
    }

    private func row(icon: AnyView, name: String, on: Bool, faded: Bool) -> some View {
        HStack(spacing: 8) {
            icon
            Text(name).font(Paper.ui(11.5, faded ? .regular : .medium)).foregroundStyle(faded ? Paper.ink4 : Paper.ink)
            Spacer()
            Capsule().fill(on ? Paper.accent : Color(hex: 0xE3E3E6))
                .frame(width: 26, height: 15)
                .overlay(alignment: on ? .trailing : .leading) {
                    Circle().fill(.white).frame(width: 11, height: 11).padding(2).shadow(color: .black.opacity(0.18), radius: 1, y: 0.5)
                }
                .animation(.spring(response: 0.32, dampingFraction: 0.72), value: on)
        }
        .frame(height: 28)
    }
}

/// The macOS microphone prompt in miniature, its Allow button gently ringed.
private struct MicPrompt: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { ctx in
            let pulse = reduceMotion ? 0.5 : 0.5 + 0.5 * sin(ctx.date.timeIntervalSinceReferenceDate * 2.4)
            VStack(spacing: 7) {
                Image(nsImage: omiIcon).resizable().interpolation(.high).frame(width: 34, height: 34)
                Text("\u{201C}Nument\u{201D} would like to access the microphone.")
                    .font(Paper.ui(11, .semibold)).foregroundStyle(Paper.ink)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                Text("So Omi can hear you when you call it.")
                    .font(Paper.ui(10)).foregroundStyle(Paper.ink3).multilineTextAlignment(.center)
                HStack(spacing: 6) {
                    Text("Don\u{2019}t Allow").font(Paper.ui(10.5, .medium)).foregroundStyle(Paper.ink)
                        .frame(maxWidth: .infinity).frame(height: 22)
                        .background(Paper.soft, in: Capsule())
                    Text("Allow").font(Paper.ui(10.5, .medium)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity).frame(height: 22)
                        .background(Paper.button, in: Capsule())
                        .background(Capsule().fill(Paper.accent.opacity(0.18 * pulse)).padding(-3))
                }
                .padding(.top, 5)
            }
            .padding(14)
            .frame(width: 214)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: Color(hex: 0x0F172A).opacity(0.10), radius: 15, y: 10)
        }
    }
}

/// The line to say, and Omi's pill listening to you.
private struct TeachScene: View {
    @Bindable var model: OnboardingModel
    var body: some View {
        let i = model.enrolled.firstIndex(of: false)
        let recording = model.recordingIndex != nil
        VStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 4) {
                    ForEach(0..<3, id: \.self) { k in
                        Capsule().fill(model.enrolled[k] ? Paper.ink : Paper.hairline).frame(width: k == i ? 18 : 7, height: 4)
                    }
                }
                Text(i.map { "\u{201C}\(model.enrollPhrases[$0])\u{201D}" } ?? "\(model.assistant) knows your voice now.")
                    .font(Paper.title(18)).tracking(-0.3).foregroundStyle(Paper.ink)
                    .lineSpacing(1).fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
            }
            .padding(16)
            .frame(width: 236, alignment: .leading)
            .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: Color(hex: 0x0F172A).opacity(0.10), radius: 15, y: 10)
            MiniPill(text: recording ? "Listening\u{2026}" : (i == nil ? "Only you can wake me." : "Tap Record, then say it."),
                     level: model.level, live: recording, icon: true)
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: model.enrolled)
    }
}

/// Two keycaps that sink and ring indigo while held, and a quiet status line.
private struct KeysScene: View {
    let option: Bool, control: Bool, optionFelt: Bool, controlFelt: Bool
    var assistant = "Omi"
    var body: some View {
        VStack(spacing: 18) {
            HStack(spacing: 12) {
                Keycap(glyph: "\u{2303}", label: "control", down: control)
                Keycap(glyph: "\u{2325}", label: "option", down: option)
            }
            HStack(spacing: 6) {
                if optionFelt && controlFelt { PaperCheck(size: 14).transition(.scale.combined(with: .opacity)) }
                Text(status).font(Paper.ui(11.5)).foregroundStyle(Paper.ink3).contentTransition(.opacity)
            }
            .animation(.easeOut(duration: 0.15), value: status)
        }
    }
    private var status: String {
        if option { return "Talking to \(assistant)" }
        if control { return "Dictating" }
        if optionFelt && controlFelt { return "Both keys work" }
        if optionFelt { return "Option works. Now Control." }
        if controlFelt { return "Control works. Now Option." }
        return "Tap a key"
    }
}

/// The real Chrome icon over a mini browser window where Omi's pill helps with the page.
private struct ChromeScene: View {
    @Bindable var chrome: ChromeSetupModel
    var body: some View {
        let connected = chrome.profiles.contains(where: \.connected)
        VStack(spacing: 18) {
            AppIcon("com.google.Chrome", size: 52, fallback: ("globe", Color(hex: 0x0A84FF)))
                .shadow(color: .black.opacity(0.12), radius: 6, y: 4)
            SpeechLevel(active: connected) { level in
                MiniWindow {
                    MiniPill(text: connected ? "Summarizing this page" : "Summarize this page", level: level, live: connected)
                        .padding(.top, 26).padding(.trailing, 10)
                }
            }
        }
        .animation(.easeOut(duration: 0.25), value: connected)
    }
}
