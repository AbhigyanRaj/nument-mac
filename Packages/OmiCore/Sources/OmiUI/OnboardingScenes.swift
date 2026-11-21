import AppKit
import SwiftUI

// Setup's look: a light, airy window (always light, whatever the system appearance), warm Omi accent, soft
// white glass controls, and a round porthole onto a drifting dawn sky with frosted glass objects floating in it.

enum SetupInk {
    static let text = Color(hex: 0x1A1A1A)
    static let secondary = Color(hex: 0x6B6B70)
    static let tertiary = Color(hex: 0xA2A2A8)
    static let hairline = Color(hex: 0xECE9E5)
    static let hairlineStrong = Color(hex: 0xDEDAD5)
    static let accent = Color(hex: 0xF2994A)
    static let accentDeep = Color(hex: 0xD9752A)
    static let accentFill = LinearGradient(colors: [Color(hex: 0xF7B373), Color(hex: 0xEC8838)], startPoint: .top, endPoint: .bottom)
    static let shadow = Color(hex: 0x5A4A3A)
}

// MARK: - Window furniture

/// White surface fading at the floor to a warm tint.
struct SetupBackdrop: View {
    var body: some View {
        ZStack {
            Color.white
            LinearGradient(stops: [.init(color: .white.opacity(0), location: 0.58),
                                   .init(color: Color(hex: 0xFFF5EC), location: 0.86),
                                   .init(color: Color(hex: 0xFDEBDC), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
    }
}

/// Thin full-width progress line in the warm accent with a soft moving sheen.
struct SetupProgress: View {
    let value: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        GeometryReader { g in
            let w = max(10, g.size.width * value)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.black.opacity(0.05))
                Capsule()
                    .fill(LinearGradient(colors: [Color(hex: 0xF9D2AA), Color(hex: 0xF2994A), Color(hex: 0xEC8838)],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: w)
                    .overlay {
                        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { ctx in
                            let p = (ctx.date.timeIntervalSinceReferenceDate / 2.6).truncatingRemainder(dividingBy: 1)
                            LinearGradient(colors: [.white.opacity(0), .white.opacity(0.75), .white.opacity(0)], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 90)
                                .offset(x: -90 + (w + 180) * p - w / 2 + 45)
                        }
                        .frame(width: w).clipShape(Capsule())
                    }
                    .animation(.spring(response: 0.7, dampingFraction: 0.9), value: value)
            }
        }
        .frame(height: 4)
        .accessibilityElement().accessibilityLabel("Setup progress").accessibilityValue("\(Int(value * 100)) percent")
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
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(SetupInk.secondary)
                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: on && speaking)
                .frame(width: 40, height: 40)
                .background(Color.white.opacity(hover ? 0.95 : 0.6), in: Circle())
                .overlay(Circle().strokeBorder(SetupInk.hairline, lineWidth: hover ? 1 : 0))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(on ? "Mute Omi's voice and music" : "Turn sound on")
        .accessibilityLabel(on ? "Mute sound" : "Turn sound on")
    }
}

// MARK: - Buttons, fields, cards

/// The primary action: soft white frosted pill with a luminous rim and an inner highlight, dark text.
struct GlassPillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { StyleBody(configuration: configuration) }
    private struct StyleBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false
        var body: some View {
            configuration.label
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(enabled ? SetupInk.text : SetupInk.tertiary)
                .padding(.horizontal, 30)
                .frame(minWidth: 156).frame(height: 50)
                .background { GlassPillSurface(radius: 25, lifted: enabled && hover) }
                .scaleEffect(configuration.isPressed ? 0.975 : 1)
                .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.18), value: hover)
                .onHover { hover = $0 }
        }
    }
}

/// White frosted surface: soft vertical fill, a rim that catches light (white top, faint dawn tint below),
/// an inner top highlight and a warm, low shadow.
struct GlassPillSurface: View {
    var radius: CGFloat
    var lifted = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        shape
            .fill(LinearGradient(colors: [Color.white, Color(hex: 0xF8F6F4)], startPoint: .top, endPoint: .bottom))
            .overlay(shape.strokeBorder(
                LinearGradient(colors: [Color.white, Color(hex: 0xE7DEF0), Color(hex: 0xF4D4BE)],
                               startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.2))
            .overlay(shape.inset(by: 2).stroke(
                LinearGradient(colors: [.white, .white.opacity(0)], startPoint: .top, endPoint: .center), lineWidth: 1.5))
            .overlay(shape.strokeBorder(Color.black.opacity(0.06), lineWidth: 0.5))
            .shadow(color: SetupInk.shadow.opacity(lifted ? 0.16 : 0.11), radius: lifted ? 14 : 10, y: lifted ? 6 : 4)
            .shadow(color: Color(hex: 0xC9A6E0).opacity(0.10), radius: 2, y: 1)
    }
}

