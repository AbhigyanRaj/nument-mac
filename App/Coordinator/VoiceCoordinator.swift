import AppKit
import OmiAgent
import OmiASR
import OmiAudio
import OmiFoundation
import OmiResolve
import OmiTools
import OmiInput
import OmiTTS
import OmiVAD
import OmiVoiceID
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
    private let bargeListener = AppleLiveTranscriber()
    private var spotter = PhraseSpotter()
    private let inserter = TextInserter()
    private let confirmations = PanelConfirmations()
    private var runtime: AgentRuntime?
    /// The same instant rules the agent runs, kept here so a short command ("volume 30", "lock my mac") doesn't wait
    /// for Qwen's full pass: when Apple's live words already match a rule, Qwen gets 250 ms instead of up to 1.2 s.
    private static let quickRules: Task<RulesEngine?, Never> = Task { @MainActor in
        guard let url = Bundle.main.url(forResource: "rules", withExtension: "yaml"), let data = try? Data(contentsOf: url) else { return nil }
        let apps = AppResolver(apps: AppTools.installedApps().map { AppCandidate(id: $0.bundleID, name: $0.name) })
        return try? RulesEngine(data: data, appLookup: RulesEngine.appLookup(apps))
    }
    /// First tool the current turn started (for a waiting line about that step).
    private var firstStepTool: String?
    /// What's open (Chrome tabs, what plays, next event), refreshed in the background when Omi starts listening.
    var world: WorldState?
    private var worldLines: (full: [String], brief: [String]) = ([], [])
    private var worldRefresh: Task<Void, Never>?
    private var feedTask: Task<Void, Never>?
    private var levelTask: Task<Void, Never>?
    private var wakeTask: Task<Void, Never>?
    private var turnTask: Task<Void, Never>?
    private var silenceTimer: Task<Void, Never>?
    private var finalText = ""
    private var interimText = ""
    private var dictationTarget: String?
    private var dictationWindowTitle: String?
    /// Learns words the owner fixes after a dictation (and applies them to the next ones).
    var wordLearner: WordLearner?
    private var sessionOpen = false
    var wakeEnabled = true
    /// Nument access: false while access has ended or Nument is unreachable past the grace period. Listening,
    /// dictation, the panel and the agent stay off until it's true again.
    var featuresAllowed: () -> Bool = { true }
    /// What the assistant is called. "Omi" keeps the trained wake model; any other name wakes through the transcript
    /// spotter only ("<Name>", "Hey <Name>").
    var assistantName = "Omi" {
        didSet {
            guard assistantName != oldValue else { return }
            spotter.name = assistantName
            hints.removeAll { PhraseSpotter.wakePhrases(for: oldValue).contains($0) }
            hints.insert(contentsOf: PhraseSpotter.wakePhrases(for: assistantName), at: 0)
            if wakeTask != nil || modelWakeTask != nil { stopWakeListening(); startWakeListening() }
        }
    }
    /// The trained detector, only while the assistant is called Omi.
    private var activeWakeModel: WakeWordModel? { PhraseSpotter.usesTrainedModel(for: assistantName) ? wakeModel : nil }
    var polisher: DictationPolisher?
    /// Spoken replies (Step 10). Voice turns speak + show; typed turns only show.
    private var speech: SpeechQueue?
    /// Resolves once the voice is set up (first request right after launch waits for it instead of staying silent).
    private var speechSetup: Task<SpeechQueue, Never>?
    /// Final words (Step 8.3): Qwen3-ASR on the captured audio; Apple's live text is the preview and fallback.
    /// Shared with meeting notes, which read it from their own tasks (it can appear after launch).
    let qwenBox = SharedBox<QwenGGUF?>(FileManager.default.fileExists(atPath: QwenGGUF.defaultModelURL.path) ? QwenGGUF() : nil)
    private var qwen: QwenGGUF? { qwenBox.value }
    /// The owner's names and terms for meeting chunks (refreshed with the dictation vocabulary).
    let hintsBox = SharedBox<[String]>([])

    /// The hearing model finished downloading (fresh install): conversation, dictation and meetings switch to it.
    func qwenModelInstalled() {
        guard qwen == nil, FileManager.default.fileExists(atPath: QwenGGUF.defaultModelURL.path) else { return }
        qwenBox.value = QwenGGUF()
    }
    private var captureStart: Int64 = 0
    /// Words heard before the capture window (talk-over prefill): Qwen's text is appended to them.
    private var capturePrefix = ""
    /// Qwen's final text started early (at the first short pause) so it's ready when the turn ends.
    private var earlyFinal: (voiceEnd: Int64, task: Task<Transcript?, Never>)?
    /// When the recognized words last changed (Apple partials or Qwen's early pass); noise alone never keeps a turn open.
    private var lastWordsAt = Date.distantPast
    private var lastEarlyText = ""
    private var turnStartedAt = Date.distantPast
    /// Per-user words (apps, people, repos, connectors) that both recognizers are biased toward; rebuilt per session.
    var vocabulary: () async -> [String] = { [] }
    private var sessionHints: [String] = []
    private var hintsBuiltAt = Date.distantPast
    /// Owner opted in: keep recent voice requests on this Mac for accuracy testing (7 days, 100 max).
    var voiceLabEnabled: () -> Bool = { false }
    /// Conversation mode: after a spoken reply Omi keeps listening (no wake word) until silence, "bye" or Esc.
    private var inFollowUp = false
    private let voiceClock = VoiceClock()
    private var vadTask: Task<Void, Never>?
    private var endpointTask: Task<Void, Never>?
    private var lastPartialAt = Date.distantPast
    /// The current turn came from voice (so confirmations and acks are spoken too).
    private var turnIsVoice = false
    private var ackSent = false
    /// The reply stream was cut to ask a confirmation out loud; the final line is spoken separately.
    private var replyCut = false
    /// Listening for "yes / no / change it" to a confirmation card.
    private var confirmListening = false
    private let confirmWords = (Bundle.main.resourceURL).flatMap { try? ConfirmWords(resources: $0) } ?? .standard
    private let ducker = SpotifyDucker()
    /// True during a call (Meet / Zoom): the wake word is ignored so Omi never butts into meetings.
    var inCall: () -> Bool = { false }
    /// Only the owner wakes Omi and drives follow-ups (Voice ID; fail-open when not enrolled or off).
    var voiceID: VoiceIDService?
    /// Personal wake-word calibration from the owner's own "Hey Omi…" recordings (Voice ID enrolment).
    /// Lowers the threshold only for windows that sound like the owner, so "Omi" from you is caught reliably
    /// while other voices keep the normal threshold. Returns the calibration to persist.
    func calibrateWake(with clips: [[Float]]) -> WakeCalibration? {
        guard let model = wakeModel, let c = try? model.calibrate(with: clips) else { return nil }
        model.calibration = c
        return c
    }

    func applyWakeCalibration(_ c: WakeCalibration) { wakeModel?.calibration = c }

    /// Trained "Omi"/"Hey Omi" detector (runs alongside the transcript spotter; either one wakes Omi).
    private lazy var wakeModel: WakeWordModel? = try? WakeWordModel()
    private var modelWakeTask: Task<Void, Never>?
    /// "That was wrong" / "report a problem": save a report for the tester.
    var onReport: ((String) -> Void)?
    private var speakTask: Task<Void, Never>?
    private(set) var isSpeaking = false {
        didSet { if isSpeaking, !oldValue { startSpeakingWatchdog() } }
    }
    private var speakingWatchdog: Task<Void, Never>?

    /// "Talking" with no sound for 6 s means the voice or the audio output stalled: stop waiting, so Omi never
    /// sits on "Say stop or tap ⌥" unable to listen.
    private func startSpeakingWatchdog() {
        speakingWatchdog?.cancel()
        speakingWatchdog = Task { [weak self] in
            var silentFor = 0.0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, self.isSpeaking else { return }
                silentFor = (self.speechPlayer?.meter.level() ?? 0) > 0 ? 0 : silentFor + 0.5
                if silentFor >= 6 {
                    Log.event(.tts, "speech_stalled")
                    self.stopSpeaking()
                    if self.mode == .idle, self.panel.isVisible { self.followUpAfterReply() }
                    return
                }
            }
        }
    }
    var settingsSnapshot: () -> SettingsSnapshot = { SettingsSnapshot() }
    var replyStyle: () -> OmiFoundation.ReplyStyle { { [weak self] in self?.settingsSnapshot().replyStyle ?? .speakAndShow } }
    var polishSettings: () -> (level: DictationLevel, tone: DictationTone, script: HindiScript) = { (.balanced, .auto, .roman) }
    /// Shift tapped during this dictation: polish just this one.
    private var polishThisOne = false
    /// Text selected when this dictation started (voice edits).
    private var editSelection: String?
    private var shiftMonitor: Any?
    /// Feature use while access is off (key taps): the app shows why.
    var onBlocked: (() -> Void)?
    /// A turn failed with this `OmiError` code (the app re-checks Nument access on NUM-003).
    var onAgentError: ((String) -> Void)?
    /// A Premium feature was asked for on a plan without it: the app shows the locked card (feature key).
    var onPremiumLocked: ((String) -> Void)?
    var hints: [String] = ["Omi", "Hey Omi", "GitHub", "Claude", "Claude Code", "Codex", "OpenCode", "WhatsApp", "Spotify",
                           "Chrome", "Gmail", "YouTube", "Finder", "Terminal", "Slack", "Notion", "Google Meet"]
    /// Base words plus the owner's own vocabulary (first 100 = Apple's limit; Qwen keeps the first 50).
    private var allHints: [String] {
        var seen = Set<String>(), out: [String] = []
        let learned = Array((wordLearner?.store.vocabulary ?? []).prefix(30))
        for h in hints + learned + sessionHints where !h.isEmpty && seen.insert(h.lowercased()).inserted { out.append(h) }
        return Array(out.prefix(100))
    }

    private func refreshVocabulary() {
        guard Date().timeIntervalSince(hintsBuiltAt) > 300 else { return }
        hintsBuiltAt = Date()
        let provider = vocabulary
        Task { [weak self] in
            let words = await provider()
            await MainActor.run { self?.sessionHints = words; if let s = self { s.hintsBox.value = s.allHints } }
        }
    }

    init(panel: PanelController, capsule: CapsuleController) {
        self.panel = panel
        self.capsule = capsule
        confirmations.panel = panel
        confirmations.onShow = { [weak self] question in self?.confirmByVoice(question) }
        confirmations.onResolved = { [weak self] in self?.stopConfirmListening() }
        panel.model.onSubmitText = { [weak self] text in self?.submitTyped(text) }
        panel.model.onSuggestion = { [weak self] text in self?.submitTyped(text) }
    }

    func attach(runtime: AgentRuntime) {
        self.runtime = runtime
    }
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
    private(set) var audioReady = false
    private var audioStarted = false
    /// Smart listening: when the owner isn't at the Mac the mic is fully closed (no orange icon).
    let listening = ListeningPolicy()
    private(set) var micClosed = false
    /// What Omi last said (for "say that again").
    private var lastSpokenReply = ""
    private var lastSpokenReplyAt = Date.distantPast
    /// The reply being spoken right now (everything streamed so far).
    private var replyInProgress = ""
    /// A reply the owner talked over: its text and the part they heard, for "go on" and "say that again".
    private var cutReply: (full: String, heard: String, at: Date)?
    /// "Speak slower/faster" for this session, on top of Settings' speed.
    private var speechRateOffset = 0.0
    /// Meeting notes are recording: keep the mic running (and let meeting chunks know when a dictation needs Qwen).
    var holdMicForMeeting = false {
        didSet {
            guard holdMicForMeeting != oldValue else { return }
            if holdMicForMeeting { openMic {} } else { applyListeningPolicy() }
        }
    }
    let meetingASRGate = MeetingASRGate()
    /// The hearing model, shared with meeting notes.
    var qwenEngine: QwenGGUF? { qwen }
    private var policyTimer: Timer?

    private func startListeningPolicy() {
        guard policyTimer == nil else { return }
        listening.inCall = { [weak self] in self?.inCall() ?? false }
        policyTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyListeningPolicy() }
        }
        applyListeningPolicy()
    }

    /// After dictation or a reply the mic stays open this long (a quick follow-up starts instantly), then closes.
    private var micWarmUntil = Date.distantPast

    /// Opens or closes the mic for the wake word; only while nothing else is happening.
    /// With the wake word off (the default), the mic is open only while Omi, dictation or meeting notes use it:
    /// macOS shows the orange mic dot whenever it is open, and AirPods drop to call quality.
    func applyListeningPolicy() {
        guard audioStarted, mode == .idle, !isSpeaking, !panel.isVisible else {
            micWarmUntil = Date().addingTimeInterval(8)
            return
        }
        // Meeting notes need the mic whatever the wake-word policy says.
        if holdMicForMeeting { if micClosed { openMic {} }; return }
        let reason: ListeningPolicy.Reason = wakeEnabled ? listening.decide() : .keyOnly
        if reason != .listening, !micClosed, Date() < micWarmUntil { return }
        if reason == .listening {
            if micClosed { openMic { [weak self] in self?.startWakeListening() } }
        } else if !micClosed {
            Log.event(.audio, "mic_closed", ["reason": .identifier(reason.rawValue)])
            closeMic()
        }
    }

    private func closeMic() {
        stopWakeListening()
        micClosed = true
        audioReady = false
        Task { @AudioActor [engine] in engine.stop() }
    }

    /// Reopens the mic (and voice output) before `then`; immediate when it's already open.
    private func openMic(_ then: @escaping @MainActor () -> Void) {
        guard micClosed else { then(); return }
        micClosed = false
        Task { @AudioActor [engine] in
            let ok = (try? engine.start()) != nil
            await MainActor.run { [weak self] in
                self?.audioReady = ok
                if ok { then() } else { self?.micClosed = true }
            }
        }
    }

    /// Access came back (or setup finished): start once, else just resume wake listening.
    func startIfNeeded() {
        if audioStarted { startWakeListening() } else { start() }
    }

    func start() {
        audioStarted = true
        let autoEC = settingsSnapshot().echoCancellation
        Task { @AudioActor [engine] in
            engine.autoEchoCancellation = autoEC
            var failure = ""
            do { try engine.start() } catch { failure = "\(error)" }
            let ok = failure.isEmpty
            if ProcessInfo.processInfo.environment["OMI_TTS_MUTE"] == "1" { print("AUDIO start ok=\(ok) \(failure)"); fflush(stdout) }
            if ProcessInfo.processInfo.environment["OMI_TTS_MUTE"] == "1" {
                let ev = engine.events
                Task.detached { for await e in ev { print("AUDIO event \(e)"); fflush(stdout) } }
            }
            await MainActor.run { [weak self] in self?.audioReady = ok }
            if !ok { Log.audio.error("audio engine failed to start") }
        }
        // Watchdog: macOS's audio service can stall (e.g. right after sleep or a device change). Say so plainly.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, !self.audioReady else { return }
            Log.audio.error("audio engine start is taking too long")
            self.showNotice("Your Mac's audio isn't responding yet. Nument will start listening as soon as it does.")
        }
        setUpSpeech()
        if wakeEnabled { startWakeListening() }
        startListeningPolicy()
        // The on-device speech models (en-IN) may be missing on a fresh Mac: download them now, say so if it fails.
        Task { [weak self] in
            if await !AppleLiveTranscriber.ensureModel() {
                Log.event(.asr, "speech_model_missing")
                self?.showNotice("I couldn't download macOS's speech model. Check your internet; I'll try again next launch.")
            }
        }
    }

    /// The speech engine (Phonon, library voices, Apple). Shared with setup's spoken guide so voices load once.
    private(set) lazy var tts = RoutedSpeechEngine()

    private func setUpSpeech() {
        guard speech == nil, speechSetup == nil else { return }
        let engine = self.engine, settings = settingsSnapshot(), tts = self.tts
        speechSetup = Task { [weak self] in
            let player = await SpeechPlayer(engine: engine)
            self?.speechPlayer = player
            let debugMute = ProcessInfo.processInfo.environment["OMI_TTS_MUTE"] == "1"
            if debugMute { Task { @AudioActor in player.volume = 0 } }
            let rate = Float(settings.voiceRate)
            Task { @AudioActor in engine.speechRate = rate }
            let queue = SpeechQueue(engine: tts, output: await SpeechPlayerOutput(player: player),
                                    configuration: Self.speechConfiguration(settings))
            self?.speech = queue
            let logEvents = debugMute || ProcessInfo.processInfo.environment["OMI_TTS_LOG"] == "1"
            // One reader of the speech events: first audio of a reply closes the speech-end → first-audio measurement.
            Task { [weak self] in
                for await e in queue.events {
                    if logEvents { print("TTS", e); fflush(stdout) }
                    if case .started = e { await MainActor.run { self?.recordFirstAudio() } }
                    if case .interrupted(_, _, let heard) = e { await MainActor.run { self?.noteCut(heard: heard) } }
                }
            }
            let voice = Self.speechConfiguration(settings).englishVoice ?? PhononSpeechEngine.defaultVoice
            Task { await tts.prewarm(voice: voice) }
            return queue
        }
    }

    /// Settings → queue config. Phonon Juniper is the default for English and Roman Hinglish when installed.
    static func speechConfiguration(_ s: SettingsSnapshot) -> SpeechQueueConfiguration {
        var c = SpeechQueueConfiguration(settings: s)
        c.rate = 1   // speed is applied in the audio graph (pitch-preserving) for every engine
        // Robotic legacy Apple voices (Eloquence/MacinTalk) picked before the voice library existed: use the default.
        let robotic = { (v: VoiceID?) in v.map { $0.rawValue.lowercased().contains("eloquence") || $0.rawValue.contains("com.apple.speech.synthesis.voice.") } ?? false }
        if robotic(c.englishVoice) { c.englishVoice = nil }
        if robotic(c.hinglishVoice) { c.hinglishVoice = nil }
        if PhononSpeechEngine.isInstalled {
            if c.englishVoice == nil { c.englishVoice = PhononSpeechEngine.defaultVoice }
            if c.hinglishVoice == nil { c.hinglishVoice = PhononSpeechEngine.defaultVoice }
        }
        // Omi speaks English only: the Hinglish bucket uses the English voice too.
        if let en = c.englishVoice { c.hinglishVoice = en }
        return c
    }

    /// Omi always speaks English (1.2): it understands Hindi and Hinglish but answers in English, in the English voice.
    /// `ownerLanguage(for:)` keeps the old guess for anything that only needs to know what the owner spoke.
    static func spokenLanguage(for said: String) -> OmiTTS.SpokenLanguage { .english }

    /// What the owner spoke (Roman Hinglish markers or Devanagari). Never used to pick Omi's voice.
    static func ownerLanguage(for said: String) -> OmiTTS.SpokenLanguage {
        if said.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) }) { return .hindi }
        let markers: Set<String> = ["hai", "kya", "nahi", "karo", "kar", "bhej", "bata", "batao", "mujhe", "mera", "meri", "ko", "ka", "ki",
                                    "kaise", "kab", "kahan", "abhi", "yaar", "bhai", "chalao", "bajao", "dekho", "haan", "acha", "accha", "thoda"]
        let words = said.lowercased().split { !$0.isLetter }.map(String.init)
        let hits = words.filter(markers.contains).count
        return hits >= 2 || (words.count <= 4 && hits >= 1) ? .hinglish : .english
    }

    /// Text that goes to the voice: no dashes, and any stray Devanagari read out in Roman letters by the English voice.
    static func speakable(_ text: String) -> String {
        let t = noDash(text)
        guard t.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) }) else { return t }
        return Hinglish.romanize(t)
    }

    /// When the owner stopped speaking (voice end, not the endpoint): start of the speech-end → first-audio span.
    private var speechEndedAt: ContinuousClock.Instant?

    private func recordFirstAudio() {
        guard let t = speechEndedAt else { return }
        speechEndedAt = nil
        let d = ContinuousClock.now - t
        Perf.record(.speechEndToFirstAudio, duration: d)
        Log.event(.perf, "turn_first_audio", ["ms": .int(Int64(d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000))])
    }

    private var bargeTask: Task<Void, Never>?
    /// What Omi is saying right now (barge-in ignores the mic hearing these words).
    private var replyWords: Set<String> = []
    private let speechText = SpeechText()
    /// Words of the last reply as spoken (normalized: "81" -> "eighty one") and as written, for echo filtering.
    private func addSpokenWords(_ t: String, language: OmiTTS.SpokenLanguage) {
        replyWords.formUnion(PhraseSpotter.normalize(t))
        replyWords.formUnion(PhraseSpotter.normalize(speechText.normalize(t, language: language)))
    }
    /// Letters and digits only, lowercased: "Chrome’s," and "chrome's" compare equal (curly vs straight quotes).
    static func echoKey(_ w: String) -> String {
        String(w.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }
    private var replyKeys: Set<String> { Set(replyWords.map(Self.echoKey)) }

    /// Drops up to 8 leading words that were Omi's own (the capture started inside Omi's last syllables).
    func trimLeadingEcho(_ text: String) -> String {
        let keys = replyKeys
        var words = text.split(separator: " ").map(String.init)
        var dropped = 0
        while let first = words.first, dropped < 8, keys.contains(Self.echoKey(first)) {
            words.removeFirst(); dropped += 1
        }
        return words.joined(separator: " ")
    }

    /// Share of a transcript's words that Omi itself just said (0…1).
    func echoShare(_ text: String) -> Double {
        let keys = replyKeys
        let words = text.split(separator: " ").map { Self.echoKey(String($0)) }.filter { !$0.isEmpty }
        guard !words.isEmpty else { return 0 }
        return Double(words.filter { keys.contains($0) }.count) / Double(words.count)
    }

    /// Words in a transcript that are not Omi's own voice.
    func novelWords(_ text: String) -> [String] {
        PhraseSpotter.normalize(text).filter { !replyWords.contains($0) }
    }
    /// Unfinished-thought endings: wait a bit longer before ending the turn.
    static let holdWords: Set<String> = ["um", "uh", "umm", "hmm", "and", "but", "so", "or", "the", "a", "an", "to", "of", "for", "with",
                                         "in", "on", "at", "my", "aur", "ki", "ke", "ka", "to", "matlab", "yaani", "ya", "phir", "jo",
                                         "और", "कि", "तो", "या", "फिर", "जो", "के", "का", "की"]
    static let shortAnswers: Set<String> = ["yes", "no", "yeah", "nope", "sure", "ok", "okay", "haan", "nahi", "ha", "hmm", "हाँ", "हां", "नहीं", "ठीक है"]
    static let stopWords: Set<String> = ["stop", "ruko", "ruk", "bas", "wait", "chup", "enough", "cancel", "रुको", "बस", "रुक", "चुप"]
    private var duplexTask: Task<Void, Never>?
    private var currentTurnID = UUID()
    /// Tool steps running in this turn and their last sign of life (the thinking watchdog waits for them).
    private var runningSteps = 0
    private var lastStepActivity = ContinuousClock.now
    private var speechPlayer: SpeechPlayer?
    private var duckTask: Task<Void, Never>?
    private var energyBargeTask: Task<Void, Never>?
    private var ducked = false
    /// Text already sent ahead to the AI during the owner's last pause (speculative start).
    private var speculatedText = ""
    private var lastSpeculationAt = Date.distantPast
    /// This turn started by talking over Omi: its first words may be the tail of Omi's own voice.
    private var echoTrimPending = false
    private var bargeConfirmTask: Task<Void, Never>?
    /// False barge-ins this session make the voice trigger stricter (0…3).
    private var bargeStrictness = 0
    /// When Omi's voice last played (a turn starting near it may contain Omi's own words).
    private var lastSpokeAt = Date.distantPast
    private var activeAudio = false

    /// Labs switches that are on (keys of `LabsTools.groups`).
    static func enabledLabs(_ s: SettingsSnapshot) -> Set<String> {
        var on: Set<String> = []
        if s.labsGmail { on.insert("gmail") }
        if s.labsFileDelete { on.insert("fileDelete") }
        return on
    }

    /// Echo cancellation follows the output (speakers on, headphones off), decided by the engine at each build;
    /// never switched during a conversation (that rebuild used to cut off the owner's first words).
    func applyEchoCancellation(_ auto: Bool) {
        Task { @AudioActor [engine] in
            guard engine.autoEchoCancellation != auto else { return }
            engine.autoEchoCancellation = auto
            if !auto { try? engine.setVoiceProcessing(false) } else if engine.isRunning { try? engine.rebuild(reason: .manual) }
        }
    }

    /// Talking over Omi stops it and starts listening (Step 10.8). Headphones only for now: without echo
    /// cancellation the built-in speakers leak Omi's own voice into the mic. On speakers, tap Option.
    /// Full duplex while Omi thinks or speaks: one listener on the mic hears "stop"/"ruko" (stop now), "Omi"
    /// (stop and listen), or real new speech from the owner (interrupt / correction). Omi's own voice is
    /// filtered out by comparing against the words it is actually speaking.
    private func startDuplex() {
        duplexTask?.cancel()
        if ProcessInfo.processInfo.environment["OMI_TTS_LOG"] == "1" { print("DUPLEX start bargeIn=\(settingsSnapshot().bargeIn)"); fflush(stdout) }
        // Talking over Omi works with headphones. On speakers Omi can hear itself, so voice interrupting is a Labs
        // switch there (Option always interrupts).
        let snap = settingsSnapshot()
        guard snap.bargeIn, OutputRoute.current() == .headphones || snap.labsSpeakerBargeIn else { return }
        let processor = self.processor, listener = self.bargeListener, spotter = self.spotter, live = self.live
        let headphones = OutputRoute.current() == .headphones
        let route = OutputRoute.current()
        let meter = speechPlayer?.meter
        let strictness = bargeStrictness
        let wake = activeWakeModel
        let nameWord = PhraseSpotter.normalize(assistantName).first ?? "omi"
        let bargeHints = [PhraseSpotter.wakePhrases(for: assistantName)[0], "stop", "ruko"]
        wake?.reset()
        energyBargeTask?.cancel()
        energyBargeTask = Task { [weak self] in
            var t = BargeInThresholds.forRoute(route)
            for _ in 0..<strictness { t = t.stricter() }
            var watcher = BargeInWatcher(route: route, thresholds: t)
            watcher.begin()
            var model = EnergySpeechModel(frameSize: 1_280)
            for await f in await processor.frames(size: AudioFormat.wakeFrameSize) {
                if Task.isCancelled { return }
                // "Omi" spoken over Omi's voice: the trained detector hears it through the echo.
                if let wake, wake.process(f) != nil {
                    let selfSaid = await MainActor.run { self?.replyWords.contains(nameWord) ?? true }
                    if !selfSaid { await MainActor.run { self?.interruptAndListen(prefill: "") }; return }
                }
                let (p, rms) = f.samples.withUnsafeBufferPointer { buf -> (Float, Float) in
                    let r = (buf.reduce(0) { $0 + $1 * $1 } / Float(max(buf.count, 1))).squareRoot()
                    return (model.probability(buf), r)
                }
                if watcher.process(BargeInFrame(probability: p, micLevel: rms, playbackLevel: meter?.level() ?? 0, durationMs: 80)) != nil {
                    // The owner started talking (a voice louder than Omi's own echo for a moment): stop at once and
                    // listen, keeping the audio from just before so the first words aren't lost. No "stop" needed.
                    await MainActor.run { self?.interruptByVoice() }
                    if route == .headphones { return }
                    watcher.begin()
                }
            }
        }
        duplexTask = Task { [weak self] in
            // Let the turn's main recognizer finish shutting down first (two live sessions at once yield nothing).
            await live.stop()
            try? await Task.sleep(for: .milliseconds(150))
            let partials: AsyncStream<AppleLiveTranscriber.Partial>
            do { partials = try await listener.start(hints: bargeHints) } catch {
                if ProcessInfo.processInfo.environment["OMI_TTS_LOG"] == "1" { print("DUPLEX start failed: \(error)"); fflush(stdout) }
                return
            }
            if ProcessInfo.processInfo.environment["OMI_TTS_LOG"] == "1" { print("DUPLEX listening"); fflush(stdout) }
            let feeder = Task { for await f in await processor.frames(size: 1_600) { await listener.feed(f.samples) } }
            defer { feeder.cancel(); Task { await listener.stop() } }
            for await p in partials {
                if Task.isCancelled { return }
                guard let self else { return }
                let novel = self.novelWords(p.text)
                if ProcessInfo.processInfo.environment["OMI_TTS_LOG"] == "1" { print("DUPLEX heard=\(p.text.prefix(80)) novel=\(novel)"); fflush(stdout) }
                guard !novel.isEmpty else { continue }
                if novel.contains(where: { Self.stopWords.contains($0) }) {
                    self.stopFromDuplex()
                    return
                }
                if novel.contains(where: { spotter.isWakeWord($0) }) {
                    let rest = spotter.spot(p.text)?.remainder ?? ""
                    self.interruptAndListen(prefill: rest)
                    return
                }
                let needed = (headphones || self.ducked) ? 2 : 3
                let words = PhraseSpotter.normalize(p.text)
                // Full sentences interrupt only when Voice ID positively recognises the owner (room talk, TV and
                // other people must never cancel a turn). Before enrolment only "stop" / "Omi" interrupt.
                // Interrupt when Voice ID recognises the owner, or (not enrolled) when Omi already ducked for a voice
                // louder than its echo and three new words confirm it.
                let enrolled = await self.voiceID?.isEnrolled ?? false
                if novel.count >= needed, Double(novel.count) / Double(max(words.count, 1)) >= 0.6,
                   enrolled ? await self.isOwnerSpeaking(lastSeconds: 2.0) : (self.ducked && novel.count >= 2) {
                    // Re-hear the whole sentence from just before it started (Qwen on 1.6 s of audio), rather than
                    // stitching the live words onto the rest; Omi's own words are trimmed off the front.
                    self.interruptAndListen(prefill: "", lookback: 1.6)
                    self.echoTrimPending = true
                    return
                }
            }
        }
    }

    /// The owner seems to be talking over Omi: drop Omi's voice to 25% at once (feels heard), then confirm with
    /// their words. No words within ~1.4 s means a false alarm: volume comes back.
    private func duckForBargeIn() {
        guard !ducked, isSpeaking, let player = speechPlayer else { return }
        ducked = true
        Task { @AudioActor in player.volume = 0.25 }
        duckTask?.cancel()
        duckTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1_400))
            guard let self, !Task.isCancelled, self.ducked else { return }
            // No one confirmed: a false alarm (echo, a cough, the room). Ask for stronger evidence from now on.
            self.bargeStrictness = min(3, self.bargeStrictness + 1)
            Log.event(.audio, "barge_in_false_alarm", ["level": .int(Int64(self.bargeStrictness))])
            self.restoreFromDuck()
        }
    }

    private func restoreFromDuck() {
        duckTask?.cancel(); duckTask = nil
        bargeConfirmTask?.cancel(); bargeConfirmTask = nil
        guard ducked else { return }
        ducked = false
        if let player = speechPlayer { Task { @AudioActor in player.volume = 1 } }
    }

    private func stopDuplex() {
        energyBargeTask?.cancel(); energyBargeTask = nil
        restoreFromDuck()
        duplexTask?.cancel()
        duplexTask = nil
    }

    /// "stop" / "ruko": silence now; a running turn is cancelled; the conversation stays open for a follow-up.
    private func stopFromDuplex() {
        stopDuplex()
        stopSpeaking()
        if mode == .thinking {
            turnTask?.cancel()
            Task { await runtime?.cancel() }
            mode = .idle
        }
        guard mode == .idle else { return }
        beginFollowUp()
    }

    // MARK: Spoken confirmations ("Send this to Rahul?" → "haan bhej do")

    private func confirmByVoice(_ question: String) {
        guard turnIsVoice else { return }
        Task { [weak self] in
            guard let self else { return }
            if let speech = self.speech, self.replyStyle() == .speakAndShow, !question.isEmpty {
                self.stopSpeaking()
                self.replyCut = true
                _ = await speech.speak(Self.noDash(question), language: .english).outcome()
            }
            guard self.pendingConfirm else { return }
            self.confirmListening = true
            self.finalText = ""; self.interimText = ""
            self.startFeeding { [weak self] p in self?.onPartial(p, dictation: true) }   // no panel takeover
            self.armSilenceTimer(seconds: 8)
        }
    }

    private var pendingConfirm: Bool { if case .confirm = panel.model.state { return true } else { return false } }

    private func stopConfirmListening() {
        guard confirmListening else { return }
        confirmListening = false
        silenceTimer?.cancel()
        stopFeeding()
    }

    private func handleConfirmAnswer() {
        let live = self.live
        Task { [weak self] in
            _ = await withDeadline(.milliseconds(350)) { await live.finish(); return true }
            await Task.yield()
            guard let self, self.confirmListening else { return }
            let said = (self.finalText + " " + self.interimText).trimmingCharacters(in: .whitespacesAndNewlines)
            self.stopConfirmListening()
            switch self.confirmWords.classify(said) {
            case .yes: self.confirmations.resolve(.approved(edited: nil, by: .voice))
            case .no: self.confirmations.resolve(.rejected)
            case .edit(let instruction): self.confirmations.resolve(.revise(instruction: instruction))
            case .unclear: break   // the card stays; click, Enter or tap ⌥ and answer again
            }
        }
    }

    private func duck() { Task { [ducker] in await ducker.duck() } }
    private func unduck() { Task { [ducker] in await ducker.restore() } }

    /// Qwen's text for everything captured since listening began; nil when unavailable or too slow.
    private func qwenFinal(deadline: Duration, roman: Bool) async -> String? {
        guard let t = await qwenTranscript(deadline: deadline) else { return nil }
        let text = (roman ? t.text : t.text).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // MARK: Transcribe in pieces while the owner talks

    private var pieceTask: Task<Void, Never>?
    private var pieceTexts: [String] = []
    private var pieceCut: Int64 = 0
    private var piecesStop = false
    private var pieceFailed = false

    /// Every ~0.7 s: once 8+ s of new speech are buffered and there is a short pause, transcribe up to that pause in the
    /// background. On stop only the tail is left, so a long dictation is final almost as fast as a short one.
    private func startPieces() {
        pieceTask?.cancel()
        pieceTexts = []; piecesStop = false; pieceFailed = false
        pieceCut = captureStart
        guard let qwen else { return }
        pieceTask = Task { [weak self] in
            while true {
                try? await Task.sleep(for: .milliseconds(700))
                guard let self, !self.piecesStop, !Task.isCancelled else { return }
                let ring = self.engine.ring, end = ring.endIndex
                if self.pieceCut < self.captureStart { self.pieceCut = self.captureStart }
                guard self.pieceCut >= ring.startIndex, end - self.pieceCut >= 16_000 * 8 else { continue }
                let cut = Self.quietPoint(ring.copy(from: end - 16_000, to: end), base: end - 16_000)
                    ?? (end - self.pieceCut >= 16_000 * 20 ? end - 4_800 : nil)   // no pause in 20 s: cut anyway
                guard let cut, cut > self.pieceCut + 16_000 * 4 else { continue }
                let samples = ring.copy(from: self.pieceCut, to: cut).samples
                let hints = VocabularyHints(terms: self.allHints, context: "Names you may hear: " + self.allHints.prefix(40).joined(separator: ", ") + ".")
                let context = self.pieceTexts.last.map { String($0.suffix(200)) }
                let terms = VocabularyHints(terms: hints.terms, context: [hints.context, context.map { "Previous words: " + $0 }].compactMap { $0 }.joined(separator: " "))
                do {
                    let t = try await qwen.transcribe(samples, hints: terms)
                    self.pieceTexts.append(t.text.trimmingCharacters(in: .whitespacesAndNewlines))
                    self.pieceCut = cut
                } catch {
                    self.pieceFailed = true
                    return
                }
            }
        }
    }

    /// Stops piecewise transcription (waits for a piece in progress). Nil = no pieces: transcribe the whole capture.
    private func finishPieces() async -> (texts: [String], cut: Int64)? {
        piecesStop = true
        await pieceTask?.value
        pieceTask = nil
        guard !pieceFailed, !pieceTexts.isEmpty, pieceCut > captureStart else { return nil }
        return (pieceTexts, pieceCut)
    }

    /// The quietest 250 ms in the window (a pause between words), if it is clearly quieter than speech.
    nonisolated static func quietPoint(_ window: (startIndex: Int64, samples: [Float]), base: Int64) -> Int64? {
        let s = window.samples, frame = 4_000
        guard s.count >= frame * 2 else { return nil }
        var rms: [(Int, Float)] = []
        var i = 0
        while i + frame <= s.count {
            var sum: Float = 0
            for j in i..<(i + frame) { sum += s[j] * s[j] }
            rms.append((i, (sum / Float(frame)).squareRoot()))
            i += frame / 2
        }
        guard let quiet = rms.min(by: { $0.1 < $1.1 }), let loud = rms.map(\.1).max(), loud > 0 else { return nil }
        guard quiet.1 < max(0.004, loud * 0.15) else { return nil }
        return window.startIndex + Int64(quiet.0 + frame / 2)
    }

    private func qwenTranscript(deadline: Duration, until end: Int64? = nil, language: String? = nil, from start: Int64? = nil) async -> Transcript? {
        guard let qwen else { return nil }
        let ring = engine.ring
        let begin = start ?? captureStart
        // Longer than the ring holds (very long dictation): Apple's live text is complete, Qwen's would be cut.
        guard begin >= ring.startIndex else { return nil }
        let samples = ring.copy(from: begin, to: min(end ?? ring.endIndex, ring.endIndex)).samples
        guard samples.count > (start == nil ? 8_000 : 3_200) else { return nil }   // too short: keep Apple's text
        let terms = allHints
        let noContext = ProcessInfo.processInfo.environment["OMI_QWEN_NOCONTEXT"] == "1"
        let hints = VocabularyHints(terms: noContext ? Array(terms.prefix(20)) : terms,
                                    context: noContext ? nil : "Names you may hear: " + terms.prefix(40).joined(separator: ", ") + ".")
        let t0 = Date()
        let t = await withDeadline(deadline) { try? await qwen.transcribe(samples, hints: hints, language: language) }
        if ProcessInfo.processInfo.environment["OMI_TTS_LOG"] == "1" {
            print("QWEN \(samples.count / 16)ms audio in \(Int(Date().timeIntervalSince(t0) * 1000))ms terms=\(terms.count) ok=\(t != nil)"); fflush(stdout)
        }
        guard let t, !t.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return t
    }

    /// Laptop/external speakers: the echo-cancelled mic is transcribed while Omi talks; two or more words that
    /// aren't in Omi's own reply mean the owner is talking over it.

    /// Voice detected over Omi's speech: interrupt and listen, starting the capture 0.8 s back (the detector needs
    /// ~0.3 s of voice before it fires).
    private func interruptByVoice() {
        guard isSpeaking else { return }
        let debug = ProcessInfo.processInfo.environment["OMI_TTS_LOG"] == "1"
        if OutputRoute.current() == .headphones {
            // No echo possible: stop at once and listen.
            if debug { print("BARGE voice -> listen"); fflush(stdout) }
            Log.event(.audio, "barge_in_voice")
            interruptAndListen(prefill: "", lookback: 0.8)
            echoTrimPending = true
            return
        }
        // Speakers: drop Omi's voice right away (feels heard), stop only once it's confirmed to be the owner:
        // Voice ID on the last moment of audio, or the duplex recognizer hearing new words (see startDuplex).
        if debug { print("BARGE voice -> duck, confirming"); fflush(stdout) }
        Log.event(.audio, "barge_in_duck")
        duckForBargeIn()
        bargeConfirmTask?.cancel()
        bargeConfirmTask = Task { [weak self] in
            guard let self, let vid = self.voiceID, await vid.isEnrolled else { return }
            for _ in 0..<8 {   // up to ~1.2 s
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, self.ducked, self.isSpeaking else { return }
                if await self.isOwnerSpeaking(lastSeconds: 0.8) {
                    if debug { print("BARGE confirmed by voice -> listen"); fflush(stdout) }
                    Log.event(.audio, "barge_in_voice")
                    self.interruptAndListen(prefill: "", lookback: 1.2)
                    self.echoTrimPending = true
                    return
                }
            }
        }
    }

    /// The owner talked over Omi: stop the voice (and an unfinished turn) and listen.
    private func interruptAndListen(prefill: String, lookback: Double = 0.3) {
        guard isSpeaking || mode == .thinking else { return }
        stopDuplex()
        stopSpeaking()
        // Cancel the whole reply, not only its voice: a reply still streaming would otherwise speak again and,
        // when it ends, reset the new listening turn to idle.
        if let t = turnTask { t.cancel(); turnTask = nil; Task { await runtime?.cancel() } }
        if mode == .thinking { mode = .idle }
        if mode == .listening { return }
        inFollowUp = false
        panel.model.followUp = false
        beginListening(prefill: prefill, lookback: lookback)
    }

    enum OwnerVerdict { case proceed, ignore }

    /// Strict check: true only when Voice ID is enrolled and scores this audio as the owner.
    func isOwnerSpeaking(lastSeconds: Double) async -> Bool {
        guard let voiceID, await voiceID.isEnrolled else { return false }
        let ring = engine.ring
        let end = ring.endIndex
        let samples = ring.copy(from: max(ring.startIndex, end - Int64(lastSeconds * 16_000)), to: end).samples
        let r = await voiceID.verify(samples, mic: Self.currentMicKind())
        return r.isOwner && r.reason == .scored
    }

    /// Builds a Voice ID check over recent audio (wake) or the whole captured utterance (turns). nil = no check.
    func ownerCheck(lastSeconds: Double = 2.5, fromCapture: Bool = false) -> (@Sendable () async -> OwnerVerdict)? {
        guard let voiceID else { return nil }
        let ring = engine.ring
        let end = ring.endIndex
        let start = fromCapture ? max(captureStart, ring.startIndex) : max(ring.startIndex, end - Int64(lastSeconds * 16_000))
        let mic: MicKind = Self.currentMicKind()
        return {
            let samples = ring.copy(from: start, to: end).samples
            let result = await voiceID.verify(samples, mic: mic)
            switch VoiceIDPolicy.onWake(result) {
            case .ignore: return .ignore
            default: return .proceed
            }
        }
    }

    static func currentMicKind() -> MicKind {
        switch AudioDevices.defaultInputDevice()?.transport {
        case .builtIn?: .builtIn
        case .bluetooth?, .bluetoothLE?: .bluetooth
        case .usb?: .wired
        default: .unknown
        }
    }

    // MARK: Voice ID enrollment (onboarding / Settings)

    /// Records one enrollment phrase: waits for speech, stops after ~0.8 s of silence (max 7 s). Returns 16 kHz samples.
    func recordPhrase() async -> [Float] {
        prepareAudio()
        let ring = engine.ring, processor = self.processor
        let start = ring.endIndex
        var model = EnergySpeechModel(frameSize: 512)
        var heard = false, quiet = 0, total = 0
        for await f in await processor.frames(size: 512, from: start) {
            total += 512
            let p = f.samples.withUnsafeBufferPointer { model.probability($0) }
            if p > 0.6 { heard = true; quiet = 0 } else if heard { quiet += 512 }
            if (heard && quiet >= 13_000) || total >= 7 * 16_000 { break }
        }
        return ring.copy(from: max(start, ring.startIndex), to: ring.endIndex).samples
    }

    private func stopSpeaking() {
        if isSpeaking { lastSpokeAt = Date() }
        panel.model.speaking = false
        restoreFromDuck()
        bargeTask?.cancel(); bargeTask = nil
        duplexTask?.cancel(); duplexTask = nil
        speakTask?.cancel(); speakTask = nil
        isSpeaking = false
        if let speech { Task { await speech.stop(fadeMs: 60) } }
    }

    // MARK: Omi (Option tap / wake phrase)

    func toggleOmi() {
        guard featuresAllowed() else { onBlocked?(); return }
        if micClosed { openMic { [weak self] in self?.toggleOmi() }; return }
        if mode == .idle { Telemetry.record("feature_used", ["feature": "talk_key"]) }
        if mode == .thinking || (isSpeaking && mode == .idle) { interruptAndListen(prefill: ""); return }
        if inFollowUp, (finalText + interimText).trimmingCharacters(in: .whitespaces).isEmpty { endConversation(); return }
        switch mode {
        case .idle: beginListening(prefill: "")
        case .listening where !(finalText + interimText).trimmingCharacters(in: .whitespaces).isEmpty: endOfTurn()
        default: cancelAll()
        }
    }

    /// `lookback`: seconds of audio before now that belong to this turn (the wake phrase and words said with it).
    func beginListening(prefill: String, lookback: Double = 0.3) {
        guard mode == .idle else { return }
        echoTrimPending = false
        refreshVocabulary()
        speculatedText = ""
        stopWakeListening()
        refreshWorld()
        mode = .listening
        finalText = prefill
        interimText = ""
        panel.model.state = .listening(final: prefill, interim: "")
        panel.show()
        panel.reposition()
        openSessionIfNeeded()
        duck()
        Task { await runtime?.prewarm() }
        if let speech { Task { await speech.refreshVoices() } }   // picks up newly downloaded Premium voices
        startFeeding(lookback: lookback) { [weak self] p in self?.onPartial(p, dictation: false) }
        // Talk-over: those words were heard before this capture; Qwen's text continues after them.
        capturePrefix = lookback < 1 ? prefill : ""
        armSilenceTimer(seconds: prefill.isEmpty ? 6 : 2.5)
    }

    private func onPartial(_ p: AppleLiveTranscriber.Partial, dictation: Bool) {
        if p.isFinal { finalText = [finalText, p.text].filter { !$0.isEmpty }.joined(separator: " "); interimText = "" }
        else { interimText = p.text }
        lastPartialAt = Date()
        // Words only count as "still talking" when the owner's own voice was just heard (background talk that
        // Apple also transcribes must not keep a turn open).
        if let quiet = voiceClock.silenceSeconds(), quiet < 1.0 { lastWordsAt = Date() }
        if inFollowUp, !dictation, !novelWords(finalText + " " + interimText).isEmpty {
            panel.model.followUp = false   // they started talking: switch to the live words view
        }
        if dictation {
            capsule.model.preview = (finalText + " " + interimText).trimmingCharacters(in: .whitespaces)
            capsule.relayout()
        } else {
            panel.model.state = .listening(final: finalText, interim: interimText)
            panel.reposition()
            armSilenceTimer(seconds: 1.8)   // backstop; the endpoint loop normally ends the turn first
        }
    }

    private func armSilenceTimer(seconds: Double) {
        silenceTimer?.cancel()
        silenceTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            if self.confirmListening {
                if (self.finalText + self.interimText).trimmingCharacters(in: .whitespaces).isEmpty { self.stopConfirmListening() } else { self.endOfTurn() }
                return
            }
            guard self.mode == .listening else { return }
            // Still talking (the recognizer is just slow): never cut the owner off. But steady room noise (music, other
            // people) with no new words for 3 s, or a 30 s turn, ends it.
            if let quiet = self.voiceClock.silenceSeconds(), quiet < 0.8,
               Date().timeIntervalSince(self.lastWordsAt) < 3, Date().timeIntervalSince(self.turnStartedAt) < 30 {
                self.armSilenceTimer(seconds: 0.8); return
            }
            let said = (self.finalText + " " + self.interimText).trimmingCharacters(in: .whitespaces)
            if said.isEmpty && self.voiceClock.voicedMs() < 350 { if self.inFollowUp { self.endConversation() } else { self.cancelAll() } } else { self.endOfTurn() }
        }
    }

    private func endOfTurn() {
        if confirmListening { handleConfirmAnswer(); return }
        guard mode == .listening else { return }
        silenceTimer?.cancel()
        endpointTask?.cancel()
        let wasFollowUp = inFollowUp
        inFollowUp = false
        panel.model.followUp = false
        guard !(finalText + interimText).trimmingCharacters(in: .whitespaces).isEmpty || voiceClock.voicedMs() >= 350 else {
            if wasFollowUp { endConversation() } else { cancelAll() }
            return
        }
        mode = .thinking
        let live = self.live
        let endedAt = Date()
        // Same engine as dictation: Qwen on the whole captured utterance (usually already done at the first pause).
        let voicedMs = voiceClock.voicedMs()
        let qwenFinal = takeFinalTranscript()
        // Voice ID runs alongside the transcript instead of after it.
        let ownerVerdict: Task<OwnerVerdict, Never>? = (voiceID != nil ? ownerCheck(fromCapture: true) : nil).map { check in Task { await check() } }
        let samplesForLab = voiceLabEnabled() ? engine.ring.copy(from: max(captureStart, engine.ring.startIndex), to: engine.ring.endIndex).samples : []
        Task { [weak self] in
            // Flush Apple's last words (it lags speech by ~0.4 s), but never wait long; skip if it already caught up.
            let caughtUp = await MainActor.run { [weak self] in (self?.voiceClock.silenceSeconds() ?? 0) > 0.5 && Date().timeIntervalSince(self?.lastPartialAt ?? .distantPast) > 0.3 }
            if !caughtUp { _ = await withDeadline(.milliseconds(200)) { await live.finish(); return true } }
            await Task.yield(); await Task.yield()
            guard let self else { return }
            let apple = (self.finalText + " " + self.interimText).trimmingCharacters(in: .whitespacesAndNewlines)
            // Wait for Qwen at most 1.2 s when the live text already has a real sentence; otherwise its full budget.
            let liveWords = apple.split(separator: " ").count
            let quickRule = liveWords >= 1 && liveWords <= 8 ? await Self.quickRules.value?.match(apple) != nil : false
            let q: Transcript?
            if quickRule, let qwenFinal {
                // An instant command: act on it now; Qwen still wins if it's ready within 250 ms.
                q = await withDeadline(.milliseconds(250)) { await qwenFinal.value }
                if q == nil { Log.event(.perf, "qwen_final_rule_skip", ["words": .int(Int64(liveWords))]) }
            } else if liveWords >= 3, let qwenFinal {
                q = await withDeadline(.milliseconds(1_200)) { await qwenFinal.value }
                if q == nil { Log.event(.perf, "qwen_final_capped", ["words": .int(Int64(liveWords))]) }
            } else {
                q = await qwenFinal?.value
            }
            let qwenText = q.map { DictationCleanup.clean($0.text, codeMode: false) } ?? ""
            var said = self.finalWords(apple: apple, qwen: qwenText, voicedMs: voicedMs, stripWake: false)
            // A turn that began while or right after Omi spoke may be Omi's own voice: trim its words off the
            // front, and if it's mostly Omi's words, it isn't the owner at all: drop it and keep listening.
            // Only turns that began while Omi was still talking (talk-over), never normal follow-ups (they start
            // 0.7 s after Omi finishes, when "send it" in reply to "Send it?" is a real answer).
            let nearSpeech = self.echoTrimPending || self.turnStartedAt.timeIntervalSince(self.lastSpokeAt) < 0.3
            self.echoTrimPending = false
            if nearSpeech {
                let share = self.echoShare(said)
                if share >= 0.7, said.split(separator: " ").count >= 3 {
                    Log.event(.audio, "turn_echo_discarded", ["share": .int(Int64(share * 100))])
                    if ProcessInfo.processInfo.environment["OMI_TTS_LOG"] == "1" { print("ECHO discarded (\(Int(share * 100))%): \(said)"); fflush(stdout) }
                    self.bargeStrictness = min(3, self.bargeStrictness + 1)
                    self.stopFeeding()
                    self.mode = .idle
                    self.beginFollowUp()
                    return
                }
                said = self.trimLeadingEcho(said)
            }
            let finalMs = Int(Date().timeIntervalSince(endedAt) * 1000)
            if ProcessInfo.processInfo.environment["OMI_TTS_LOG"] == "1" { print("HEARD final_ms=\(finalMs)\n  apple: \(apple)\n  qwen:  \(qwenText)\n  final: \(said)"); fflush(stdout) }
            Log.event(.perf, "turn_transcript", ["final_ms": .int(Int64(finalMs)), "qwen": .bool(!qwenText.isEmpty), "apple_empty": .bool(apple.isEmpty)])
            if !samplesForLab.isEmpty { VoiceLab.save(samples: samplesForLab, apple: apple, qwen: qwenText, final: said, finalMs: finalMs) }
            self.stopFeeding()
            if ProcessInfo.processInfo.environment["OMI_HEAR_ONLY"] == "1" { self.mode = .idle; self.endConversation(); return }
            guard !said.isEmpty else {
                self.mode = .idle
                if wasFollowUp { self.beginFollowUp() } else { self.cancelAll() }
                return
            }
            if ProblemReporter.isReportPhrase(said) {
                self.mode = .idle
                self.onReport?(said)
                self.endConversation(say: "Got it, I saved a report so this gets fixed.")
                return
            }
            if let hit = self.spotter.spot(said), !hit.remainder.isEmpty { said = hit.remainder }
            // Follow-ups: Omi's own voice (echo) never becomes a turn; one stray word needs Voice ID or a yes/no.
            if wasFollowUp {
                let novel = self.novelWords(said)
                let enrolled = await self.voiceID?.isEnrolled ?? false
                let shortOK = Self.shortAnswers.contains(said.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)))
                if novel.isEmpty || (novel.count < 2 && !shortOK && !enrolled) {
                    self.mode = .idle
                    self.beginFollowUp()
                    return
                }
            }
            let closing = Self.closingPhrase(said)
            if closing.close { self.mode = .idle; self.endConversation(say: closing.reply); return }
            // Voice ID on the whole utterance: someone else talking in the room is ignored.
            if let ownerVerdict, await ownerVerdict.value == .ignore {
                Log.app.info("voiceid: utterance ignored (not the owner)")
                self.mode = .idle
                if wasFollowUp { self.beginFollowUp() } else { self.cancelAll() }
                return
            }
            self.panel.model.state = .thinking(said: said)
            self.run(said, source: .voice)
        }
    }

    /// Settings changed: voices, speed, wake word apply right away.
    func applySettings(_ snapshot: SettingsSnapshot) {
        defer { applyListeningPolicy() }
        LabsTools.apply(enabled: Self.enabledLabs(snapshot))
        inserter.pasteDelayMs = max(30, min(snapshot.pasteDelayMs, 500))
        applyEchoCancellation(snapshot.echoCancellation)
        if let voiceID { let strict = VoiceIDStrictness(onlyMyVoice: snapshot.voiceIDEnabled); Task { await voiceID.setStrictness(strict) } }
        EarconPlayerShared.volume = Float(snapshot.earconVolume)
        spotter.plainOmiEnabled = snapshot.wakePlainEnabled
        assistantName = snapshot.assistantDisplayName
        if let wakeModel {
            var c = wakeModel.configuration
            c.heyEnabled = snapshot.wakeHeyEnabled
            c.omiEnabled = snapshot.wakePlainEnabled
            c.heySensitivity = Float(snapshot.wakeHeySensitivity)
            c.omiSensitivity = Float(snapshot.wakePlainSensitivity)
            wakeModel.configuration = c
        }
        if let runtime { let quiet = snapshot.quietMode; Task { await runtime.setQuietMode(quiet) } }
        if let speech { let c = Self.speechConfiguration(snapshot); Task { await speech.update(configuration: c) } }
        let rate = Float(snapshot.voiceRate + speechRateOffset)
        Task { @AudioActor [engine] in engine.speechRate = rate }
        let wake = snapshot.wakeHeyEnabled || snapshot.wakePlainEnabled
        if wake != wakeEnabled {
            wakeEnabled = wake
            if wake { startWakeListening() } else { stopWakeListening() }
        }
    }

    /// Settings ▶ button: a short line in the chosen voice ("" = automatic).
    func previewVoice(id: String, hinglish: Bool) {
        prepareAudio()
        guard let setup = speechSetup else { return }
        let name = settingsSnapshot().ownerName.split(separator: " ").first.map(String.init) ?? ""
        let line = hinglish ? VoiceCatalog.hindiPreviewLine : "Hi \(name), it's \(assistantName). This is how I'll sound."
        stopSpeaking()
        Task {
            let speech = await setup.value
            await speech.stop(fadeMs: 30)
            _ = await speech.speak(line, language: hinglish ? .hindi : .english, voice: id.isEmpty ? nil : VoiceID(id)).outcome()
        }
    }

    /// Mac went to sleep: stop listening cleanly. On wake: rebuild audio (devices may have changed) and resume.
    func systemWillSleep() {
        cancelAll()
        stopWakeListening()
        Task { @AudioActor [engine] in engine.stop() }
        audioReady = false
    }

    func systemDidWake() {
        micClosed = false
        Task { @AudioActor [engine] in
            let ok = (try? engine.start()) != nil
            await MainActor.run { [weak self] in
                self?.audioReady = ok
                if ok, self?.wakeEnabled == true { self?.startWakeListening() }
            }
        }
    }

    /// Audio engine + voice without wake listening (onboarding previews and enrollment, before setup finishes).
    func prepareAudio() {
        if !audioStarted {
            audioStarted = true
            let autoEC = settingsSnapshot().echoCancellation
            Task { @AudioActor [engine] in
                engine.autoEchoCancellation = autoEC
                let ok = (try? engine.start()) != nil
                await MainActor.run { [weak self] in self?.audioReady = ok; if !ok { self?.audioStarted = false } }
            }
        }
        setUpSpeech()
    }

    /// Debug (OMI_QWEN_PROBE): load Qwen in the signed app and transcribe a file of 16 kHz Float32 samples.
    func probeASR(rawFile: String) {
        guard let qwen else { print("QWEN no model"); fflush(stdout); return }
        let assistantName = self.assistantName
        Task.detached {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: rawFile))
                let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                let t0 = Date()
                let t = try await qwen.transcribe(samples, hints: VocabularyHints(terms: [assistantName]))
                print("QWEN \(Int(Date().timeIntervalSince(t0) * 1000)) ms [\(t.language)] \(t.text) | \(t.romanized)")
            } catch { print("QWEN error \(error)") }
            fflush(stdout)
        }
    }

    private static var lastFiller = ""
    static func nextFiller(hindi: Bool) -> String {
        let pool = hindi ? ["हाँ,", "ठीक है,", "अच्छा,", "एक सेकंड,"] : ["Okay,", "Sure,", "Got it,", "Hmm,", "Right,", "One sec,"]
        var pick = pool.randomElement() ?? pool[0]
        if pick == lastFiller { pick = pool.first { $0 != lastFiller } ?? pick }
        lastFiller = pick
        return pick
    }

    /// A one-line notice spoken when Omi is free (timers, meeting prompts).
    func speakNotice(_ text: String) {
        if micClosed { openMic { [weak self] in self?.speakNotice(text) }; return }
        guard mode == .idle, !isSpeaking, !inCall(), let setup = speechSetup else { return }
        isSpeaking = true
        let lang = Self.spokenLanguage(for: text)
        speakTask = Task { [weak self] in
            _ = await setup.value.speak(Self.speakable(text), language: lang).outcome()
            self?.isSpeaking = false
        }
    }

    /// Test hook (OMI_INJECT_AUDIO=<16 kHz float32 raw file>): 1.5 s after Omi starts talking, feeds that audio into
    /// the microphone ring in real time, exactly as if the owner spoke over Omi. Used to test interruption.
    /// Test hook (OMI_LISTEN_AUDIO=<16 kHz float32 raw file>): opens a turn as if ⌥ was tapped and feeds the clip
    /// as the owner's words, so recognition and endpointing can be measured without a microphone.
    func listenTestAudioIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["OMI_LISTEN_AUDIO"],
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        TestAudioFeed.shared.arm()   // the real mic is replaced by silence + this clip, in real time
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4))
            self?.toggleOmi()
            try? await Task.sleep(for: .milliseconds(400))
            print("LISTEN inject \(samples.count) samples"); fflush(stdout)
            TestAudioFeed.shared.enqueue(samples)
        }
    }

    func injectTestAudioIfRequested() {
        // OMI_BARGE_AUDIO: real-time feed (mic replaced by silence) and the clip spoken 1.5 s after Omi starts talking.
        if let path = ProcessInfo.processInfo.environment["OMI_BARGE_AUDIO"],
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            TestAudioFeed.shared.arm()
            Task.detached {
                try? await Task.sleep(for: .milliseconds(1_500))
                print("BARGE inject \(samples.count) samples"); fflush(stdout)
                TestAudioFeed.shared.enqueue(samples)
            }
            return
        }
        guard let path = ProcessInfo.processInfo.environment["OMI_INJECT_AUDIO"],
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        let ring = engine.ring
        Task.detached {
            try? await Task.sleep(for: .milliseconds(1_500))
            print("INJECT start \(samples.count) samples"); fflush(stdout)
            // One contiguous block, so live mic samples can't interleave inside the phrase.
            let padded = [Float](repeating: 0, count: 3_200) + samples + [Float](repeating: 0, count: 8_000)
            padded.withUnsafeBufferPointer { ring.write($0) }
        }
    }

    /// Debug: run a request as if spoken (OMI_ASK_VOICE).
    func submitAsVoice(_ text: String) {
        stopWakeListening(); openSessionIfNeeded(); run(text, source: .voice)
    }

    func submitTyped(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        guard featuresAllowed() else { onBlocked?(); return }
        Telemetry.record("feature_used", ["feature": "typed"])
        stopFeeding()
        stopWakeListening()
        openSessionIfNeeded()
        run(text, source: .typed)
    }

    /// The reply was cut while speaking `heard`: what's left after it (the whole reply when it can't be placed).
    static func remainder(of full: String, after heard: String) -> String {
        let h = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return full }
        // The heard part ends mid-sentence: restart from that sentence, so the rest makes sense.
        guard let r = full.range(of: h, options: [.caseInsensitive, .diacriticInsensitive]) else { return full }
        let before = full[..<r.upperBound]
        let sentenceStart = before.lastIndex(where: { ".!?".contains($0) }).map { full.index(after: $0) } ?? full.startIndex
        return String(full[sentenceStart...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Omi was talked over: keep the reply so "go on" and "say that again" work.
    func noteCut(heard: String) {
        guard !replyInProgress.isEmpty else { return }
        cutReply = (replyInProgress, heard, Date())
    }

    static func isCopyLastDictation(_ said: String) -> Bool {
        let t = said.lowercased()
        return ["last dictation", "last transcript", "previous dictation", "previous transcript"].contains { t.contains($0) }
            && ["copy", "paste", "give", "again"].contains { t.contains($0) }
    }

    /// Instant commands answered without the AI: repeat the last reply, go on after an interruption, speak
    /// slower/faster/louder/softer, undo the last dictation.
    enum InstantCommand: Equatable { case repeatLast, resume, slower, faster, louder, softer, undoDictation }

    static func instantCommand(_ said: String) -> InstantCommand? {
        let t = said.lowercased().trimmingCharacters(in: CharacterSet.punctuationCharacters.union(.whitespaces))
        let words = t.split(separator: " ").count
        guard words <= 6 else { return nil }
        if ["say that again", "say it again", "repeat that", "repeat", "come again", "what did you say", "phir se bolo",
            "dobara bolo", "fir se bolo", "ek baar aur bolo", "sorry what"].contains(where: { t == $0 || t.hasSuffix($0) }) { return .repeatLast }
        if ["speak slower", "talk slower", "slower please", "slow down", "dheere bolo", "aaram se bolo"].contains(where: { t.contains($0) }) { return .slower }
        if ["speak faster", "talk faster", "faster please", "jaldi bolo", "speed up"].contains(where: { t.contains($0) }) { return .faster }
        let resumes = ["go on", "carry on", "keep going", "continue", "you were saying", "aage bolo", "haan bolo", "bolte raho"]
        let fillers = ["", "okay ", "ok ", "yes ", "yeah ", "haan ", "sorry ", "please "]
        if resumes.contains(where: { r in fillers.contains { t == $0 + r || t == $0 + r + " please" } }) { return .resume }
        if ["speak louder", "talk louder", "louder please", "speak up", "can't hear you", "cant hear you", "zor se bolo"]
            .contains(where: { t.contains($0) }) { return .louder }
        if ["speak softer", "speak softly", "talk softer", "quieter please", "too loud", "not so loud"].contains(where: { t.contains($0) }) {
            return .softer
        }
        if ["undo that dictation", "undo the dictation", "undo last dictation", "undo dictation", "delete what i dictated"].contains(where: { t.contains($0) }) {
            return .undoDictation
        }
        return nil
    }

    private func runInstant(_ cmd: InstantCommand) {
        mode = .idle
        switch cmd {
        case .repeatLast:
            // After talking over Omi, "say that again" means the reply that was cut.
            if let cut = cutReply, cut.at > lastSpokenReplyAt, !cut.full.isEmpty {
                endConversation(say: Self.speakable(cut.full))
            } else {
                endConversation(say: lastSpokenReply.isEmpty ? "I haven't said anything yet." : Self.speakable(lastSpokenReply))
            }
        case .resume:
            guard let cut = cutReply else { return }
            cutReply = nil
            let rest = Self.remainder(of: cut.full, after: cut.heard)
            endConversation(say: rest.isEmpty ? "That was all I had." : Self.speakable(rest))
        case .louder, .softer:
            let r = SystemTools.changeVolume(by: cmd == .louder ? 15 : -15)
            endConversation(say: r.ok ? (cmd == .louder ? "Louder now." : "Okay, softer.") : "I couldn't change the volume.")
        case .slower, .faster:
            speechRateOffset = max(-0.3, min(0.3, speechRateOffset + (cmd == .slower ? -0.12 : 0.12)))
            let rate = Float(settingsSnapshot().voiceRate + speechRateOffset)
            Task { @AudioActor [engine] in engine.speechRate = rate }
            endConversation(say: cmd == .slower ? "Okay, I'll speak slower." : "Okay, a bit faster.")
        case .undoDictation:
            endConversation(say: undoLastDictation() ? "Undone." : "I can only undo the last dictation in the same app, right after it.")
        }
    }

    private func run(_ said: String, source: InputSource) {
        // "Go on" is instant only right after Omi was talked over; otherwise the agent decides what it means.
        if let cmd = Self.instantCommand(said), cmd != .resume || cutReply.map({ Date().timeIntervalSince($0.at) < 180 }) == true {
            runInstant(cmd); return
        }
        if Self.isCopyLastDictation(said) {
            mode = .idle
            let ok = copyLastDictation()
            endConversation(say: ok ? "Copied your last dictation. Press Command V to paste it." : "There's no dictation yet.")
            return
        }
        guard let runtime else {
            panel.model.state = .permission(title: "Sign in to Nument.", why: "Right-click the menu-bar icon → Sign in to Nument. Dictation still works.")
            mode = .idle
            return
        }
        mode = .thinking
        panel.model.state = .thinking(said: said)
        panel.reposition()
        let live = captureLive()
        stopSpeaking()
        replyWords = []
        replyInProgress = ""
        turnIsVoice = source == .voice
        var voiceOut: AsyncStream<String>.Continuation?
        if source == .voice, replyStyle() == .speakAndShow, let setup = speechSetup {
            let (stream, cont) = AsyncStream.makeStream(of: String.self)
            voiceOut = cont
            isSpeaking = true
            let language = Self.spokenLanguage(for: said)
            speakTask = Task { [weak self] in
                let speech = await setup.value
                self?.panel.model.speaking = true
                self?.injectTestAudioIfRequested()
                _ = await speech.speak(stream, language: language).outcome()
                self?.panel.model.speaking = false
                self?.isSpeaking = false
                self?.stopDuplex()
            }
            startDuplex()
        }
        let watchdogTurn = UUID()
        currentTurnID = watchdogTurn
        runningSteps = 0
        Task { [weak self] in
            let started = ContinuousClock.now
            try? await Task.sleep(for: .seconds(35))
            // A tool step that is running or just reported progress has its own timeout: wait while it works (≤10 min).
            while let s = self, s.currentTurnID == watchdogTurn, s.mode == .thinking, ContinuousClock.now - started < .seconds(600),
                  s.runningSteps > 0 || ContinuousClock.now - s.lastStepActivity < .seconds(35) {
                try? await Task.sleep(for: .seconds(5))
            }
            guard let self, self.currentTurnID == watchdogTurn, self.mode == .thinking else { return }
            Log.app.error("watchdog: turn took too long, resetting")
            self.turnTask?.cancel()
            Task { await self.runtime?.cancel() }
            self.stopSpeaking()
            self.mode = .idle
            self.panel.model.state = .problem(title: "That took too long, so I stopped. Try again?", detail: "", options: ["Try again"])
            self.panel.model.onOption = { [weak self] _ in self?.run(said, source: source) }
        }
        // Natural acknowledgement: if the real answer isn't speaking within ~0.7 s, say a short "Okay," first so
        // the owner never sits in silence. Varied, and skipped entirely when the answer comes quickly. When a step
        // is already running by then, the line is about that step ("Checking your calendar.") instead.
        firstStepTool = nil
        if let out = voiceOut {
            let hindi = Self.spokenLanguage(for: said) != .english
            let turnID = currentTurnID
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(700))
                guard let self, self.currentTurnID == turnID, self.mode == .thinking, !self.ackSent, !self.pendingConfirm,
                      self.replyInProgress.isEmpty else { return }
                self.ackSent = true
                let line = self.firstStepTool.map { WaitingTalk.line(for: [$0], hindi: hindi) } ?? Self.nextFiller(hindi: hindi)
                out.yield(line + "\n\n")   // paragraph break: spoken right away on its own
            }
        }
        turnTask = Task { [weak self] in
            var spoken = "", display = ""
            var steps: [StepItem] = []
            var tools: [String: String] = [:]   // step id → tool, for the result layer
            var locked = false                  // a Premium card is on screen: the reply is spoken, the card stays
            self?.ackSent = false
            self?.replyCut = false
            defer { voiceOut?.finish() }
            let traceTurn = UUID().uuidString.prefix(8).description, traceStart = ContinuousClock.now
            DevTrace.write(["turn": traceTurn, "ev": "said", "text": said, "ms": 0])
            for await e in await runtime.commitTurn(text: said, source: source, live: live) {
                guard let self else { return }
                let el = ContinuousClock.now - traceStart
                DevTrace.event(e, turn: traceTurn, said: said, ms: Int(el.components.seconds * 1000 + el.components.attoseconds / 1_000_000_000_000_000))
                switch e {
                case .spokenDelta(let t): if spoken.isEmpty { DevTrace.write(["turn": traceTurn, "ev": "firstWords", "ms": Int(el.components.seconds * 1000 + el.components.attoseconds / 1_000_000_000_000_000)]) }; spoken += Self.noDash(t); self.replyInProgress = spoken; voiceOut?.yield(Self.speakable(t)); self.addSpokenWords(t, language: Self.spokenLanguage(for: said)); if !locked { self.panel.model.state = .answer(said: said, reply: spoken, details: display.isEmpty ? nil : display) }
                case .displayDelta(let t): display += Self.noDash(t); if !locked { self.panel.model.state = .answer(said: said, reply: spoken, details: display) }
                case .stepStarted(let s):
                    self.runningSteps += 1; self.lastStepActivity = .now
                    steps.append(StepItem(id: s.id, Self.label(s.tool), .running))
                    tools[s.id] = s.tool
                    if self.firstStepTool == nil { self.firstStepTool = s.tool }
                    // Slow task, nothing said yet: a quick human "on it" so silence doesn't feel broken.
                    if steps.count == 1, spoken.isEmpty, let out = voiceOut {
                        let ackHinglish = Self.spokenLanguage(for: said) == .hinglish
                        Task { [weak self] in
                            try? await Task.sleep(for: .milliseconds(1_600))
                            guard let self, self.mode == .thinking, !self.pendingConfirm, !self.ackSent, self.replyInProgress.isEmpty else { return }
                            self.ackSent = true
                            out.yield(WaitingTalk.line(for: [s.tool], hindi: ackHinglish) + " ")
                        }
                    }
                    if !self.pendingConfirm, !locked { self.panel.model.state = .working(said: said, steps: steps, footer: "") }   // keep the confirm card
                case .stepProgress(let id, let line):
                    self.lastStepActivity = .now
                    if let i = steps.firstIndex(where: { $0.id == id }) { steps[i].text = line }
                    if !self.pendingConfirm, !locked { self.panel.model.state = .working(said: said, steps: steps, footer: "") }
                case .stepFinished(let s):
                    self.runningSteps = max(0, self.runningSteps - 1); self.lastStepActivity = .now
                    if let i = steps.firstIndex(where: { $0.id == s.id }) {
                        steps[i].status = s.status == .done ? .done : (s.status == .failed ? .failed : .warning)
                        if let sum = s.summary { steps[i].text = sum }
                    }
                    if !self.pendingConfirm, !locked { self.panel.model.state = .working(said: said, steps: steps, footer: "") }
                case .confirmationNeeded: break   // PanelConfirmations shows the card
                case .askUser(let q, let options):
                    self.panel.model.state = .choice(question: q, options: options.map { ChoiceOption($0, detail: "") })
                case .unsupported(_, let closest, let message):
                    self.panel.model.state = .unsupported(message: message, alternative: closest)
                case .error(let code, let message):
                    self.onAgentError?(code)
                    let msg = Self.noDash(message)
                    self.panel.model.state = .problem(title: msg, detail: "", options: ["Try again"])
                    self.panel.model.onOption = { [weak self] _ in self?.run(said, source: source) }
                    if spoken.isEmpty { voiceOut?.yield(Self.speakable(msg)) }
                case .nudge(let line): display += (display.isEmpty ? "" : "\n") + line
                case .premiumLocked(let feature):
                    Telemetry.record("premium_locked_hit", ["feature": .string(feature)])
                    locked = true
                    self.onPremiumLocked?(feature)
                case .done(let outcome):
                    let outSpoken = Self.noDash(outcome.spoken), outDisplay = Self.noDash(outcome.display)
                    if self.replyCut, !outSpoken.isEmpty, let speech = self.speech {
                        self.replyCut = false
                        self.isSpeaking = true
                        let lang = Self.spokenLanguage(for: said)
                        self.speakTask = Task { [weak self] in
                            _ = await speech.speak(Self.speakable(outSpoken), language: lang).outcome()
                            self?.isSpeaking = false; self?.lastSpokeAt = Date()
                        }
                    } else if spoken.isEmpty, !outSpoken.isEmpty { voiceOut?.yield(Self.speakable(outSpoken)) }
                    voiceOut?.finish()
                    let full = outSpoken.isEmpty ? spoken : outSpoken
                    if !full.isEmpty { self.lastSpokenReply = full; self.lastSpokenReplyAt = Date() }
                    if locked {
                        // keep the locked card
                    } else if !steps.isEmpty, outcome.status != .failed {
                        self.panel.model.state = .done(summary: outSpoken.isEmpty ? "Done." : outSpoken, steps: steps, undoLabel: nil, cost: nil)
                    } else if !outSpoken.isEmpty {
                        self.panel.model.state = .answer(said: said, reply: outSpoken, details: outDisplay.isEmpty ? nil : outDisplay)
                    }
                    if outcome.status != .failed {
                        self.panel.model.result = Self.result(steps: steps, tools: tools)
                        if self.panel.model.result?.kind == .media { self.loadNowPlaying() }
                    }
                default: break
                }
                self.panel.reposition()
            }
            guard let self, !Task.isCancelled else { return }   // interrupted: the new turn owns the state now
            self.mode = .idle
            if source == .voice { self.followUpAfterReply() } else { self.scheduleAutoClose() }
        }
    }

    /// Waits for Omi to finish speaking, then listens for a follow-up without the wake word.
    private func followUpAfterReply() {
        Task { [weak self] in
            await self?.speakTask?.value
            try? await Task.sleep(for: .milliseconds(700))   // the room's echo of Omi's voice dies out
            guard let self, self.mode == .idle, self.panel.isVisible else { return }
            if case .confirm = self.panel.model.state { return }
            guard self.settingsSnapshot().followUpSeconds > 0 else { self.scheduleAutoClose(); return }
            self.beginFollowUp()
        }
    }

    private func beginFollowUp() {
        guard mode == .idle else { return }
        if ProcessInfo.processInfo.environment["OMI_TTS_MUTE"] == "1" { print("FOLLOWUP listening"); fflush(stdout) }
        stopWakeListening()
        refreshWorld()
        mode = .listening
        inFollowUp = true
        finalText = ""; interimText = ""
        panel.model.followUp = true       // the answer stays on screen with a "listening" footer
        refreshVocabulary()
        Task { await runtime?.prewarm() }
        startFeeding { [weak self] p in self?.onPartial(p, dictation: false) }
        armSilenceTimer(seconds: Double(max(3, settingsSnapshot().followUpSeconds)))
    }

    /// Closes the conversation: panel away, wake word back on, memory session ends after a quiet spell.
    private func endConversation(say goodbye: String? = nil) {
        Task { await runtime?.cancelSpeculation() }
        speculatedText = ""
        if ProcessInfo.processInfo.environment["OMI_TTS_MUTE"] == "1" { print("CONVERSATION closed"); fflush(stdout) }
        silenceTimer?.cancel()
        stopFeeding()
        inFollowUp = false
        panel.model.followUp = false
        mode = .idle
        unduck()
        if let goodbye, let speech, replyStyle() == .speakAndShow {
            panel.model.state = .answer(said: "", reply: goodbye, details: nil)
            Task { [weak self] in
                _ = await speech.speak(goodbye, language: .english).outcome()
            }
            Task { [weak self] in try? await Task.sleep(for: .seconds(1.5)); if self?.mode == .idle { self?.panel.hide() } }
        } else {
            panel.collapse()
        }
        startWakeListening()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(120))
            guard let self, self.mode == .idle, !self.panel.isVisible, self.sessionOpen else { return }
            self.sessionOpen = false
            _ = await self.runtime?.endSession()
        }
    }

    /// "bye", "thanks", "bas"… end the conversation instead of starting a new turn.
    static func closingPhrase(_ said: String) -> (close: Bool, reply: String?) {
        let t = said.lowercased().components(separatedBy: CharacterSet.letters.union(.whitespaces).inverted).joined()
            .replacingOccurrences(of: "omi", with: "").trimmingCharacters(in: .whitespaces)
        let thanks: Set<String> = ["thanks", "thank you", "thanks a lot", "thank you so much", "shukriya", "dhanyavaad", "thanks bye", "ok thanks", "okay thanks", "cool thanks", "great thanks"]
        let bye: Set<String> = ["bye", "ok bye", "okay bye", "bye bye", "good night", "goodnight", "see you", "later", "chalo bye"]
        let quiet: Set<String> = ["no", "nope", "nothing", "never mind", "nevermind", "thats all", "that is all", "thats it", "bas", "bas karo", "stop", "cancel", "nahi", "kuch nahi", "no thanks", "nothing else"]
        if thanks.contains(t) { return (true, "Anytime.") }
        if bye.contains(t) { return (true, "Bye! Call me if you need anything.") }
        if quiet.contains(t) { return (true, nil) }
        return (false, nil)
    }

    /// Follow-up window, then tuck away and resume wake listening.
    private func scheduleAutoClose() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, self.mode == .idle else { return }
            if case .confirm = self.panel.model.state { return }
            self.panel.collapse()
            self.unduck()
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
        stopShiftMonitor()
        meetingASRGate.set(false)
        piecesStop = true; pieceTask?.cancel(); pieceTask = nil
        Task { await runtime?.cancelSpeculation() }
        speculatedText = ""
        unduck()
        stopConfirmListening()
        inFollowUp = false
        panel.model.followUp = false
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
        guard featuresAllowed() || mode == .dictating else { onBlocked?(); return }
        if micClosed { openMic { [weak self] in self?.toggleDictation() }; return }
        if mode == .dictating { finishDictation() } else if mode == .idle { beginDictation() }
    }

    // MARK: Last dictation (paste / copy again)

    private static var historyFile: URL { AppPaths.standard.root.appendingPathComponent("dictations.json") }
    /// Most recent first, at most 200. Stored only on this Mac (owner-only file). Older builds stored plain strings.
    private(set) lazy var dictationEntries: [DictationEntry] = {
        guard let data = try? Data(contentsOf: Self.historyFile) else { return [] }
        if let entries = try? JSONDecoder.iso8601.decode([DictationEntry].self, from: data) { return entries }
        let old = (try? JSONDecoder().decode([String].self, from: data)) ?? []
        return old.map { DictationEntry(text: $0, raw: $0, app: "", at: .distantPast) }
    }()
    var dictationHistory: [String] { dictationEntries.map(\.text) }
    private var dictationStartedAt = Date.distantPast
    /// When and where the last dictation was typed (for "undo last dictation").
    private(set) var lastInsert: (at: Date, bundleID: String?)?

    private func remember(dictation text: String, raw: String = "", app: String = "") {
        dictationEntries.removeAll { $0.text == text }
        dictationEntries.insert(DictationEntry(text: text, raw: raw.isEmpty ? text : raw, app: app, at: Date()), at: 0)
        if dictationEntries.count > 200 { dictationEntries.removeLast(dictationEntries.count - 200) }
        lastInsert = (Date(), dictationTarget)
        if let data = try? JSONEncoder.iso8601.encode(dictationEntries) {
            try? data.write(to: Self.historyFile, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.historyFile.path)
        }
        onDictationsChanged?()
    }

    /// The app window's Dictations page refreshes on this.
    var onDictationsChanged: (() -> Void)?

    func deleteDictation(at date: Date) {
        dictationEntries.removeAll { $0.at == date }
        if let data = try? JSONEncoder.iso8601.encode(dictationEntries) { try? data.write(to: Self.historyFile, options: [.atomic]) }
        onDictationsChanged?()
    }

    /// Undo the last dictation: ⌘Z in the same app, within 2 minutes. Returns false when it can't safely undo.
    @discardableResult
    func undoLastDictation() -> Bool {
        guard let last = lastInsert, Date().timeIntervalSince(last.at) < 120,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier == last.bundleID else { return false }
        lastInsert = nil
        TextInserter.sendUndo()
        return true
    }

    var lastDictation: String? { dictationHistory.first }

    /// Copies the last dictation to the clipboard.
    @discardableResult
    func copyLastDictation() -> Bool {
        guard let text = lastDictation else { return false }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        return true
    }

    /// Double-tap of the dictation key: drop the dictation that the first tap just started and paste the last one.
    func pasteLastDictationFromDoubleTap() -> Bool {
        guard mode == .dictating, Date().timeIntervalSince(dictationStartedAt) < 0.6, let text = lastDictation else { return false }
        stopFeeding()
        Task { [live] in await live.stop() }
        mode = .idle
        capsule.model.phase = .inserted
        capsule.model.preview = ""
        let target = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        Task { [weak self] in
            guard let self else { return }
            do { try await self.inserter.insert(text, bundleID: target) } catch {
                self.copyLastDictation()
                self.capsule.model.phase = .failed("Copied instead, press ⌘V")
            }
            self.capsule.relayout()
            self.capsule.hide(after: 0.8)
            self.unduck()
            self.startWakeListening()
        }
        return true
    }

    private func beginDictation() {
        dictationStartedAt = Date()
        stopWakeListening()
        mode = .dictating
        finalText = ""; interimText = ""
        dictationTarget = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        meetingASRGate.set(true)
        if let polisher { Task { await polisher.prewarm() } }
        dictationWindowTitle = WordLearner.frontWindowTitle()
        // Voice edits: text selected when dictation starts can be rewritten by instruction ("make it formal").
        let selected = LiveContextCapture.selectedText()
        editSelection = selected.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 } == true ? selected : nil
        capsule.model.phase = .listening
        capsule.model.preview = ""
        capsule.show()
        duck()
        polishThisOne = false
        capsule.model.badge = editSelection == nil ? nil : "Say how to change it"
        startShiftMonitor()
        startFeeding { [weak self] p in self?.onPartial(p, dictation: true) }
        // After startFeeding: it sets this dictation's captureStart. Started before, pieces began at the previous
        // dictation's start and glued its words onto this one.
        startPieces()
    }

    /// Tap Shift while dictating: this dictation comes out Polished (shown on the capsule).
    private func startShiftMonitor() {
        stopShiftMonitor()
        shiftMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] e in
            guard e.keyCode == 56 || e.keyCode == 60, e.modifierFlags.contains(.shift) else { return }
            MainActor.assumeIsolated {
                guard let self, self.mode == .dictating else { return }
                self.polishThisOne.toggle()
                self.capsule.model.badge = self.polishThisOne ? "Polished" : nil
                self.capsule.relayout()
            }
        }
    }

    private func stopShiftMonitor() {
        if let m = shiftMonitor { NSEvent.removeMonitor(m) }
        shiftMonitor = nil
    }

    private func finishDictation() {
        stopShiftMonitor()
        capsule.model.phase = .finishing; capsule.relayout()
        Task { [weak self] in
            guard let self else { return }
            let stoppedAt = Date()
            await self.live.finish()
            self.feedTask?.cancel()
            self.levelTask?.cancel()
            let apple = (self.finalText + " " + self.interimText).trimmingCharacters(in: .whitespaces)
            let settings = self.polishSettings()
            let level: DictationLevel = self.polishThisOne ? .polished : settings.level
            let prefs = (enabled: level != .fast, script: settings.script)
            var polishMs = 0, polished = false
            let style = DictationStyle.forApp(bundleID: self.dictationTarget, windowTitle: self.dictationWindowTitle)
            let appName = NSWorkspace.shared.frontmostApplication?.localizedName ?? "a text field"
            let learned = self.wordLearner?.store
            let vocabulary = Array((learned?.vocabulary ?? []).prefix(25)) + self.allHints
            // Qwen takes ~0.1 s per second of audio on M1: allow for long dictations (cap 8 s), else Apple's text.
            let seconds = Double(self.engine.ring.endIndex - self.captureStart) / 16_000
            let budget = min(8.0, max(2.5, seconds * 0.11))
            let asrStart = Date()
            let usedPieces = await self.finishPieces()
            var q: Transcript?
            if !apple.isEmpty {
                if let done = usedPieces {
                    // Most of it was transcribed while the owner talked: only the tail is left.
                    let tail = await self.qwenTranscript(deadline: .milliseconds(Int(max(2.5, budget * 0.4) * 1000)), from: done.cut)
                    let joined = (done.texts + [tail?.text ?? ""]).filter { !$0.isEmpty }.joined(separator: " ")
                    q = joined.isEmpty ? nil : Transcript(text: joined, romanized: Hinglish.romanize(joined),
                                                          language: SpokenLanguage.classify(text: joined, detected: ""),
                                                          durationMs: Int(seconds * 1000), engine: "qwen-pieces")
                } else {
                    q = await self.qwenTranscript(deadline: .milliseconds(Int(budget * 1000)))
                }
            }
            // Hinglish heard as English: Apple's live text has clear Hindi words but Qwen wrote English. Re-run in Hindi.
            if usedPieces == nil, let first = q, first.language == .english,
               [.hinglish, .hindi].contains(SpokenLanguage.classify(text: apple, detected: "")),
               let hi = await self.qwenTranscript(deadline: .milliseconds(Int(budget * 1000)), language: "hi") {
                q = hi
            }
            let asrMs = Int(Date().timeIntervalSince(asrStart) * 1000)
            let codeMode = style == .code && DictationCleanup.looksLikeCommand(q?.text ?? apple)
            let fix: (String) -> String = { t in
                let snapped = VocabularySnapper(terms: vocabulary).snap(t)
                return learned?.apply(snapped) ?? snapped
            }
            var text: String
            if let q, q.language == .english || prefs.script != .roman {
                // Qwen's words; Devanagari kept when the owner wants it.
                text = fix(DictationCleanup.clean(q.text, codeMode: codeMode))
                if prefs.enabled, let polisher = self.polisher, DictationPolisher.worthPolishing(text, style: style, level: level) {
                    let t0 = Date()
                    if let out = await polisher.polish(text, style: style, appName: appName, script: prefs.script, vocabulary: vocabulary,
                                                       level: level, tone: settings.tone) { text = out; polished = true }
                    polishMs = Int(Date().timeIntervalSince(t0) * 1000)
                }
            } else if let q, level == .fast {
                // Fast: no AI call. Devanagari becomes Roman Hinglish on the Mac.
                text = fix(DictationCleanup.clean(Hinglish.romanize(q.text), codeMode: codeMode))
            } else if let q, let polisher = self.polisher,
                      let roman = await polisher.polish(fix(q.text), style: style, appName: appName,
                                                        script: .roman, vocabulary: vocabulary, level: level, tone: settings.tone),
                      !roman.unicodeScalars.contains(where: { (0x0900...0x097F).contains($0.value) }) {
                // Hindi/Hinglish wanted in Roman: the polish step transliterates Qwen's Devanagari properly.
                text = roman
            } else {
                // Apple's live text is already Roman Hinglish.
                text = fix(DictationCleanup.clean(apple, codeMode: codeMode))
                if prefs.enabled, let polisher = self.polisher, DictationPolisher.worthPolishing(text, style: style, level: level) {
                    let t0 = Date()
                    if let out = await polisher.polish(text, style: style, appName: appName, script: prefs.script, vocabulary: vocabulary,
                                                       level: level, tone: settings.tone) { text = out; polished = true }
                    polishMs = Int(Date().timeIntervalSince(t0) * 1000)
                }
            }
            // Learned fixes win over anything the polish step re-spelled.
            if let learned { text = learned.apply(text) }
            let raw = q?.text ?? apple
            // Voice edit: the words were an instruction about the selected text, so the rewrite replaces the selection.
            var edited = false
            if let selection = self.editSelection, VoiceEdit.isInstruction(raw) || VoiceEdit.isInstruction(text) {
                self.capsule.model.badge = "Changing it"; self.capsule.relayout()
                let instruction = text.isEmpty ? raw : text
                if let polisher = self.polisher,
                   let out = await polisher.edit(selection: selection, instruction: instruction, appName: appName) {
                    text = out; edited = true
                } else {
                    // Never type the instruction over their text.
                    self.editSelection = nil
                    self.mode = .idle
                    self.meetingASRGate.set(false)
                    self.capsule.model.phase = .failed("Couldn\u{2019}t change it. Try again."); self.capsule.relayout()
                    self.capsule.hide(after: 1.6)
                    self.unduck()
                    self.startWakeListening()
                    Telemetry.record("voice_edit", ["status": "failed", "app": .string(self.dictationTarget ?? "-")])
                    return
                }
            }
            self.editSelection = nil
            // Latency after the owner stopped talking: speech to text, AI polish, total (p50/p90 come from these lines).
            Log.event(.perf, "dictation_timing", ["asr_ms": .int(Int64(asrMs)), "polish_ms": .int(Int64(polishMs)),
                                                  "total_ms": .int(Int64(Date().timeIntervalSince(stoppedAt) * 1000)),
                                                  "polished": .bool(polished), "style": .identifier(style.rawValue),
                                                  "level": .identifier(level.rawValue),
                                                  "words": .int(Int64(text.split(whereSeparator: \.isWhitespace).count))])
            self.mode = .idle
            self.meetingASRGate.set(false)
            guard !text.isEmpty else { self.capsule.hide(); self.startWakeListening(); return }
            do {
                try await self.inserter.insert(text, bundleID: self.dictationTarget)
                self.capsule.model.phase = .inserted; self.capsule.relayout()
                if edited {
                    Telemetry.record("voice_edit", ["status": "inserted", "app": .string(self.dictationTarget ?? "-")])
                } else {
                    self.remember(dictation: text, raw: raw, app: appName)
                    self.wordLearner?.watch(inserted: text, bundleID: self.dictationTarget)
                }
                // Analytics: counts and the app only, never the dictated text.
                Telemetry.record("dictation", ["words": .int(text.split(whereSeparator: \.isWhitespace).count),
                                               "app": .string(self.dictationTarget ?? "-"),
                                               "ms": .int(Int(Date().timeIntervalSince(self.dictationStartedAt) * 1000)),
                                               "status": "inserted"])
            } catch {
                Telemetry.record("dictation", ["words": .int(text.split(whereSeparator: \.isWhitespace).count),
                                               "app": .string(self.dictationTarget ?? "-"), "status": "failed"])
                self.capsule.model.phase = .failed(TextInserter.isSecureInputOn ? "Can't type into password fields" : "Turn on Accessibility for Nument"); self.capsule.relayout()
            }
            self.capsule.hide(after: 0.6)
            self.unduck()
            self.startWakeListening()
        }
    }

    // MARK: Audio feeding

    private func startFeeding(lookback: Double = 0.3, _ onPartial: @escaping @MainActor (AppleLiveTranscriber.Partial) -> Void) {
        stopFeeding()
        captureStart = max(engine.ring.startIndex, engine.ring.preRollIndex(milliseconds: Int(lookback * 1000), before: engine.ring.endIndex))
        capturePrefix = ""
        earlyFinal?.task.cancel(); earlyFinal = nil
        lastWordsAt = Date(); lastEarlyText = ""; turnStartedAt = Date()
        if let qwen { Task { try? await qwen.prewarm() } }   // dictation and conversation both end on Qwen
        _ = Self.quickRules   // built once, off the turn's critical path
        let processor = self.processor, live = self.live, hints = self.allHints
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
        // Endpointing (Step 7): energy VAD marks when the voice stops; the turn ends ~0.6 s later.
        voiceClock.reset()
        let clock = voiceClock
        vadTask?.cancel()
        vadTask = Task {
            var model = EnergySpeechModel(frameSize: 512)
            // The owner speaks close to the mic; a video or people across the room are much quieter. The first second
            // of voice sets the owner's level, and only voice near it counts (so background talk never extends a turn).
            var gate = OwnerLevelGate()
            for await f in await processor.frames(size: 512) {
                if Task.isCancelled { return }
                let p = f.samples.withUnsafeBufferPointer { model.probability($0) }
                guard p > 0.6 else { continue }
                let r = OwnerLevelGate.rms(f.samples)
                if ProcessInfo.processInfo.environment["OMI_VAD_LOG"] == "1" { print(String(format: "VAD rms=%.3f", r)) }
                if gate.isOwner(rms: r) {
                    clock.mark(ms: 32, endSample: f.startIndex + Int64(f.samples.count))
                }
            }
        }
        endpointTask?.cancel()
        endpointTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(80))
                guard let self, self.mode == .listening || self.confirmListening else { continue }
                let text = (self.finalText + " " + self.interimText).trimmingCharacters(in: .whitespaces)
                // The voice decides, not the recognizer: speech Apple missed still ends the turn (Qwen hears it).
                guard !text.isEmpty || clock.voicedMs() >= 350, let quietFor = clock.silenceSeconds() else { continue }
                // At the first short pause: start Qwen's final pass (so it's ready at the end of the turn) and
                // think early on what's been said (chat turns only; no actions).
                if quietFor >= 0.2, self.mode == .listening, !self.confirmListening {
                    self.startEarlyFinal(voiceEnd: clock.voiceEnd())
                    // Think early on Apple's words, run through the same pipeline as the final transcript; Qwen's early
                    // pass replaces them if it hears something different (the request restarts only when words differ).
                    // Only on a real pause with words that stopped changing, at least 3 words, and at most every
                    // 0.7 s: each restart cancels a paid request (and too many cancels looked like provider failures).
                    let stable = Date().timeIntervalSince(self.lastPartialAt) >= 0.25
                    let wordCount = text.split(separator: " ").count
                    if !text.isEmpty, self.lastEarlyText.isEmpty, stable, quietFor >= 0.35, wordCount >= 3,
                       Date().timeIntervalSince(self.lastSpeculationAt) >= 0.7 {
                        let words = self.finalWords(apple: text, qwen: "", voicedMs: 1_000)
                        if !words.isEmpty, words != self.speculatedText {
                            self.lastSpeculationAt = Date()
                            self.speculatedText = words
                            let live = self.captureLive()
                            Task { await self.runtime?.prepareTurn(text: words, live: live) }
                        }
                    }
                }
                let needed = Self.endpointSilence(for: text)
                if quietFor >= needed, Date().timeIntervalSince(self.lastPartialAt) >= 0.15 {
                    if self.mode == .listening, !self.confirmListening { self.speechEndedAt = ContinuousClock.now - .seconds(quietFor) }
                    self.endOfTurn(); return
                }
            }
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

    /// Starts Qwen on the audio up to `voiceEnd` (+ a little tail) unless that pass is already running.
    private func startEarlyFinal(voiceEnd: Int64) {
        guard qwen != nil, mode == .listening, voiceEnd > 0 else { return }
        if let e = earlyFinal, e.voiceEnd == voiceEnd { return }
        earlyFinal?.task.cancel()
        let end = voiceEnd + 4_800   // 0.3 s tail: the last syllable's release
        let task = Task { [weak self] () -> Transcript? in
            let t = await self?.qwenTranscript(deadline: .seconds(4), until: end)
            if let text = t?.text, let self, text != self.lastEarlyText {
                self.lastEarlyText = text; self.lastWordsAt = Date()
                // Think early on exactly what the final transcript will be if the owner stops here.
                let words = self.finalWords(apple: "", qwen: DictationCleanup.clean(text, codeMode: false), voicedMs: 1_000)
                if self.mode == .listening, !self.confirmListening, !words.isEmpty, words != self.speculatedText {
                    self.speculatedText = words
                    let live = self.captureLive()   // the same front app / selection the turn will see
                    Task { await self.runtime?.prepareTurn(text: words, live: live) }
                }
            }
            return t
        }
        earlyFinal = (voiceEnd, task)
    }

    /// The early pass if no voice came after it; otherwise a fresh pass over everything heard.
    private func takeFinalTranscript() -> Task<Transcript?, Never>? {
        guard qwen != nil else { return nil }
        let debug = ProcessInfo.processInfo.environment["OMI_TTS_LOG"] == "1"
        if let e = earlyFinal, e.voiceEnd == voiceClock.voiceEnd() { earlyFinal = nil; if debug { print("FINAL reuse early") }; return e.task }
        if debug { print("FINAL fresh (early=\(earlyFinal != nil))") }
        earlyFinal?.task.cancel(); earlyFinal = nil
        // Up to where the owner's voice ended (+ the last syllable), not the room noise after it.
        let voiceEnd = voiceClock.voiceEnd()
        let end: Int64? = voiceEnd > captureStart ? voiceEnd + 4_800 : nil
        let seconds = Double((end ?? engine.ring.endIndex) - captureStart) / 16_000
        let budget = min(4.0, max(1.5, seconds * 0.15))
        return Task { [weak self] in await self?.qwenTranscript(deadline: .milliseconds(Int(budget * 1000)), until: end) }
    }

    /// The transcript pipeline shared by the early (speculative) pass and the end of the turn, so both produce the
    /// same words and the early request can be reused.
    private func finalWords(apple: String, qwen: String, voicedMs: Int, stripWake: Bool = true) -> String {
        var said = Self.chooseTranscript(apple: apple, qwen: qwen, prefix: capturePrefix, voicedMs: voicedMs)
        said = VocabularySnapper(terms: allHints).snap(Self.fixNames(said))
        if stripWake, let hit = spotter.spot(said), !hit.remainder.isEmpty { said = hit.remainder }
        return said
    }

    /// Silence that ends a turn: short after a finished sentence, patient after "and / to / matlab…", never mid-word.
    static func endpointSilence(for text: String) -> Double {
        let last = PhraseSpotter.normalize(text).last ?? ""
        if holdWords.contains(last) { return 1.4 }
        if text.hasSuffix("?") { return 0.5 }
        if text.hasSuffix(".") || text.hasSuffix("!") || text.hasSuffix("।") { return 0.6 }
        return 0.75
    }

    /// Qwen (dictation's engine) wins; Apple's live text is the fallback. A lone word from barely any voice is noise.
    static func chooseTranscript(apple: String, qwen: String, prefix: String, voicedMs: Int) -> String {
        var best = qwen.isEmpty ? apple : qwen
        if apple.isEmpty, voicedMs < 500, best.split(separator: " ").count <= 1 { best = "" }
        let p = prefix.trimmingCharacters(in: .whitespaces)
        if !p.isEmpty, !best.lowercased().hasPrefix(p.lowercased()) { best = [p, best].filter { !$0.isEmpty }.joined(separator: " ") }
        return best.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Well-known mishearings of the names Omi is asked about most.
    static func fixNames(_ text: String) -> String {
        var t = text
        let fixes: [(String, String)] = [
            ("\\bcloud code\\b", "Claude Code"), ("\\bclod code\\b", "Claude Code"), ("\\bcloud chat\\b", "Claude chat"),
            ("\\bcloud desktop\\b", "Claude desktop"), ("\\bcloud app\\b", "Claude app"),
            ("\\bgit hub\\b", "GitHub"), ("\\bget hub\\b", "GitHub"), ("\\bgithub\\b", "GitHub"),
            ("\\bhey,? me\\b", "Hey Omi"), ("\\bopen code\\b", "OpenCode"), ("\\bco ?decks\\b", "Codex"),
        ]
        for (pattern, value) in fixes {
            t = t.replacingOccurrences(of: pattern, with: value, options: [.regularExpression, .caseInsensitive])
        }
        return t
    }

    private func stopFeeding() {
        earlyFinal?.task.cancel(); earlyFinal = nil
        vadTask?.cancel(); vadTask = nil
        endpointTask?.cancel(); endpointTask = nil
        feedTask?.cancel(); feedTask = nil
        levelTask?.cancel(); levelTask = nil
        Task { [live] in await live.stop() }
    }

    // MARK: Wake phrase (v1: spotting over on-device live transcription)

    /// Wake fired (transcript spotter or trained model): checks, then ting + listen.
    private func wakeFired(remainder: String) {
        guard mode == .idle, featuresAllowed() else { return }
        Telemetry.record("feature_used", ["feature": "wake_word", "trained": .bool(activeWakeModel != nil)])
        stopWakeListening()
        EarconPlayerShared.play()
        beginListening(prefill: remainder, lookback: remainder.isEmpty ? 0.3 : 4.0)
    }

    func startWakeListening() {
        guard wakeEnabled, wakeTask == nil, mode == .idle, !micClosed, featuresAllowed() else { return }
        guard listening.decide() == .listening || panel.isVisible else { return }
        // Trained detector (Omi only): ~1% CPU on 80 ms frames. Voice ID still decides whether it's the owner.
        if let model = activeWakeModel, modelWakeTask == nil {
            model.reset()
            let processor = self.processor
            modelWakeTask = Task { [weak self] in
                for await f in await processor.frames(size: AudioFormat.wakeFrameSize) {
                    if Task.isCancelled { return }
                    guard model.process(f) != nil else { continue }
                    if await MainActor.run(body: { self?.isSpeaking == true || self?.inCall() == true || self?.mode != .idle }) { continue }
                    if let check = await MainActor.run(body: { self?.ownerCheck(lastSeconds: 2.0) }), await check() == .ignore { continue }
                    await MainActor.run { self?.wakeFired(remainder: "") }
                    return
                }
            }
        }
        let processor = self.processor, wl = self.wakeListener, spotter = self.spotter
        let wakeHints = PhraseSpotter.wakePhrases(for: assistantName)
        wakeTask = Task { [weak self] in
            guard let partials = try? await wl.start(hints: wakeHints) else { return }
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
                    if await MainActor.run(body: { self?.isSpeaking == true || self?.inCall() == true }) { continue }   // own voice / in a call
                    if let check = await MainActor.run(body: { self?.ownerCheck(lastSeconds: 2.5) }), await check() == .ignore { continue }
                    feeder.cancel()
                    await MainActor.run { self?.wakeFired(remainder: hit.remainder) }
                    return
                }
            }
            feeder.cancel()
        }
    }

    func stopWakeListening() {
        wakeTask?.cancel()
        wakeTask = nil
        modelWakeTask?.cancel()
        modelWakeTask = nil
        Task { [wakeListener] in await wakeListener.stop() }
    }

    /// Owner preference: no em dashes anywhere on screen or in speech.
    static func noDash(_ s: String) -> String {
        s.replacingOccurrences(of: " — ", with: ", ").replacingOccurrences(of: " – ", with: ", ")
            .replacingOccurrences(of: "—", with: ", ").replacingOccurrences(of: "–", with: "-")
    }

    /// A live result layer for the panel when a finished step produced one (music for now).
    static func result(steps: [StepItem], tools: [String: String]) -> PanelResult? {
        guard let step = steps.last(where: { tools[$0.id] == "spotify.control" && $0.status == .done }) else { return nil }
        let text = step.text.lowercased()
        guard !(text.contains("pause") || text.contains("stopp")) else { return nil }
        return PanelResult(kind: .media, title: step.text, subtitle: "Spotify", chip: "Now playing", playing: true,
                           actions: [CardInfo.Action(id: "next", label: "Next")], appBundleID: "com.spotify.client")
    }

    /// Fills the music result with the real track, artist and album art from Spotify.
    private func loadNowPlaying() {
        Task { [weak self] in
            let script = "tell application \"Spotify\" to return (artwork url of current track) & \"||\" & (name of current track) & \"||\" & (artist of current track)"
            let out = await Task.detached { () -> String in
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-e", script]
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = FileHandle.nullDevice
                guard (try? p.run()) != nil else { return "" }
                p.waitUntilExit()
                return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            }.value
            let parts = out.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "||")
            guard parts.count == 3, let self, var r = self.panel.model.result, r.kind == .media else { return }
            r.artworkURL = URL(string: parts[0])
            if !parts[1].isEmpty { r.title = parts[1] }
            if !parts[2].isEmpty { r.subtitle = parts[2] }
            self.panel.model.result = r
        }
    }

    static func label(_ tool: String) -> String {
        let map = ["system.set_volume": "Changing volume", "apps.open": "Opening the app", "files.find": "Searching files",
                   "shell.run": "Running a command", "spotify.control": "Controlling Spotify", "gmail.inbox_summary": "Reading your inbox",
                   "calendar.agenda": "Checking your calendar", "memory.search": "Remembering"]
        return map[tool] ?? tool.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: ".", with: ": ")
    }
}


