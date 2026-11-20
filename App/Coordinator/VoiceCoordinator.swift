import AppKit
import OmiAgent
import OmiASR
import OmiAudio
import OmiFoundation
import OmiInput
import OmiTTS
import OmiVAD
import OmiUI
import OmiWake

/// The voice loop (implementation.md Steps 6–8, 13, 23):
/// Option / "Hey Omi" → listen (live words) → end of speech → agent → panel.  Control → dictate → insert.
@MainActor
final class VoiceCoordinator {
    enum Mode: Equatable { case idle, listening, thinking, dictating }

    private(set) var mode: Mode = .idle
    private let panel: PanelController
    private let capsule: CapsuleController
    private let engine = AudioEngine()
    private lazy var processor = AudioProcessingActor(ring: engine.ring)
    private let live = AppleLiveTranscriber()
    private let wakeListener = AppleLiveTranscriber()
    private let spotter = PhraseSpotter()
    private let inserter = TextInserter()
    private let confirmations = PanelConfirmations()
    private var runtime: AgentRuntime?
    private var feedTask: Task<Void, Never>?
    private var levelTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private var turnTask: Task<Void, Never>?
    private var silenceTimer: Task<Void, Never>?
    private var finalText = ""
    private var interimText = ""
    private var dictationTarget: String?
    private var sessionOpen = false
    var wakeEnabled = true
    var polisher: DictationPolisher?
    /// Spoken replies (Step 10). Voice turns speak + show; typed turns only show.
    private var speech: SpeechQueue?
    /// Final words (Step 8.3): Qwen3-ASR on the captured audio; Apple's live text is the preview and fallback.
    private let qwen: QwenGGUF? = FileManager.default.fileExists(atPath: QwenGGUF.defaultModelURL.path) ? QwenGGUF() : nil
    private var captureStart: Int64 = 0
    private var speakTask: Task<Void, Never>?
    private(set) var isSpeaking = false
    var settingsSnapshot: () -> SettingsSnapshot = { SettingsSnapshot() }
    var replyStyle: () -> ReplyStyle { { [weak self] in self?.settingsSnapshot().replyStyle ?? .speakAndShow } }
    var polishSettings: () -> (enabled: Bool, script: HindiScript) = { (true, .roman) }
    var hints: [String] = ["Omi", "Hey Omi", "WhatsApp", "Spotify", "Chrome", "nument", "Devin", "Gmail"]

    init(panel: PanelController, capsule: CapsuleController) {
        self.panel = panel
        self.capsule = capsule
        confirmations.panel = panel
        panel.model.onSubmitText = { [weak self] text in self?.submitTyped(text) }
    }

    func attach(runtime: AgentRuntime) { self.runtime = runtime }
    var confirmationsHandler: any ConfirmationHandler { confirmations }
    /// The always-on mic ring (idle capture), shared with the meeting recorder.
    var micRing: AudioRingBuffer { engine.ring }