/// Small white glass button inside cards ("Allow", "Record", "Set up").
struct SmallGlassButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { StyleBody(configuration: configuration) }
    private struct StyleBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.isEnabled) private var enabled
        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(enabled ? SetupInk.text : SetupInk.tertiary)
                .padding(.horizontal, 15).frame(height: 32)
                .background { GlassPillSurface(radius: 16) }
                .scaleEffect(configuration.isPressed ? 0.96 : 1)
                .animation(.spring(response: 0.22, dampingFraction: 0.7), value: configuration.isPressed)
        }
    }
}

/// Quiet text button ("Back", "Skip for now").
struct QuietButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { StyleBody(configuration: configuration) }
    private struct StyleBody: View {
        let configuration: ButtonStyleConfiguration
        @State private var hover = false
        var body: some View {
            configuration.label
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(hover ? SetupInk.text : SetupInk.secondary)
                .padding(.horizontal, 16).frame(height: 40)
                .background(Color.black.opacity(configuration.isPressed ? 0.06 : hover ? 0.035 : 0), in: Capsule())
                .contentShape(Capsule())
                .onHover { hover = $0 }
                .animation(.easeOut(duration: 0.15), value: hover)
        }
    }
}

struct PressScaleStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

/// Soft white input with a hairline border; warm ring when focused.
struct SetupField: ViewModifier {
    let focused: Bool
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        content
            .padding(.horizontal, 16).frame(height: 50)
            .background(shape.fill(Color(hex: 0xFCFBFA)))
            .overlay(shape.strokeBorder(focused ? SetupInk.accent.opacity(0.75) : SetupInk.hairlineStrong, lineWidth: focused ? 1.5 : 1))
            .shadow(color: SetupInk.accent.opacity(focused ? 0.16 : 0), radius: 6)
            .animation(.easeOut(duration: 0.18), value: focused)
    }
}

extension View {
    /// A white card floating on the window: hairline edge, inner top highlight, soft warm shadow.
    func setupCard(radius: CGFloat = 20) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return background(shape.fill(Color.white))
            .overlay(shape.strokeBorder(SetupInk.hairline, lineWidth: 1))
            .overlay(shape.inset(by: 1).stroke(LinearGradient(colors: [.white, .white.opacity(0)], startPoint: .top, endPoint: .center), lineWidth: 1))
            .shadow(color: SetupInk.shadow.opacity(0.06), radius: 18, y: 8)
            .shadow(color: SetupInk.shadow.opacity(0.03), radius: 2, y: 1)
    }
}

/// A small keycap glyph (⌥ / ⌃) for rows.
struct KeyGlyph: View {
    let key: String
    init(_ key: String) { self.key = key }
    var body: some View {
        Text(key).font(.system(size: 16, weight: .medium)).foregroundStyle(SetupInk.text)
            .frame(width: 32, height: 32)
            .background { GlassPillSurface(radius: 8) }
    }
}

/// Three tiny level bars (Record button while listening).
struct LevelDots: View {
    let level: Double
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2.5) {
                ForEach(0..<3, id: \.self) { i in
                    Capsule().fill(SetupInk.accentFill)
                        .frame(width: 4, height: 4 + 8 * min(1, level) * (0.6 + 0.4 * abs(sin(t * 7 + Double(i) * 1.3))))
                }
            }
        }
    }
}

/// A Chrome profile's real picture (from the profile folder), else a warm initial.
struct ChromeAvatar: View {
    let profile: ChromeProfileRow
    let size: CGFloat
    var body: some View {
        if let img = Self.picture(profile.id) {
            Image(nsImage: img).resizable().scaledToFill().frame(width: size, height: size).clipShape(Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.8), lineWidth: 1.5))
        } else {
            let hues: [UInt32] = [0xF2994A, 0x5E9EF5, 0x7BC47F, 0xB98AE8, 0xEF7A85]
            let c = Color(hex: hues[abs(profile.id.hashValue) % hues.count])
            Text(String(profile.name.prefix(1)).uppercased())
                .font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(LinearGradient(colors: [c.mix(with: .white, by: 0.2), c], startPoint: .top, endPoint: .bottom), in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.8), lineWidth: 1.5))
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

// MARK: - The porthole

enum SkyPhoto: String, Hashable {
    case dawn = "sky-dawn-2", calm = "sky-dawn-1", dusk = "sky-dusk-3"
    @MainActor private static var cache: [SkyPhoto: NSImage?] = [:]
    @MainActor var image: NSImage? {
        if let c = Self.cache[self] { return c }
        let img = Bundle.main.url(forResource: rawValue, withExtension: "jpg", subdirectory: "Onboarding").flatMap(NSImage.init(contentsOf:))
        Self.cache[self] = img
        return img
    }
}