/// Bridges agent confirmations to the panel's confirm card (Send ⏎ / Cancel / Edit).
@MainActor
final class PanelConfirmations: ConfirmationHandler, @unchecked Sendable {
    weak var panel: PanelController?
    private var pending: CheckedContinuation<ConfirmationDecision, Never>?

    nonisolated func confirm(_ preview: ActionPreview) async -> ConfirmationDecision {
        // The runtime cancels this call when its confirmation timeout fires: close the card instead of leaving it up.
        await withTaskCancellationHandler {
            await show(preview)
        } onCancel: {
            Task { @MainActor [weak self] in self?.expire(preview.id) }
        }
    }

    private var pendingID: String?
    private var expiredID: String?

    /// Cards waiting for the one on screen (a background task can ask while the owner answers another).
    private var queue: [(preview: ActionPreview, cont: CheckedContinuation<ConfirmationDecision, Never>)] = []

    private nonisolated func show(_ preview: ActionPreview) async -> ConfirmationDecision {
        await withCheckedContinuation { cont in
            Task { @MainActor in
                if self.expiredID == preview.id { self.expiredID = nil; cont.resume(returning: .timeout); return }   // timed out before showing
                if self.pending != nil {
                    self.queue.append((preview, cont))
                    return
                }
                self.present(preview, cont)
            }
        }
    }