    /// A yes/no card in the panel (used for "Take notes for this Meet?").
    func askYesNo(badge: String, question: String, body: String, primary: String) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            var done = false
            let finish: (Bool) -> Void = { [weak panel] ok in
                guard !done else { return }
                done = true
                cont.resume(returning: ok)
                panel?.hide()
            }
            panel.model.state = .confirm(ConfirmInfo(badge: badge, question: question, bodyText: body, primary: primary))
            panel.model.onPrimary = { finish(true) }
            panel.model.onCancel = { finish(false) }
            panel.show()
            panel.reposition()
            Task { @MainActor in try? await Task.sleep(for: .seconds(30)); finish(false) }
        }
    }

    /// A short note in the panel that closes itself.
    func showNotice(_ text: String) {
        guard mode == .idle else { return }
        panel.model.state = .done(summary: Self.noDash(text), steps: [], undoLabel: nil, cost: nil)
        panel.show()
        panel.reposition()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            if self?.mode == .idle { self?.panel.hide() }
        }
    }

    /// Starts the microphone (idle mode) and, if enabled, wake-phrase spotting.
    func start() {
        Task { @AudioActor [engine] in try? engine.start() }
        setUpSpeech()
        if wakeEnabled { startWakeListening() }
    }

    private func setUpSpeech() {
        guard speech == nil else { return }
        let engine = self.engine, settings = settingsSnapshot()
        Task { [weak self] in
            let player = await SpeechPlayer(engine: engine)
            let debugMute = ProcessInfo.processInfo.environment["OMI_TTS_MUTE"] == "1"
            if debugMute { Task { @AudioActor in player.volume = 0 } }
            let tts = AppleSpeechEngine()
            let queue = SpeechQueue(engine: tts, output: await SpeechPlayerOutput(player: player),
                                    configuration: SpeechQueueConfiguration(settings: settings))
            self?.speech = queue
            if debugMute { Task { for await e in queue.events { print("TTS", e); fflush(stdout) } } }
            if let v = await queue.voice(for: .english) { await tts.prewarm(voice: v.id) }
        }
    }

    /// Rough language mirror for the voice: Roman Hinglish markers or Devanagari in what the owner said.
    static func spokenLanguage(for said: String) -> OmiTTS.SpokenLanguage {
        if said.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) }) { return .hindi }
        let markers: Set<String> = ["hai", "kya", "nahi", "karo", "kar", "bhej", "bata", "batao", "mujhe", "mera", "meri", "ko", "ka", "ki",
                                    "kaise", "kab", "kahan", "abhi", "yaar", "bhai", "chalao", "bajao", "dekho", "haan", "acha", "accha", "thoda"]
        let words = said.lowercased().split { !$0.isLetter }.map(String.init)
        let hits = words.filter(markers.contains).count
        return hits >= 2 || (words.count <= 4 && hits >= 1) ? .hinglish : .english
    }

    private var bargeTask: Task<Void, Never>?

    /// Talking over Omi stops it and starts listening (Step 10.8). Headphones only for now: without echo
    /// cancellation the built-in speakers leak Omi's own voice into the mic. On speakers, tap Option.
    private func watchForBargeIn() {
        bargeTask?.cancel()
        let route = OutputRoute.current()
        guard route == .headphones else { return }
        let processor = self.processor
        bargeTask = Task { [weak self] in
            var watcher = BargeInWatcher(route: route)
            watcher.begin()
            var model = EnergySpeechModel(frameSize: 512)
            for await f in await processor.frames(size: 512) {
                if Task.isCancelled { return }
                let (p, rms) = f.samples.withUnsafeBufferPointer { buf -> (Float, Float) in
                    let rms = (buf.reduce(0) { $0 + $1 * $1 } / Float(max(buf.count, 1))).squareRoot()
                    return (model.probability(buf), rms)
                }
                if watcher.process(BargeInFrame(probability: p, micLevel: rms, playbackLevel: 0, durationMs: 32)) != nil {
                    await MainActor.run {
                        guard let self, self.isSpeaking else { return }
                        self.stopSpeaking()
                        self.stopWakeListening()
                        self.beginListening(prefill: "")
                    }
                    return
                }
            }
        }
    }

    /// Qwen's text for everything captured since listening began; nil when unavailable or too slow.
    private func qwenFinal(deadline: Duration, roman: Bool) async -> String? {
        guard let t = await qwenTranscript(deadline: deadline) else { return nil }
        let text = (roman ? t.text : t.text).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private func qwenTranscript(deadline: Duration) async -> Transcript? {
        guard let qwen else { return nil }
        let ring = engine.ring
        let samples = ring.copy(from: max(captureStart, ring.startIndex), to: ring.endIndex).samples
        guard samples.count > 8_000 else { return nil }   // < 0.5 s: keep Apple's text
        let hints = VocabularyHints(terms: hints)
        let t = await withDeadline(deadline) { try? await qwen.transcribe(samples, hints: hints) }
        guard let t, !t.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return t
    }

    private func stopSpeaking() {
        bargeTask?.cancel(); bargeTask = nil
        speakTask?.cancel(); speakTask = nil
        isSpeaking = false
        if let speech { Task { await speech.stop(fadeMs: 60) } }
    }

    // MARK: Omi (Option tap / wake phrase)

    func toggleOmi() {
        if isSpeaking, mode == .idle { stopSpeaking(); beginListening(prefill: ""); return }
        switch mode {
        case .idle: beginListening(prefill: "")
        case .listening where !(finalText + interimText).trimmingCharacters(in: .whitespaces).isEmpty: endOfTurn()
        default: cancelAll()
        }
    }

    func beginListening(prefill: String) {
        guard mode == .idle else { return }
        stopWakeListening()
        mode = .listening
        finalText = prefill
        interimText = ""
        panel.model.state = .listening(final: prefill, interim: "")
        panel.show()
        panel.reposition()
        openSessionIfNeeded()
        startFeeding { [weak self] p in self?.onPartial(p, dictation: false) }
        armSilenceTimer(seconds: prefill.isEmpty ? 6 : 2.5)
    }

    private func onPartial(_ p: AppleLiveTranscriber.Partial, dictation: Bool) {
        if p.isFinal { finalText = [finalText, p.text].filter { !$0.isEmpty }.joined(separator: " "); interimText = "" }
        else { interimText = p.text }
        if dictation {
            capsule.model.preview = (finalText + " " + interimText).trimmingCharacters(in: .whitespaces)
        } else {
            panel.model.state = .listening(final: finalText, interim: interimText)
            panel.reposition()
            armSilenceTimer(seconds: 1.2)   // end of turn ≈ 1.2 s after the last words
        }
    }

    private func armSilenceTimer(seconds: Double) {
        silenceTimer?.cancel()
        silenceTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.mode == .listening else { return }
            let said = (self.finalText + " " + self.interimText).trimmingCharacters(in: .whitespaces)
            if said.isEmpty { self.cancelAll() } else { self.endOfTurn() }
        }
    }

    private func endOfTurn() {
        silenceTimer?.cancel()
        let said = (finalText + " " + interimText).trimmingCharacters(in: .whitespacesAndNewlines)
        stopFeeding()
        guard !said.isEmpty else { cancelAll(); return }
        mode = .thinking
        panel.model.state = .thinking(said: said)
        Task { [weak self] in
            let better = await self?.qwenFinal(deadline: .milliseconds(1_200), roman: true)
            self?.run(better ?? said, source: .voice)
        }
    }

    /// Debug (OMI_QWEN_PROBE): load Qwen in the signed app and transcribe a file of 16 kHz Float32 samples.
    func probeASR(rawFile: String) {
        guard let qwen else { print("QWEN no model"); fflush(stdout); return }
        Task.detached {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: rawFile))
                let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                let t0 = Date()
                let t = try await qwen.transcribe(samples, hints: VocabularyHints(terms: ["Omi"]))
                print("QWEN \(Int(Date().timeIntervalSince(t0) * 1000)) ms [\(t.language)] \(t.text) | \(t.romanized)")
            } catch { print("QWEN error \(error)") }
            fflush(stdout)
        }
    }

    /// Debug: run a request as if spoken (OMI_ASK_VOICE).
    func submitAsVoice(_ text: String) {
        stopWakeListening(); openSessionIfNeeded(); run(text, source: .voice)
    }

    func submitTyped(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        stopFeeding()
        stopWakeListening()
        openSessionIfNeeded()
        run(text, source: .typed)
    }

    private func run(_ said: String, source: InputSource) {
        guard let runtime else {
            panel.model.state = .permission(title: "Add your AI provider.", why: "Settings → Providers. Simple commands and dictation still work.")
            mode = .idle
            return
        }
        mode = .thinking
        panel.model.state = .thinking(said: said)
        panel.reposition()
        let live = LiveContextCapture.capture()
        stopSpeaking()
        var voiceOut: AsyncStream<String>.Continuation?
        if source == .voice, replyStyle() == .speakAndShow, let speech {
            let (stream, cont) = AsyncStream.makeStream(of: String.self)
            voiceOut = cont
            isSpeaking = true
            let language = Self.spokenLanguage(for: said)
            speakTask = Task { [weak self] in
                _ = await speech.speak(stream, language: language).outcome()
                self?.isSpeaking = false
                self?.bargeTask?.cancel()
            }
            watchForBargeIn()
        }
        turnTask = Task { [weak self] in
            var spoken = "", display = ""
            var steps: [StepItem] = []
            defer { voiceOut?.finish() }
            for await e in await runtime.handle(AgentInput(said, source: source, live: live)) {
                guard let self else { return }
                switch e {
                case .spokenDelta(let t): spoken += Self.noDash(t); voiceOut?.yield(Self.noDash(t)); self.panel.model.state = .answer(said: said, reply: spoken, details: display.isEmpty ? nil : display)
                case .displayDelta(let t): display += Self.noDash(t); self.panel.model.state = .answer(said: said, reply: spoken, details: display)
                case .stepStarted(let s):
                    steps.append(StepItem(id: s.id, Self.label(s.tool), .running))
                    self.panel.model.state = .working(said: said, steps: steps, footer: "")
                case .stepProgress(let id, let line):
                    if let i = steps.firstIndex(where: { $0.id == id }) { steps[i].text = line }
                    self.panel.model.state = .working(said: said, steps: steps, footer: "")
                case .stepFinished(let s):
                    if let i = steps.firstIndex(where: { $0.id == s.id }) {
                        steps[i].status = s.status == .done ? .done : (s.status == .failed ? .failed : .warning)
                        if let sum = s.summary { steps[i].text = sum }
                    }
                    self.panel.model.state = .working(said: said, steps: steps, footer: "")
                case .confirmationNeeded: break   // PanelConfirmations shows the card
                case .askUser(let q, let options):
                    self.panel.model.state = .choice(question: q, options: options.map { ChoiceOption($0, detail: "") })
                case .unsupported(_, let closest, let message):
                    self.panel.model.state = .unsupported(message: message, alternative: closest)
                case .error(_, let message):
                    self.panel.model.state = .problem(title: message, detail: "", options: [])
                case .nudge(let line): display += (display.isEmpty ? "" : "\n") + line
                case .done(let outcome):
                    let outSpoken = Self.noDash(outcome.spoken), outDisplay = Self.noDash(outcome.display)
                    if spoken.isEmpty, !outSpoken.isEmpty { voiceOut?.yield(outSpoken) }
                    voiceOut?.finish()
                    if !steps.isEmpty, outcome.status != .failed {
                        self.panel.model.state = .done(summary: outSpoken.isEmpty ? "Done." : outSpoken, steps: steps, undoLabel: nil, cost: nil)
                    } else if !outSpoken.isEmpty {
                        self.panel.model.state = .answer(said: said, reply: outSpoken, details: outDisplay.isEmpty ? nil : outDisplay)
                    }
                default: break
                }
                self.panel.reposition()
            }
            self?.mode = .idle
            self?.scheduleAutoClose()
        }
    }

    /// Follow-up window, then tuck away and resume wake listening.
    private func scheduleAutoClose() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, self.mode == .idle else { return }
            if case .confirm = self.panel.model.state { return }
            self.panel.hide()
            self.startWakeListening()
            try? await Task.sleep(for: .seconds(120))
            if self.mode == .idle, !self.panel.isVisible, self.sessionOpen {
                self.sessionOpen = false
                _ = await self.runtime?.endSession()
            }
        }
    }

    /// Starts a memory session once per conversation.
    private func openSessionIfNeeded() {
        guard !sessionOpen, let runtime else { return }
        sessionOpen = true
        Task { _ = await runtime.startSession(trigger: .tap) }
    }

    func cancelAll() {
        silenceTimer?.cancel()
        stopSpeaking()
        turnTask?.cancel()
        Task { await runtime?.cancel() }
        stopFeeding()
        confirmations.cancelPending()
        panel.hide()
        capsule.hide()
        mode = .idle
        startWakeListening()
    }

    // MARK: Dictation (Control tap → talk → Control tap to insert)

    func toggleDictation() {
        if mode == .dictating { finishDictation() } else if mode == .idle { beginDictation() }
    }

    private func beginDictation() {
        stopWakeListening()
        mode = .dictating
        finalText = ""; interimText = ""
        dictationTarget = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        capsule.model.phase = .listening
        capsule.model.preview = ""
        capsule.show()
        startFeeding { [weak self] p in self?.onPartial(p, dictation: true) }
    }

    private func finishDictation() {
        capsule.model.phase = .finishing
        Task { [weak self] in
            guard let self else { return }
            await self.live.finish()
            self.feedTask?.cancel()
            self.levelTask?.cancel()
            let apple = (self.finalText + " " + self.interimText).trimmingCharacters(in: .whitespaces)
            let prefs = self.polishSettings()
            let style = DictationStyle.forApp(bundleID: self.dictationTarget)
            let appName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "a text field"
            let q = apple.isEmpty ? nil : await self.qwenTranscript(deadline: .milliseconds(2_500))
            var text: String
            if let q, q.language == .english || prefs.script != .roman {
                // Qwen's words; Devanagari kept when the owner wants it.
                text = DictationCleanup.clean(q.text, codeMode: style == .code)
                if prefs.enabled, let polisher = self.polisher, DictationPolisher.worthPolishing(text, style: style),
                   let polished = await polisher.polish(text, style: style, appName: appName, script: prefs.script) { text = polished }
            } else if let q, let polisher = self.polisher,
                      let roman = await polisher.polish(q.text, style: style == .code ? .casualChat : style, appName: appName, script: .roman),
                      !roman.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) }) {
                // Hindi/Hinglish wanted in Roman: the polish step transliterates Qwen's Devanagari properly.
                text = roman
            } else {
                // Apple's live text is already Roman Hinglish.
                text = DictationCleanup.clean(apple, codeMode: style == .code)
                if prefs.enabled, let polisher = self.polisher, DictationPolisher.worthPolishing(text, style: style),
                   let polished = await polisher.polish(text, style: style, appName: appName, script: prefs.script) { text = polished }
            }
            self.mode = .idle
            guard !text.isEmpty else { self.capsule.hide(); self.startWakeListening(); return }
            do {
                try await self.inserter.insert(text, bundleID: self.dictationTarget)
                self.capsule.model.phase = .inserted
            } catch {
                self.capsule.model.phase = .failed(TextInserter.isSecureInputOn ? "Can't type into password fields" : "Turn on Accessibility for Omi")
            }
            self.capsule.hide(after: 0.6)
            self.startWakeListening()
        }
    }

    // MARK: Audio feeding

    private func startFeeding(_ onPartial: @escaping @MainActor (AppleLiveTranscriber.Partial) -> Void) {
        stopFeeding()
        captureStart = engine.ring.preRollIndex(milliseconds: 300, before: engine.ring.endIndex)
        if let qwen { Task { try? await qwen.prewarm() } }
        let processor = self.processor, live = self.live, hints = self.hints
        feedTask = Task {
            guard let partials = try? await live.start(hints: hints) else { return }
            let consumer = Task { @MainActor in for await p in partials { onPartial(p) } }
            let start = await MainActor.run { self.captureStart }
            for await frame in await processor.frames(size: 1_600, from: start) {
                if Task.isCancelled { break }
                await live.feed(frame.samples)
            }
            consumer.cancel()
        }
        levelTask = Task { [weak self] in
            for await l in await processor.levels() {
                guard let self else { return }
                let v = min(1, Double(l.smoothed) * 8)
                self.panel.model.level = v
                self.capsule.model.level = v
            }
        }
    }

    private func stopFeeding() {
        feedTask?.cancel(); feedTask = nil
        levelTask?.cancel(); levelTask = nil
        Task { [live] in await live.stop() }
    }

    // MARK: Wake phrase (v1: spotting over on-device live transcription)

    func startWakeListening() {
        guard wakeEnabled, wakeTask == nil, mode == .idle else { return }
        let processor = self.processor, wl = self.wakeListener, spotter = self.spotter
        wakeTask = Task { [weak self] in
            guard let partials = try? await wl.start(hints: ["Omi", "Hey Omi"]) else { return }
            // Energy gate: silence never reaches the recognizer (keeps idle CPU low); 300 ms pre-roll + 1 s hangover.
            let feeder = Task {
                var model = EnergySpeechModel(frameSize: 1_600)
                var preroll: [[Float]] = [], hangover = 0
                for await f in await processor.frames(size: 1_600) {
                    let p = f.samples.withUnsafeBufferPointer { model.probability($0) }
                    if p > 0.3 { hangover = 10 }
                    if hangover > 0 {
                        for chunk in preroll { await wl.feed(chunk) }
                        preroll.removeAll()
                        await wl.feed(f.samples)
                        hangover -= 1
                    } else {
                        preroll.append(f.samples)
                        if preroll.count > 3 { preroll.removeFirst() }
                    }
                }
            }
            for await p in partials {
                if let hit = spotter.spot(p.text) {
                    if await MainActor.run(body: { self?.isSpeaking == true }) { continue }   // Omi's own voice
                    feeder.cancel()
                    await wl.stop()
                    await MainActor.run {
                        guard let self else { return }
                        self.wakeTask = nil
                        EarconPlayerShared.play()
                        self.beginListening(prefill: hit.remainder)
                    }
                    return
                }
            }
            feeder.cancel()
        }
    }

    func stopWakeListening() {
        wakeTask?.cancel()
        wakeTask = nil
        Task { [wakeListener] in await wakeListener.stop() }
    }

    /// Owner preference: no em dashes anywhere on screen or in speech.
    static func noDash(_ s: String) -> String {
        s.replacingOccurrences(of: " — ", with: ", ").replacingOccurrences(of: " – ", with: ", ")
            .replacingOccurrences(of: "—", with: ", ").replacingOccurrences(of: "–", with: "-")
    }

    static func label(_ tool: String) -> String {
        let map = ["system.set_volume": "Changing volume", "apps.open": "Opening the app", "files.find": "Searching files",
                   "shell.run": "Running a command", "spotify.control": "Controlling Spotify", "gmail.inbox_summary": "Reading your inbox",
                   "calendar.agenda": "Checking your calendar", "memory.search": "Remembering", "dev.claude_code": "Claude Code is working"]
        return map[tool] ?? tool.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: ".", with: ": ")
    }
}