/// A round window onto Omi's dawn sky, with a lens-like rim, and the step's live mini scene inside.
struct Porthole: View {
    @Bindable var model: OnboardingModel
    static let diameter: CGFloat = 430

    private var photo: SkyPhoto {
        switch model.step {
        case .permissions, .keys: .calm
        case .done: .dusk
        default: .dawn
        }
    }

    var body: some View {
        let d = Self.diameter
        ZStack {
            SkySurface(photo: photo, diameter: d)
            ZStack { scene }
                .id(model.step)
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .scale(scale: 0.94)).animation(.spring(response: 0.6, dampingFraction: 0.85).delay(0.12)),
                    removal: .opacity.combined(with: .scale(scale: 1.03)).animation(.easeIn(duration: 0.2))))
        }
        .frame(width: d, height: d)
        .clipShape(Circle())
        .overlay(LensRim())
        .background {
            Circle().fill(Color(hex: 0xF6E2D6))
                .shadow(color: Color(hex: 0x6E587E).opacity(0.22), radius: 42, y: 26)
                .shadow(color: Color(hex: 0xF2994A).opacity(0.12), radius: 70, y: 10)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private var scene: some View {
        switch model.step {
        case .welcome: WelcomeScene()
        case .name: NameScene(name: model.name)
        case .language: LanguageScene(model: model)
        case .permissions: PermissionScene(model: model)
        case .teach: TeachScene(model: model)
        case .keys: KeysScene(option: model.optionDown, control: model.controlDown, felt: model.optionFelt || model.controlFelt)
        case .chrome: ChromeScene(chrome: model.chrome)
        case .done: DoneScene()
        }
    }
}

/// The bright, lens-like edge of the porthole.
private struct LensRim: View {
    var body: some View {
        ZStack {
            Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.95), .white.opacity(0.35), .white.opacity(0.85)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 5)
            Circle().inset(by: 5).stroke(Color.black.opacity(0.10), lineWidth: 6).blur(radius: 5)
                .clipShape(Circle().inset(by: 5))
            Circle().strokeBorder(Color.black.opacity(0.07), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
    }
}

/// The sky photo with a very slow Ken Burns drift, a faint living mesh of light on top, cross-fading between photos.
private struct SkySurface: View {
    let photo: SkyPhoto
    let diameter: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 24, paused: reduceMotion)) { ctx in
            let t = reduceMotion ? 0 : ctx.date.timeIntervalSinceReferenceDate
            let phase = (1 - cos(2 * .pi * t / 80)) / 2               // 40 s in, 40 s out
            ZStack {
                ZStack {
                    if let img = photo.image {
                        Image(nsImage: img).resizable().interpolation(.high).scaledToFill()
                            .frame(width: diameter + 40, height: diameter + 40)
                            .scaleEffect(1 + 0.06 * phase)
                            .offset(x: 12 * sin(2 * .pi * t / 97), y: 9 * sin(2 * .pi * t / 131))
                    } else {
                        DawnMesh(t: t)
                        CloudWisps(t: t)
                    }
                }
                .id(photo)
                .transition(.opacity)
                DawnMesh(t: t).opacity(photo.image == nil ? 0 : 0.22).blendMode(.softLight)
            }
            .frame(width: diameter, height: diameter)
        }
        .animation(.easeInOut(duration: 1.2), value: photo)
    }
}

/// Peach and apricot at the horizon fading to pale blue-violet above; interior points drift slowly.
private struct DawnMesh: View {
    let t: Double
    var body: some View {
        let w = { (k: Double, a: Double) -> Float in Float(a * sin(t / k)) }
        MeshGradient(width: 4, height: 4, points: [
            [0, 0], [0.33, 0], [0.67, 0], [1, 0],
            [0, 0.33], [0.33 + w(11, 0.05), 0.33 + w(13, 0.04)], [0.67 + w(9, 0.05), 0.30 + w(15, 0.04)], [1, 0.33],
            [0, 0.66], [0.30 + w(14, 0.05), 0.66 + w(10, 0.04)], [0.70 + w(12, 0.05), 0.62 + w(8, 0.04)], [1, 0.66],
            [0, 1], [0.33, 1], [0.67, 1], [1, 1],
        ], colors: [
            Color(hex: 0x9FB0E6), Color(hex: 0xB4B9EA), Color(hex: 0xA9B4E8), Color(hex: 0x98ACE3),
            Color(hex: 0xC9C0EA), Color(hex: 0xE4C3DE), Color(hex: 0xD8C0E6), Color(hex: 0xC4C2EC),
            Color(hex: 0xF6BFC0), Color(hex: 0xFFC9B0), Color(hex: 0xF9C2BE), Color(hex: 0xF3BCC6),
            Color(hex: 0xFFD3A8), Color(hex: 0xFFE2BD), Color(hex: 0xFFD9AE), Color(hex: 0xFFCFA2),
        ])
    }
}