    private func present(_ preview: ActionPreview, _ cont: CheckedContinuation<ConfirmationDecision, Never>) {
        pending = cont
        pendingID = preview.id
        guard let panel else { cont.resume(returning: .rejected); pending = nil; pendingID = nil; return }
        let body = preview.fields.first { $0.label.lowercased().contains("message") || $0.label.lowercased().contains("body") }?.value ?? ""
        let fields = preview.fields.filter { $0.value != body }.map { ($0.label, $0.value) }
        panel.model.state = .confirm(ConfirmInfo(badge: "\(preview.title) · needs OK", question: preview.spokenPrompt,
                                                 fields: fields, bodyText: body.isEmpty ? preview.warnings.joined(separator: "\n") : body,
                                                 primary: "Go ahead", critical: preview.requiresStrongAuth))
        panel.model.onPrimary = { [weak self] in self?.resolve(.approved(edited: nil, by: .key)) }
        panel.model.onCancel = { [weak self] in self?.resolve(.rejected) }
        panel.show()
        panel.reposition()
        onShow?(preview.spokenPrompt)
    }

    /// Voice hook: speak the question and listen for yes / no.
    var onShow: (@MainActor (String) -> Void)?
    var onResolved: (@MainActor () -> Void)?

    func resolve(_ d: ConfirmationDecision) {
        guard let p = pending else { return }
        pending = nil
        pendingID = nil
        p.resume(returning: d)
        onResolved?()
        if !queue.isEmpty {
            let next = queue.removeFirst()
            present(next.preview, next.cont)
        }
    }
    func cancelPending() { resolve(.rejected) }

