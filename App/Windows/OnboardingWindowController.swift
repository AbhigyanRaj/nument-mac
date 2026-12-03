import AppKit
import OmiASR
import AVFoundation
import OmiFoundation
import OmiInput
import OmiTTS
import OmiUI
import SwiftUI

/// Shows onboarding on first run and polls permission state while it is visible (Step 3.8 / 29.1).
/// Owns the setup sound (music + Omi's spoken guide), the mic meter and the keycap monitor for the steps that need them.
@MainActor
final class OnboardingWindowController {
    let model = OnboardingModel()
    private var window: SetupWindow?
    private var poll: Timer?
    private let meter = MicMeter()
    private let sound = OnboardingSound()
    private var keyMonitors: [Any] = []
    private var fakeLevel: Timer?
    private var occlusion: NSObjectProtocol?
    private var lineWork: DispatchWorkItem?
    var onFinished: (String) -> Void = { _ in }
    /// The owner left the name step with a name typed (saved right away, not only at Done).
    var onNameKnown: (String) -> Void = { _ in }
    /// The assistant's name chosen on the name step.
    var onAssistantNameKnown: (String) -> Void = { _ in }
    /// The app's speech engine, so the guide speaks in Omi's own voice without loading a second copy.
    var speechEngine: () -> (any SpeechEngine)? = { nil } {
        didSet { sound.speechEngine = speechEngine }
    }

    static var isComplete: Bool {
        OmiIdentifiers.defaults.bool(forKey: "onboarding.completed")
    }
    /// Where an unfinished setup left off (resumed on the next launch), and the name typed so far.
    private static let stepKey = "onboarding.step"
    private static let nameKey = "onboarding.name"
    private var autoAdvance: DispatchWorkItem?
    /// Permissions already reported (each once per launch).
    private var permissionsSeen: Set<String> = []
    private var fakeKeys: Timer?