/// Soft blurred cloud wisps drifting very slowly (mesh-only fallback).
private struct CloudWisps: View {
    let t: Double
    var body: some View {
        GeometryReader { g in
            let W = g.size.width
            ForEach(0..<3, id: \.self) { i in
                let speed = [70.0, 95.0, 120.0][i]
                let x = ((t / speed + Double(i) * 0.37).truncatingRemainder(dividingBy: 1)) * (W + 260) - 130
                Ellipse().fill(.white.opacity([0.45, 0.32, 0.38][i]))
                    .frame(width: [220, 160, 260][i], height: [36, 26, 44][i])
                    .blur(radius: [18, 14, 22][i])
                    .rotationEffect(.degrees(-12))
                    .position(x: x, y: g.size.height * [0.22, 0.38, 0.62][i])
            }
        }
    }
}

// MARK: - Glass objects used inside the porthole

/// The real Omi island pill in miniature: dark glass capsule, leading icon, voice bars and a few words.
struct IslandPill<Leading: View>: View {
    var text: String
    var level: Double
    var live = true
    @ViewBuilder var leading: Leading
    var body: some View {
        HStack(spacing: 10) {
            leading
            VoiceBars(level: level, live: live).frame(width: 26)
            Text(text).font(.system(size: 15, weight: .medium)).foregroundStyle(.white).lineLimit(1)
                .contentTransition(.opacity)
        }
        .padding(.leading, 9).padding(.trailing, 18).frame(height: 44)
        .glassEffect(.regular.tint(Color(hex: 0x1C1A22).opacity(0.55)), in: Capsule())
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
    }
}

/// A gentle speech-like level for the scenes' voice bars.
struct SpeechLevel<Content: View>: View {
    @ViewBuilder var content: (Double) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            content(0.55 + 0.45 * abs(sin(t * 3.6)) * abs(sin(t * 1.4 + 0.8)))
        }
    }
}

/// Frosted light glass, sampling the sky behind it.
extension View {
    func skyGlass<S: Shape>(_ shape: S, tint: Color = .white.opacity(0.10), clear: Bool = false) -> some View {
        glassEffect((clear ? Glass.clear : Glass.regular).tint(tint), in: shape)
    }
}

private var omiIcon: NSImage { NSApp.applicationIconImage ?? NSImage() }

// MARK: - Scenes

private struct WelcomeScene: View {
    var body: some View {
        VStack(spacing: 20) {
            MiniWindow()
                .frame(width: 252, height: 164)
            SpeechLevel { level in
                IslandPill(text: "Hey Omi", level: level) { AppIcon("com.apple.Notes", size: 26, fallback: ("note.text", OmiColor.yellow)) }
            }
        }
        .offset(y: 6)
    }
}

/// A tiny frosted Mac window (traffic lights, sidebar, lines of text).
private struct MiniWindow: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 5) {
                    Circle().fill(Color(hex: 0xFF5F57)); Circle().fill(Color(hex: 0xFEBC2E)); Circle().fill(Color(hex: 0x28C840))
                }
                .frame(width: 40, height: 9)
                .padding(.bottom, 6)
                ForEach(0..<4, id: \.self) { i in
                    Capsule().fill(.white.opacity(i == 1 ? 0.85 : 0.45)).frame(width: [46, 40, 52, 34][i], height: 5)
                }
                Spacer()
            }
            .padding(12)
            .frame(width: 78, alignment: .leading)
            .frame(maxHeight: .infinity)
            .background(Color.white.opacity(0.10))
            VStack(alignment: .leading, spacing: 9) {
                Capsule().fill(.white.opacity(0.9)).frame(width: 96, height: 7)
                ForEach(0..<5, id: \.self) { i in
                    Capsule().fill(.white.opacity(0.55)).frame(width: [140, 128, 146, 110, 70][i], height: 4.5)
                }
                Spacer()
            }
            .padding(.horizontal, 14).padding(.top, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .clipShape(shape)
        .skyGlass(shape, tint: .white.opacity(0.16), clear: true)
        .shadow(color: Color(hex: 0x4A3A5A).opacity(0.18), radius: 16, y: 10)
    }
}