    /// No answer in time: stop listening and take the card down (the reply that follows says it wasn't done).
    func expire(_ id: String) {
        if let i = queue.firstIndex(where: { $0.preview.id == id }) {
            queue.remove(at: i).cont.resume(returning: .timeout)
            return
        }
        guard pending != nil, pendingID == id else { expiredID = id; return }
        resolve(.timeout)
        if pending == nil, case .confirm = panel?.model.state {
            panel?.model.state = .problem(title: "No answer, so I didn't go ahead.", detail: "", options: [])
        }
    }
}

/// Plays the wake "ting" from the bundled earcons.
@MainActor
enum EarconPlayerShared {
    private static var sound: NSSound? = {
        Bundle.main.url(forResource: "wake", withExtension: "caf", subdirectory: "Earcons").flatMap { NSSound(contentsOf: $0, byReference: true) }
    }()
    static var volume: Float = 0.6
    static func play() { sound?.stop(); sound?.volume = volume; sound?.play() }
}

extension VoiceCoordinator {
    /// Front app, window and selection now, plus the latest "what's open" lines (never waits for them).
    func captureLive() -> LiveContext {
        var live = LiveContextCapture.capture()
        live.world = worldLines.full
        live.worldBrief = worldLines.brief
        return live
    }

    /// Starts a background refresh of what's open; the lines land before the owner finishes speaking.
    func refreshWorld() {
        guard let world, worldRefresh == nil else { return }
        worldRefresh = Task { [weak self] in
            let snap = await world.snapshot()
            guard let self else { return }
            self.worldLines = (snap.lines(), snap.lines(compact: true))
            self.worldRefresh = nil
        }
    }
}