    init() {
        ChromeSetup.wire(model.chrome)
        model.requestMic = { [weak self] in
            // Asked before and refused: macOS won't ask again, so open the Microphone pane instead.
            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                // Async API: the old completion-handler form runs on a TCC queue and would trap in a main-actor closure.
                Task { @MainActor [weak self] in
                    _ = await AVCaptureDevice.requestAccess(for: .audio)
                    self?.refresh()
                    _ = await AppleLiveTranscriber.ensureModel()   // speech model downloads while setup continues
                }
            } else {
                Self.openPane("Privacy_Microphone")
            }
        }
        model.requestInputMonitoring = {
            if !GestureTap.requestPermission() { Self.openPane("Privacy_ListenEvent") }
        }
        model.openAccessibility = {
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            Self.openPane("Privacy_Accessibility")
        }
        model.requestScreen = {
            if !ComputerSetup.requestScreenRecording() { Self.openPane("Privacy_ScreenCapture") }
        }
        model.quit = { NSApp.terminate(nil) }
        model.finish = { [weak self] name in
            OmiIdentifiers.defaults.set(true, forKey: "onboarding.completed")
            OmiIdentifiers.defaults.removeObject(forKey: Self.stepKey)
            OmiIdentifiers.defaults.removeObject(forKey: Self.nameKey)
            self?.close()
            self?.onFinished(name)
        }
        model.hindiVoices = [
            .init(id: "supertonic:F1", name: "F1", detail: "Warm, female"),
            .init(id: "supertonic:M1", name: "M1", detail: "Calm, male"),
        ]
        model.previewVoice = { [weak self] id in self?.preview(id) }
        model.soundOn = !sound.muted
        model.setSound = { [weak self] on in
            guard let self else { return }
            self.sound.muted = !on
            if on { self.speakLine(after: 0.2) }
        }
        sound.onSpeaking = { [weak self] speaking, preview in
            guard let m = self?.model else { return }
            m.guideSpeaking = speaking && preview == nil
            m.previewing = speaking ? preview : nil
        }
        // Resume an unfinished setup where it was left.
        if !Self.isComplete, let step = OnboardingModel.Step(rawValue: OmiIdentifiers.defaults.integer(forKey: Self.stepKey)) {
            model.step = step
            model.name = OmiIdentifiers.defaults.string(forKey: Self.nameKey) ?? ""
        }
        model.onStep = { [weak self] step in self?.stepChanged(step) }
        observeRecording()
        observePermissions()
    }

    func show() {
        defer { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.window?.invalidateShadow() } }
        let firstShow = window?.isVisible != true
        if window == nil {
            let size = OnboardingView.size
            let w = SetupWindow(contentRect: NSRect(origin: .zero, size: size),
                                styleMask: [.borderless, .fullSizeContentView], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.isMovableByWindowBackground = true
            w.backgroundColor = .clear
            w.isOpaque = false
            w.hasShadow = true
            w.appearance = NSAppearance(named: .aqua)   // setup is always light
            let host = NSHostingView(rootView: OnboardingView(model: model, passive: demo))
            host.sizingOptions = []
            host.frame = NSRect(origin: .zero, size: size)
            w.contentView = host
            w.center()
            window = w
            model.close = { [weak self] in self?.close() }
            w.onClose = { [weak self] in self?.windowClosed() }
            w.onEscape = { [weak self] in self?.model.escape() }
            // Acting before Omi finishes its line (a click, a key) quiets the line.
            w.onUserAction = { [weak self] in self?.sound.stopGuide() }
            occlusion = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let w = self.window else { return }
                    self.sound.setVisible(w.occlusionState.contains(.visible) && w.isVisible)
                }
            }
        }
        refresh()
        if !demo, poll == nil { poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        } }
        if demo {
            // Demo / check runs never take focus from whatever the owner is doing.
            window?.orderFrontRegardless()
        } else {
            NSApp.activate()
            window?.makeKeyAndOrderFront(nil)
        }
        if firstShow {
            sound.start()
            sound.prewarm(voice: narratorVoice)
            stepChanged(model.step, delay: 1.4)
        }
    }

    /// OMI_DEMO_STATE=tour-onboarding: the real flow with faked permission results, advancing on click. Loops.
    private(set) var demo = false
    func startDemo() {
        demo = true
        let m = model
        m.step = .signIn
        m.name = ""
        m.signIn = .idle
        m.startSignIn = {
            m.signIn = .waiting
            later(2.0) { m.signIn = .signedIn(email: "tester@nument.in") }
        }
        m.cancelSignIn = { m.signIn = .idle }
        // The paste fallback: "bad" (or anything with a space) is refused like an expired code; anything else signs in.
        m.copySignInLink = {}
        m.submitSignInCode = { code in
            m.signInCodeBusy = true
            later(1.0) {
                m.signInCodeBusy = false
                if code.lowercased() == "bad" || code.contains(" ") {
                    m.signInCodeError = "That code didn\u{2019}t work. Get a new one by signing in again."
                } else {
                    m.signIn = .signedIn(email: "tester@nument.in")
                }
            }
        }
        // OMI_DEMO_SIGNIN=waiting: hold the Sign-in step on "waiting for the browser" (for screenshots of the fallback).
        if ProcessInfo.processInfo.environment["OMI_DEMO_SIGNIN"] == "waiting" {
            m.signIn = .waiting
            m.startSignIn = { m.signIn = .idle; m.signIn = .waiting }
            if let code = ProcessInfo.processInfo.environment["OMI_DEMO_SIGNIN_CODE"] { m.signInCode = code }
            if let error = ProcessInfo.processInfo.environment["OMI_DEMO_SIGNIN_ERROR"] { m.signInCodeError = error }
        }
        func later(_ s: Double, _ f: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { f() } }
        }
        m.requestMic = { later(0.8) { m.micAllowed = true } }
        m.requestInputMonitoring = { later(1.0) { m.inputMonitoringAllowed = true } }
        m.openAccessibility = { later(1.0) { m.accessibilityAllowed = true } }
        m.requestScreen = { later(1.0) { m.screenAllowed = true } }
        m.voices = [
            .init(id: "phonon:Juniper", name: "Juniper", detail: "Warm, natural"),
            .init(id: "phonon:Harper", name: "Harper", detail: "Bright, friendly"),
            .init(id: "phonon:Miles", name: "Miles", detail: "Calm, lower"),
        ]
        m.chosenVoice = "phonon:Juniper"
        m.enrollAvailable = true
        m.recordPhrase = { i in
            m.recordingIndex = i
            later(1.8) { m.enrolled[i] = true; m.recordingIndex = nil }
        }
        m.chrome.chromeInstalled = true
        let real = ChromeSetup.profileRows()
        m.chrome.profiles = real.isEmpty ? [
            ChromeProfileRow(id: "Default", name: "Personal", email: "me@gmail.com", connected: false),
            ChromeProfileRow(id: "Profile 1", name: "Work", email: "me@company.com", connected: false),
        ] : real.map { ChromeProfileRow(id: $0.id, name: $0.name, email: $0.email, connected: false) }
        m.chrome.onSetUp = { id in
            later(1.6) {
                if let i = m.chrome.profiles.firstIndex(where: { $0.id == id }) { m.chrome.profiles[i].connected = true }
                m.chrome.settingUp = nil
            }
        }
        m.chrome.onCopyPath = {}
        fakeLevel = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard m.micAllowed || m.recordingIndex != nil else { m.level = 0; return }
                let t = Date().timeIntervalSinceReferenceDate
                m.level = min(1, 0.15 + 0.7 * abs(sin(t * 3.1)) * abs(sin(t * 1.7 + 1)) + Double.random(in: 0...0.1))
            }
        }
        // The keys step presses Option, then Control, so the keycaps can be seen working (no key monitor in demos).
        fakeKeys = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard m.step == .keys else { m.optionDown = false; m.controlDown = false; return }
                let c = Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3.2)
                m.optionDown = c > 0.6 && c < 1.0
                m.controlDown = c > 1.9 && c < 2.3
            }
        }
        m.finish = { _ in
            // Loop back to the start with everything un-granted.
            m.micAllowed = false; m.inputMonitoringAllowed = false; m.accessibilityAllowed = false; m.screenAllowed = false
            m.enrolled = [false, false, false]; m.name = ""; m.triedIt = false
            m.optionFelt = false; m.controlFelt = false
            m.sendErrorReports = false; m.speaksHindi = false; m.chosenVoice = "phonon:Juniper"
            m.signIn = .idle; m.consentAgreed = false; m.assistantName = "Omi"
            for i in m.chrome.profiles.indices { m.chrome.profiles[i].connected = false }
            m.step = .signIn
        }
        show()
        if ProcessInfo.processInfo.environment["OMI_DEMO_AUTOPLAY"] == "1" { autoplay() }
    }

    /// OMI_DEMO_AUTOPLAY=1 (with tour-onboarding): walks the whole flow by itself, as if someone were clicking.
    private func autoplay() {
        let m = model
        var at = 0.0
        func step(_ s: Double, _ f: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + at) { MainActor.assumeIsolated { f() } }
            at += s
        }
        step(2.0) {}
        step(3.0) { m.startSignIn() }                                     // → signed in after 2 s
        step(1.4) { m.next() }                                            // → consent
        step(2.4) { m.consentAgreed = true; m.next() }                    // → name
        for (i, _) in "Abhigyan".enumerated() {
            step(0.12) { m.name = String("Abhigyan".prefix(i + 1)) }
        }
        step(1.2) {}
        step(2.2) { m.next() }                                            // → voice
        step(2.4) { m.chosenVoice = "phonon:Harper" }
        step(1.4) { m.speaksHindi = true; m.chosenHindiVoice = m.hindiVoices.first?.id ?? "" }
        step(2.0) { m.next() }                                            // → permissions
        step(1.6) { m.requestMic() }
        step(1.6) { m.openAccessibility() }
        step(3.0) { m.requestInputMonitoring() }                          // auto-advances to teach
        for i in 0..<3 { step(2.4) { m.recordPhrase(i) } }
        step(4.0) { m.next() }                                            // → keys
        step(1.4) { m.next() }                                            // → chrome
        step(2.6) { if let p = m.chrome.profiles.first { m.chrome.setUp(p.id) } }
        step(1.6) { m.next() }                                            // → done
        step(1.6) { m.sendErrorReports = true }
        step(3.0) { m.finish(m.name) }                                    // loops
        step(0) { [weak self] in self?.autoplay() }
    }

    func close() {
        window?.close()
    }

    /// The window went away (Done, Esc, ⌘W): stop sound, meters and monitors.
    private func windowClosed() {
        poll?.invalidate()
        poll = nil
        meter.stop()
        fakeLevel?.invalidate()
        fakeLevel = nil
        fakeKeys?.invalidate()
        fakeKeys = nil
        autoAdvance?.cancel()
        lineWork?.cancel()
        removeKeyMonitors()
        sound.stop()
    }

    func markTried() { model.triedIt = true }

    // MARK: steps, narration

    private var narratorVoice: String { model.chosenVoice.isEmpty ? "phonon:Juniper" : model.chosenVoice }

    private func stepChanged(_ step: OnboardingModel.Step, delay: Double = 0.55) {
        if !demo {
            OmiIdentifiers.defaults.set(step.rawValue, forKey: Self.stepKey)
            OmiIdentifiers.defaults.set(model.name, forKey: Self.nameKey)
            // Past the name step: the names count now, even if setup is closed before Done.
            let name = model.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if step.rawValue > OnboardingModel.Step.name.rawValue {
                if !name.isEmpty { onNameKnown(name) }
                onAssistantNameKnown(model.assistant)
            }
            Telemetry.record("onboarding_step", ["step": .string(String(describing: step)), "index": .int(step.rawValue)])
        }
        autoAdvance?.cancel()
        if step == .keys, !demo { installKeyMonitors() } else { removeKeyMonitors() }
        updateMeter()
        if step == .chrome, !demo { ChromeSetup.refresh(model.chrome) }
        sound.stopSpeaking()
        speakLine(after: delay)
    }

    /// Omi says the step's line once the page has settled (skipped if the owner moved on).
    private func speakLine(after delay: Double) {
        lineWork?.cancel()
        let step = model.step
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.model.step == step, self.window?.isVisible == true else { return }
                self.sound.speak(self.model.line(for: step), voice: self.narratorVoice)
            }
        }
        lineWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func preview(_ id: String) {
        let hindi = model.hindiVoices.contains { $0.id == id }
        let name = model.firstName
        let a = model.assistant
        let line = hindi ? VoiceCatalog.hindiPreviewLine
            : (name.isEmpty ? "Hi, it's \(a). This is how I'll sound." : "Hi \(name), it's \(a). This is how I'll sound.")
        lineWork?.cancel()
        sound.speak(line, voice: id, preview: id)
    }

    /// Recording a phrase: silence the music and the guide so they don't end up in the voice print.
    private func observeRecording() {
        withObservationTracking { _ = model.recordingIndex } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.sound.setRecording(self.model.recordingIndex != nil)
                self.updateMeter()
                self.observeRecording()
            }
        }
    }

    /// Permissions: once the last required one is granted while the step is showing, move on after 0.6 s.
    private func observePermissions() {
        let before = model.requiredPermissionsGranted
        withObservationTracking { _ = model.requiredPermissionsGranted } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if !before, self.model.requiredPermissionsGranted, self.model.step == .permissions { self.scheduleAutoAdvance() }
                self.observePermissions()
            }
        }
    }

    private func scheduleAutoAdvance() {
        autoAdvance?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.model.step == .permissions, self.model.requiredPermissionsGranted else { return }
                self.model.next()
            }
        }
        autoAdvance = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
    }

    /// The mic level drives the permissions and teach scenes (real mic only, once allowed, while visible).
    private func updateMeter() {
        guard !demo else { return }
        let wants = (model.step == .permissions || model.step == .teach) && model.micAllowed && window?.isVisible == true
        if wants { meter.start { [weak self] level in self?.model.level = level } } else { meter.stop() }
    }

    /// The keycaps light up while Option / Control are held (only while the keys step is showing).
    private func installKeyMonitors() {
        guard keyMonitors.isEmpty else { return }
        let update: (NSEvent) -> Void = { [weak self] e in
            let f = e.modifierFlags.intersection(.deviceIndependentFlagsMask)
            MainActor.assumeIsolated {
                self?.model.optionDown = f.contains(.option)
                self?.model.controlDown = f.contains(.control)
            }
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { update($0); return $0 }) { keyMonitors.append(local) }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: update) { keyMonitors.append(global) }
    }

    private func removeKeyMonitors() {
        keyMonitors.forEach { NSEvent.removeMonitor($0) }
        keyMonitors = []
        model.optionDown = false
        model.controlDown = false
    }

    private func refresh() {
        guard !demo else { return }
        let before = [model.micAllowed, model.inputMonitoringAllowed, model.accessibilityAllowed, model.screenAllowed]
        model.micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        model.inputMonitoringAllowed = GestureTap.hasPermission
        model.accessibilityAllowed = AXIsProcessTrusted()
        model.screenAllowed = ComputerSetup.screenRecordingGranted
        let after = [model.micAllowed, model.inputMonitoringAllowed, model.accessibilityAllowed, model.screenAllowed]
        for (i, name) in ["microphone", "input_monitoring", "accessibility", "screen_recording"].enumerated() where after[i] && !before[i] {
            if permissionsSeen.insert(name).inserted { Telemetry.record("permission_granted", ["permission": .string(name)]) }
        }
        updateMeter()
        if model.step == .chrome { ChromeSetup.refresh(model.chrome) }
        // The default voice downloads on first launch; the voice picker waits for it instead of previewing Apple's voice.
        let preparing = !ModelProvisioner.phononReady
        if model.voicesPreparing != preparing {
            model.voicesPreparing = preparing
            if !preparing { sound.prewarm(voice: narratorVoice) }
        }
    }

    static func openPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Borderless setup window. Esc goes back a step (closes on the first), ⌘W closes.