/// The frosted name card; the name updates as you type.
private struct NameScene: View {
    let name: String
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        let first = name.trimmingCharacters(in: .whitespaces)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(nsImage: omiIcon).resizable().frame(width: 22, height: 22)
                Text("Omi").font(.system(size: 12, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
            }
            .padding(.bottom, 18)
            VStack(alignment: .leading, spacing: 11) {
                ForEach(0..<5, id: \.self) { i in
                    Capsule().fill(.white.opacity(0.5)).frame(width: [176, 160, 172, 150, 96][i], height: 2.5)
                }
            }
            Spacer()
            Rectangle().fill(.white.opacity(0.35)).frame(height: 1).padding(.bottom, 14)
            Text(first.isEmpty ? "Your name" : first)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white.opacity(first.isEmpty ? 0.55 : 1))
                .lineLimit(1).minimumScaleFactor(0.6)
                .contentTransition(.interpolate)
                .animation(.easeOut(duration: 0.15), value: first)
        }
        .padding(22)
        .frame(width: 228, height: 286)
        .skyGlass(shape, tint: Color(hex: 0x6E5E8E).opacity(0.22), clear: true)
        .shadow(color: Color(hex: 0x4A3A5A).opacity(0.2), radius: 18, y: 12)
    }
}

/// Frosted speech bubbles bobbing gently; the bubble of a voice being previewed pulses.
private struct LanguageScene: View {
    @Bindable var model: OnboardingModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Bubble { let text: String; let hindi: Bool; let x: CGFloat; let y: CGFloat; let warm: Bool; let key: String? }
    private let bubbles: [Bubble] = [
        .init(text: "Hello! \u{1F44B}", hindi: false, x: 12, y: -122, warm: true, key: "en"),
        .init(text: "नमस्ते \u{1F64F}", hindi: true, x: -96, y: -54, warm: false, key: "hi"),
        .init(text: "Good morning", hindi: false, x: 92, y: -40, warm: false, key: nil),
        .init(text: "Kya scene hai?", hindi: true, x: -50, y: 30, warm: true, key: nil),
        .init(text: "What's next?", hindi: false, x: 104, y: 52, warm: false, key: nil),
        .init(text: "क्या हाल है?", hindi: true, x: -82, y: 116, warm: false, key: nil),
        .init(text: "Play my mix", hindi: false, x: 70, y: 128, warm: true, key: nil),
    ]

    var body: some View {
        let previewingHindi = model.previewing.map { id in model.hindiVoices.contains { $0.id == id } }
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { ctx in
            let t = reduceMotion ? 0 : ctx.date.timeIntervalSinceReferenceDate
            ZStack {
                ForEach(Array(bubbles.enumerated()), id: \.offset) { i, b in
                    let active = !b.hindi || model.speaksHindi
                    let pulsing = b.key != nil && previewingHindi == (b.key == "hi")
                    BubbleView(text: b.text, warm: b.warm, pulse: pulsing ? abs(sin(t * 5.5)) : 0)
                        .scaleEffect(pulsing ? 1.08 : 1)
                        .opacity(active ? 1 : 0.38)
                        .blur(radius: active ? 0 : 1.2)
                        .offset(x: b.x + 3 * sin(t * 0.5 + Double(i)), y: b.y + 6 * sin(t * 0.8 + Double(i) * 1.3))
                        .animation(.spring(response: 0.4, dampingFraction: 0.7), value: pulsing)
                        .animation(.easeInOut(duration: 0.4), value: active)
                }
            }
        }
    }
}

private struct BubbleView: View {
    let text: String
    let warm: Bool
    var pulse: Double = 0
    var body: some View {
        Text(text)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(warm ? .white : SetupInk.text)
            .padding(.horizontal, 15).padding(.top, 9).padding(.bottom, 15)
            .background { if warm { BubbleShape().fill(SetupInk.accentFill) } }
            .overlay { if warm { BubbleShape().stroke(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0)], startPoint: .top, endPoint: .bottom), lineWidth: 1) } }
            .modifier(BubbleGlass(on: !warm))
            .shadow(color: (warm ? SetupInk.accent : Color(hex: 0x4A3A5A)).opacity(0.18 + 0.3 * pulse), radius: 8 + 10 * pulse, y: 5)
            .fixedSize()
    }
}

private struct BubbleGlass: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        if on { content.skyGlass(BubbleShape(), tint: .white.opacity(0.5)) } else { content }
    }
}

/// Rounded bubble with a small tail at the bottom left.
struct BubbleShape: Shape {
    func path(in rect: CGRect) -> Path {
        let tail: CGFloat = 6
        let body = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height - tail)
        var p = Path(roundedRect: body, cornerRadius: min(16, body.height / 2), style: .continuous)
        p.move(to: CGPoint(x: body.minX + 16, y: body.maxY - 1))
        p.addLine(to: CGPoint(x: body.minX + 18, y: rect.maxY))
        p.addLine(to: CGPoint(x: body.minX + 28, y: body.maxY - 1))
        p.closeSubpath()
        return p
    }
}