/// Frontmost app, window title and selection, captured before the panel appears (Step 22.1).
@MainActor
enum LiveContextCapture {
    /// The focused field's selected text (nil when nothing is selected or Accessibility is off).
    static func selectedText() -> String? {
        guard AXIsProcessTrusted() else { return nil }
        var focused: CFTypeRef?
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.1)
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success, let f = focused
        else { return nil }
        let element = unsafeDowncast(f, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(element, 0.1)
        var sel: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &sel)
        guard let s = sel as? String, !s.isEmpty, s.count <= VoiceEdit.maxSelection else { return nil }
        return s
    }

    static func capture() -> LiveContext {
        var ctx = LiveContext()
        let app = NSWorkspace.shared.frontmostApplication
        ctx.frontmostApp = app?.localizedName
        if let pid = app?.processIdentifier, AXIsProcessTrusted() {
            let ax = AXUIElementCreateApplication(pid)
            // A busy app can hold an accessibility call for seconds (6 s default): never let it stall a turn.
            AXUIElementSetMessagingTimeout(ax, 0.1)
            var win: CFTypeRef?
            if AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &win) == .success, let w = win {
                var t: CFTypeRef?
                let window = unsafeDowncast(w, to: AXUIElement.self)
                AXUIElementSetMessagingTimeout(window, 0.1)
                AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &t)
                ctx.windowTitle = t as? String
            }
            var focused: CFTypeRef?
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, 0.1)
            if AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success, let f = focused {
                var sel: CFTypeRef?
                let element = unsafeDowncast(f, to: AXUIElement.self)
                AXUIElementSetMessagingTimeout(element, 0.1)
                AXUIElementCopyAttributeValue(element, kAXSelectedTextAttribute as CFString, &sel)
                if let s = sel as? String, !s.isEmpty { ctx.selection = String(s.prefix(2_000)) }
            }
        }
        return ctx
    }
}