/// Bridges agent confirmations to the panel's confirm card (Send ⏎ / Cancel / Edit).
@MainActor
final class PanelConfirmations: ConfirmationHandler, @unchecked Sendable {
    weak var panel: PanelController?
    private var pending: CheckedContinuation<ConfirmationDecision, Never>?

    nonisolated func confirm(_ preview: ActionPreview) async -> ConfirmationDecision {
        await withCheckedContinuation { cont in
            Task { @MainActor in
                self.pending?.resume(returning: .rejected)
                self.pending = cont
                guard let panel = self.panel else { cont.resume(returning: .rejected); self.pending = nil; return }
                let body = preview.fields.first { $0.label.lowercased().contains("message") || $0.label.lowercased().contains("body") }?.value ?? ""
                let fields = preview.fields.filter { $0.value != body }.map { ($0.label, $0.value) }
                panel.model.state = .confirm(ConfirmInfo(badge: "\(preview.title) · needs OK", question: preview.spokenPrompt,
                                                         fields: fields, bodyText: body.isEmpty ? preview.warnings.joined(separator: "\n") : body,
                                                         primary: "Go ahead", critical: preview.requiresStrongAuth))
                panel.model.onPrimary = { [weak self] in self?.resolve(.approved(edited: nil, by: .key)) }
                panel.model.onCancel = { [weak self] in self?.resolve(.rejected) }
                panel.show()
                panel.reposition()
            }
        }
    }