/// Where to click: a mini System Settings window (or the microphone alert) with an animated cursor.
private struct PermissionScene: View {
    @Bindable var model: OnboardingModel
    var body: some View {
        VStack(spacing: 18) {
            Group {
                if !model.micAllowed {
                    MicAlert()
                } else if !model.accessibilityAllowed {
                    MiniSettings(pane: "Accessibility", allOn: false)
                } else if !model.inputMonitoringAllowed {
                    MiniSettings(pane: "Input Monitoring", allOn: false)
                } else if !model.screenAllowed {
                    MiniSettings(pane: "Screen & System Audio Recording", allOn: false)
                } else {
                    MiniSettings(pane: "Privacy & Security", allOn: true)
                }
            }
            .transition(.opacity.combined(with: .scale(scale: 0.96)))
            HStack(spacing: 8) {
                AppIcon("com.apple.systempreferences", size: 20, fallback: ("gearshape.fill", OmiColor.gray))
                Text(caption).font(.system(size: 13, weight: .medium)).foregroundStyle(SetupInk.text)
                    .contentTransition(.opacity)
            }
            .padding(.leading, 8).padding(.trailing, 14).frame(height: 34)
            .skyGlass(Capsule(), tint: .white.opacity(0.4))
        }
        .animation(.spring(response: 0.5, dampingFraction: 0.85), value: stage)
    }

    private var stage: Int {
        [model.micAllowed, model.accessibilityAllowed, model.inputMonitoringAllowed, model.screenAllowed].firstIndex(of: false) ?? 4
    }

    private var caption: String {
        switch stage {
        case 0: "Click Allow when macOS asks"
        case 1: "Turn on Omi in Accessibility"
        case 2: "Turn on Omi in Input Monitoring"
        case 3: "Optional: turn on Screen Recording"
        default: "All set. Thank you!"
        }
    }
}

/// A 4.5 s loop: the cursor glides to the target, clicks, and the control turns on.
private struct ClickLoop<Content: View>: View {
    @ViewBuilder var content: (_ progress: Double, _ clicked: Bool) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion)) { ctx in
            let c = reduceMotion ? 3.0 : ctx.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 4.5)
            let move = min(1, max(0, (c - 0.3) / 1.4))
            let eased = move < 0.5 ? 2 * move * move : 1 - pow(-2 * move + 2, 2) / 2
            content(eased, c > 1.9 && c < 4.2)
        }
    }
}

private struct Cursor: View {
    var pressed = false
    var body: some View {
        CursorShape().fill(.black).overlay(CursorShape().stroke(.white, lineWidth: 1.4))
            .frame(width: 15, height: 22)
            .scaleEffect(pressed ? 0.85 : 1, anchor: .topLeading)
            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
    }
}

private struct CursorShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: r.minX, y: r.minY))
        p.addLine(to: CGPoint(x: r.minX, y: r.maxY * 0.78))
        p.addLine(to: CGPoint(x: r.width * 0.30, y: r.maxY * 0.60))
        p.addLine(to: CGPoint(x: r.width * 0.52, y: r.maxY))
        p.addLine(to: CGPoint(x: r.width * 0.68, y: r.maxY * 0.93))
        p.addLine(to: CGPoint(x: r.width * 0.46, y: r.maxY * 0.55))
        p.addLine(to: CGPoint(x: r.maxX, y: r.maxY * 0.55))
        p.closeSubpath()
        return p
    }
}

private struct MiniToggle: View {
    let on: Bool
    var body: some View {
        Capsule().fill(on ? Color(hex: 0x0A84FF) : Color.black.opacity(0.12))
            .frame(width: 26, height: 15)
            .overlay(alignment: on ? .trailing : .leading) {
                Circle().fill(.white).padding(1.5).shadow(color: .black.opacity(0.15), radius: 1, y: 0.5)
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: on)
    }
}