/// Learns the owner's speaking level from the first second of voice in a turn; quieter voice (under 45% of it) is background.
struct OwnerLevelGate {
    private var learned: [Float] = []
    private var level: Float = 0
    static let learnFrames = 30   // ≈ 1 s of 32 ms frames

    static func rms(_ x: [Float]) -> Float {
        guard !x.isEmpty else { return 0 }
        var sum: Float = 0
        for v in x { sum += v * v }
        return (sum / Float(x.count)).squareRoot()
    }

    mutating func isOwner(rms: Float) -> Bool {
        if learned.count < Self.learnFrames {
            learned.append(rms)
            let sorted = learned.sorted()
            level = sorted[sorted.count * 3 / 4]
            return true
        }
        if rms > level { level = level * 0.9 + rms * 0.1 }   // the owner got louder
        return rms >= level * 0.45
    }
}

/// Last time the VAD heard a voice (written from the audio task, read by the endpoint loop).
final class VoiceClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last: Date?
    private var voiced = 0
    private var end: Int64 = 0
    func reset() { lock.lock(); last = nil; voiced = 0; end = 0; lock.unlock() }
    func mark() { lock.lock(); last = Date(); lock.unlock() }
    /// One voiced frame of `ms` ending at ring index `endSample`.
    func mark(ms: Int, endSample: Int64) { lock.lock(); last = Date(); voiced += ms; end = endSample; lock.unlock() }
    /// Milliseconds of voice heard since `reset()`.
    func voicedMs() -> Int { lock.lock(); defer { lock.unlock() }; return voiced }
    /// Ring index where the last voiced frame ended (0 before any voice).
    func voiceEnd() -> Int64 { lock.lock(); defer { lock.unlock() }; return end }
    /// Seconds since the voice stopped; nil if no voice yet.
    func silenceSeconds() -> Double? { lock.lock(); defer { lock.unlock() }; return last.map { Date().timeIntervalSince($0) } }
}

/// One dictation in `dictations.json`.
struct DictationEntry: Codable, Sendable, Equatable {
    var text: String
    var raw: String
    var app: String
    var at: Date
}

extension JSONDecoder {
    static var iso8601: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}

extension JSONEncoder {
    static var iso8601: JSONEncoder { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }
}