final class SetupWindow: NSWindow {
    var onClose: () -> Void = {}
    var onEscape: () -> Void = {}
    var onUserAction: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) { onEscape() }
    override func keyDown(with event: NSEvent) {
        // Nothing focused handled Esc (the first step has no Back button): treat it as cancel.
        if event.keyCode == 53 { onEscape() } else { super.keyDown(with: event) }
    }
    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown, .rightMouseDown, .keyDown: onUserAction()
        default: break
        }
        super.sendEvent(event)
    }
    override func close() {
        super.close()
        onClose()
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.charactersIgnoringModifiers == "w" {
            close()
            return true
        }
        // A menu-bar app has no Edit menu to route ⌘X/C/V/A/Z, so the text fields (the name, a pasted sign-in code)
        // get them from here.
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, let key = event.charactersIgnoringModifiers {
            let action: Selector? = switch key {
            case "x": #selector(NSText.cut(_:))
            case "c": #selector(NSText.copy(_:))
            case "v": #selector(NSText.paste(_:))
            case "a": #selector(NSText.selectAll(_:))
            case "z": Selector(("undo:"))
            default: nil
            }
            if let action, NSApp.sendAction(action, to: nil, from: self) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Microphone level for the setup hero pill (RMS of the default input, smoothed). Runs only while visible.
final class MicMeter: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var running = false
    private var smoothed = 0.0

    @MainActor func start(_ onLevel: @escaping @MainActor (Double) -> Void) {
        guard !running else { return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { return }
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: makeTap(onLevel))
        do { try engine.start(); running = true } catch { input.removeTap(onBus: 0) }
    }

    /// The tap runs on the realtime audio thread: it must not be main-actor isolated (Swift 6 traps on that).
    /// It only computes the level and hops to the main actor to show it.
    private nonisolated func makeTap(_ onLevel: @escaping @MainActor (Double) -> Void) -> AVAudioNodeTapBlock {
        { [weak self] buffer, _ in
            guard let self, let data = buffer.floatChannelData?[0] else { return }
            let n = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0..<n { sum += data[i] * data[i] }
            let rms = Double(sqrt(sum / Float(max(n, 1))))
            let level = min(1, max(0, (20 * log10(max(rms, 1e-6)) + 55) / 40))   // -55 dB…-15 dB → 0…1
            self.smoothed = self.smoothed * 0.6 + level * 0.4
            let v = self.smoothed
            DispatchQueue.main.async { MainActor.assumeIsolated { onLevel(v) } }
        }
    }

    func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
    }
}