private struct MiniSettings: View {
    let pane: String
    let allOn: Bool
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        ClickLoop { p, clicked in
            HStack(spacing: 0) {
                // Sidebar
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 4) {
                        Circle().fill(Color(hex: 0xFF5F57)); Circle().fill(Color(hex: 0xFEBC2E)); Circle().fill(Color(hex: 0x28C840))
                    }
                    .frame(width: 32, height: 7).padding(.bottom, 6)
                    ForEach(0..<6, id: \.self) { i in
                        HStack(spacing: 5) {
                            RoundedRectangle(cornerRadius: 2.5).fill([Color(hex: 0xFF453A), Color(hex: 0x30D158), Color(hex: 0x0A84FF),
                                                                      Color(hex: 0x0A84FF), Color(hex: 0x8E8E93), Color(hex: 0xBF5AF2)][i].opacity(0.55))
                                .frame(width: 10, height: 10)
                            if i == 3 {
                                Text("Privacy & Security").font(.system(size: 7.5, weight: .medium)).foregroundStyle(.white).lineLimit(1)
                            } else {
                                Capsule().fill(Color.black.opacity(0.12)).frame(width: [40, 34, 46, 0, 38, 30][i], height: 4)
                            }
                        }
                        .padding(.horizontal, 5).frame(height: 17)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(i == 3 ? Color(hex: 0x0A84FF) : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    Spacer()
                }
                .padding(10)
                .frame(width: 112)
                .frame(maxHeight: .infinity)
                .background(Color.white.opacity(0.25))
                // Pane
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left").font(.system(size: 8, weight: .semibold)).foregroundStyle(SetupInk.secondary)
                        Text(pane).font(.system(size: 10, weight: .semibold)).foregroundStyle(SetupInk.text).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    VStack(spacing: 0) {
                        ForEach(0..<2, id: \.self) { i in
                            HStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 3).fill(Color.black.opacity(0.08)).frame(width: 14, height: 14)
                                Capsule().fill(Color.black.opacity(0.1)).frame(width: [52, 64][i], height: 4)
                                Spacer()
                                MiniToggle(on: allOn)
                            }
                            .frame(height: 26)
                            Rectangle().fill(Color.black.opacity(0.06)).frame(height: 0.5)
                        }
                        HStack(spacing: 6) {
                            Image(nsImage: omiIcon).resizable().frame(width: 15, height: 15)
                            Text("Omi").font(.system(size: 9.5, weight: .medium)).foregroundStyle(SetupInk.text)
                            Spacer()
                            MiniToggle(on: allOn || clicked)
                        }
                        .frame(height: 28)
                        .background(allOn ? .clear : SetupInk.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
                    }
                    .padding(.horizontal, 8)
                    .background(Color.white.opacity(0.7), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Spacer()
                }
                .padding(12)
            }
            .frame(width: 318, height: 200)
            .clipShape(shape)
            .skyGlass(shape, tint: .white.opacity(0.55))
            .overlay(alignment: .topLeading) {
                if !allOn {
                    // From the bottom left to the Omi toggle.
                    Cursor(pressed: clicked && p >= 1 && false)
                        .offset(x: 120 + (282 - 120) * p, y: 196 - (196 - 127) * p)
                }
            }
            .shadow(color: Color(hex: 0x4A3A5A).opacity(0.2), radius: 18, y: 10)
        }
    }
}

private struct MicAlert: View {
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        ClickLoop { p, clicked in
            VStack(spacing: 10) {
                Image(nsImage: omiIcon).resizable().frame(width: 48, height: 48)
                Text("\u{201C}Omi\u{201D} would like to access the microphone.")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(SetupInk.text)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                Text("So Omi can hear you when you call it.")
                    .font(.system(size: 10)).foregroundStyle(SetupInk.secondary).multilineTextAlignment(.center)
                VStack(spacing: 6) {
                    Text("Allow").font(.system(size: 11, weight: .medium)).foregroundStyle(.white)
                        .frame(maxWidth: .infinity).frame(height: 24)
                        .background(Color(hex: clicked ? 0x0062D6 : 0x0A84FF), in: Capsule())
                    Text("Don\u{2019}t Allow").font(.system(size: 11, weight: .medium)).foregroundStyle(SetupInk.text)
                        .frame(maxWidth: .infinity).frame(height: 24)
                        .background(Color.black.opacity(0.07), in: Capsule())
                }
                .padding(.top, 4)
            }
            .padding(16)
            .frame(width: 226)
            .skyGlass(shape, tint: .white.opacity(0.6))
            .overlay(alignment: .topLeading) {
                Cursor().offset(x: 40 + (128 - 40) * p, y: 250 - (250 - 176) * p)
            }
            .shadow(color: Color(hex: 0x4A3A5A).opacity(0.2), radius: 18, y: 10)
        }
    }
}

/// The phrase to say in a frosted card and the island pill hearing you.
private struct TeachScene: View {
    @Bindable var model: OnboardingModel
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        let i = model.enrolled.firstIndex(of: false)
        VStack(spacing: 22) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 5) {
                    ForEach(0..<3, id: \.self) { k in
                        Capsule().fill(model.enrolled[k] ? Color.white : Color.white.opacity(0.35))
                            .frame(width: k == i ? 22 : 8, height: 6)
                    }
                }
                Text(i.map { "\u{201C}\(OnboardingModel.enrollPhrases[$0])\u{201D}" } ?? "Omi knows your voice.")
                    .font(.system(size: 21, weight: .semibold)).foregroundStyle(.white)
                    .lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
            }
            .padding(22)
            .frame(width: 270, alignment: .leading)
            .skyGlass(shape, tint: Color(hex: 0x6E5E8E).opacity(0.22), clear: true)
            .shadow(color: Color(hex: 0x4A3A5A).opacity(0.18), radius: 16, y: 10)
            Group {
                if model.recordingIndex != nil {
                    IslandPill(text: "Listening", level: model.level) { Image(nsImage: omiIcon).resizable().frame(width: 26, height: 26) }
                } else {
                    IslandPill(text: i == nil ? "Only you can wake me" : "Tap Record, then say it", level: 0, live: false) {
                        Image(nsImage: omiIcon).resizable().frame(width: 26, height: 26)
                    }
                }
            }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: model.enrolled)
    }
}