    func resolve(_ d: ConfirmationDecision) { pending?.resume(returning: d); pending = nil }
    func cancelPending() { resolve(.rejected) }
}

/// Plays the wake "ting" from the bundled earcons.
@MainActor
enum EarconPlayerShared {
    private static var sound: NSSound? = {
        Bundle.main.url(forResource: "wake", withExtension: "caf", subdirectory: "Earcons").flatMap { NSSound(contentsOf: $0, byReference: true) }
    }()
    static func play() { sound?.stop(); sound?.play() }
}

/// Frontmost app, window title and selection, captured before the panel appears (Step 22.1).
@MainActor
enum LiveContextCapture {
    static func capture() -> LiveContext {
        var ctx = LiveContext()
        let app = NSWorkspace.shared.frontmostApplication
        ctx.frontmostApp = app?.localizedName
        if let pid = app?.processIdentifier, AXIsProcessTrusted() {
            let ax = AXUIElementCreateApplication(pid)
            var win: CFTypeRef?
            if AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &win) == .success, let w = win {
                var t: CFTypeRef?
                AXUIElementCopyAttributeValue(unsafeDowncast(w, to: AXUIElement.self), kAXTitleAttribute as CFString, &t)
                ctx.windowTitle = t as? String
            }
            var focused: CFTypeRef?
            if AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &focused) == .success, let f = focused {
                var sel: CFTypeRef?
                AXUIElementCopyAttributeValue(unsafeDowncast(f, to: AXUIElement.self), kAXSelectedTextAttribute as CFString, &sel)
                if let s = sel as? String, !s.isEmpty { ctx.selection = String(s.prefix(2_000)) }
            }
        }
        return ctx
    }
}