/// Two big glass keycaps that light up warm while held.
private struct KeysScene: View {
    let option: Bool, control: Bool, felt: Bool
    var body: some View {
        VStack(spacing: 26) {
            HStack(spacing: 18) {
                BigKey(symbol: "\u{2303}", label: "control", down: control)
                BigKey(symbol: "\u{2325}", label: "option", down: option)
            }
            Text(option ? "Talking to Omi" : control ? "Dictating" : felt ? "Omi felt that" : "Press a key")
                .font(.system(size: 14, weight: .medium)).foregroundStyle(SetupInk.text)
                .contentTransition(.opacity)
                .padding(.horizontal, 16).frame(height: 34)
                .skyGlass(Capsule(), tint: .white.opacity(0.42))
                .animation(.easeOut(duration: 0.15), value: option)
                .animation(.easeOut(duration: 0.15), value: control)
        }
    }
}

private struct BigKey: View {
    let symbol: String, label: String
    let down: Bool
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        VStack(alignment: .leading) {
            Text(symbol).font(.system(size: 30, weight: .regular))
            Spacer()
            Text(label).font(.system(size: 15, weight: .medium))
        }
        .foregroundStyle(down ? Color.white : SetupInk.text)
        .padding(18)
        .frame(width: 132, height: 132, alignment: .leading)
        .skyGlass(shape, tint: down ? SetupInk.accent.opacity(0.85) : .white.opacity(0.45))
        .shadow(color: down ? SetupInk.accent.opacity(0.55) : Color(hex: 0x4A3A5A).opacity(0.18), radius: down ? 22 : 12, y: down ? 4 : 8)
        .scaleEffect(down ? 0.94 : 1)
        .offset(y: down ? 3 : 0)
        .animation(.spring(response: 0.22, dampingFraction: 0.6), value: down)
    }
}

/// Real Chrome profiles (pictures and names) in a frosted card under the Chrome icon.
private struct ChromeScene: View {
    @Bindable var chrome: ChromeSetupModel
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        VStack(spacing: 18) {
            AppIcon("com.google.Chrome", size: 76, fallback: ("globe", OmiColor.blue))
                .shadow(color: .black.opacity(0.2), radius: 12, y: 8)
            if !chrome.profiles.isEmpty {
                VStack(spacing: 10) {
                    ForEach(chrome.profiles.prefix(3)) { p in
                        HStack(spacing: 10) {
                            ChromeAvatar(profile: p, size: 30)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                                Text(p.email.isEmpty ? "Not signed in" : p.email).font(.system(size: 11)).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            Circle().fill(p.connected ? Color(hex: 0x30D158) : Color.white.opacity(0.35)).frame(width: 8, height: 8)
                        }
                    }
                }
                .padding(16)
                .frame(width: 250)
                .skyGlass(shape, tint: Color(hex: 0x6E5E8E).opacity(0.22), clear: true)
                .shadow(color: Color(hex: 0x4A3A5A).opacity(0.18), radius: 16, y: 10)
                .animation(.spring(response: 0.35, dampingFraction: 0.8), value: chrome.profiles)
            }
        }
    }
}

/// The menu bar with Omi's icon, and the island hanging under it saying hello.
private struct DoneScene: View {
    var body: some View {
        let bar = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "apple.logo").font(.system(size: 11))
                Capsule().fill(.white.opacity(0.6)).frame(width: 26, height: 4)
                Capsule().fill(.white.opacity(0.45)).frame(width: 20, height: 4)
                Spacer()
                Image(systemName: "wifi").font(.system(size: 10, weight: .semibold))
                Image(nsImage: omiIcon).resizable().frame(width: 16, height: 16)
                    .padding(3).background(.white.opacity(0.3), in: RoundedRectangle(cornerRadius: 5))
                Text("9:41").font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12).frame(width: 300, height: 30)
            .skyGlass(bar, tint: Color.black.opacity(0.12))
            .environment(\.colorScheme, .dark)
            SpeechLevel { level in
                IslandPill(text: "Hey, I'm Omi", level: level) { Image(nsImage: omiIcon).resizable().frame(width: 26, height: 26) }
            }
            .padding(.leading, 120)
        }
        .offset(y: -28)
    }
}
