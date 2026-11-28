import AppKit
import OmiASR
import OmiAudio
import OmiAX
import OmiBridge
import OmiFoundation
import OmiLLM
import OmiMemory
import OmiPrivacy
import OmiStore
import OmiTools
import Synchronization

/// Meeting chunk ASR on Apple's on-device transcriber (one short session per VAD chunk).
struct AppleChunkTranscriber: MeetingTranscriber {
    func transcribe(_ samples: [Float], stream: MeetingStream) async throws -> String {
        let t = AppleLiveTranscriber()
        let partials = try await t.start()
        let collect = Task { () -> String in
            var finals: [String] = [], last = ""
            for await p in partials {
                if p.isFinal { finals.append(p.text); last = "" } else { last = p.text }
            }
            return (finals + [last]).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        await t.feed(samples)
        await t.finish()
        return await collect.value
    }
}

/// Qwen3-ASR for meeting chunks (better with Hinglish and names), Apple when Qwen is missing, busy with a
/// dictation, or slow. Dictation always wins: a chunk never makes the owner wait.
struct HybridChunkTranscriber: MeetingTranscriber {
    let qwen: QwenGGUF?
    let dictating: MeetingASRGate
    let apple = AppleChunkTranscriber()
    let hints: @Sendable () -> [String]

    func transcribe(_ samples: [Float], stream: MeetingStream) async throws -> String {
        if let qwen, !dictating.isBusy, samples.count >= 8_000 {
            let h = hints()
            let terms = VocabularyHints(terms: Array(h.prefix(40)), context: h.isEmpty ? nil : "Names you may hear: " + h.prefix(30).joined(separator: ", ") + ".")
            let budget = Duration.milliseconds(max(3_000, samples.count / 16 * 2 / 10 + 2_000))
            if let t = await withDeadline(budget, { try? await qwen.transcribe(samples, hints: terms) }) {
                let text = t.romanized.isEmpty ? t.text : t.romanized
                if !text.trimmingCharacters(in: .whitespaces).isEmpty { return text }
            }
        }
        return try await apple.transcribe(samples, stream: stream)
    }
}

/// Set while a dictation is running (meeting chunks then use Apple's transcriber).
final class MeetingASRGate: Sendable {
    private let busy = Mutex(false)
    var isBusy: Bool { busy.withLock { $0 } }
    func set(_ v: Bool) { busy.withLock { $0 = v } }
}

/// Meeting notes (implementation.md Step 25, Nument 1.1): no extension needed.
/// - Detects a call from which app is using the mic (Zoom, Teams, Meet in any browser, Slack huddles, FaceTime…),
///   asks "Take notes?", records the mic ("You") and the call app's audio ("Others"), shows a live transcript and
///   rolling notes, notices when the call ends, then writes the summary with action items.
/// - The Chrome extension's Meet signals still work (speaker names); a manual start covers in-person meetings.
@MainActor
final class MeetingCoordinator {
    enum Answer { case yes, no, always }

    let store: MeetingStore
    let qa: MeetingQA?
    private let bridge: BridgeServer?
    private let timeline: ActivityRecorder
    private let micRing: AudioRingBuffer
    private let recorder: MeetingRecorder
    private let pipeline: MeetingNotesPipeline?
    private var tap: ProcessAudioTap?
    private var processors: [AudioProcessingActor] = []
    private var activeCode: String?
    private var detector = MeetingDetectorState()
    private var detectorTimer: Timer?
    private var detectedApp: MeetingApp?
    private var declinedApp: MeetingApp?
    private var rollingTask: Task<Void, Never>?
    private var rolledSegments = 0
    private var seenSegments = 0

    /// A call is on (whether or not notes are being taken).
    private(set) var callActive = false
    /// The meeting being recorded now.
    private(set) var liveMeetingID: String?
    private(set) var liveStartedAt: Date?
    private(set) var liveTitle: String?
    /// Rolling notes while the meeting runs (at most 5 lines).
    private(set) var liveNotes: [String] = []
    private(set) var summarizing: Set<String> = []

    var mode: () -> MeetingsMode = { .ask }
    /// Apps the owner said "Always" for (platform keys).
    var alwaysApps: () -> Set<String> = { [] }
    var rememberAlways: (String) -> Void = { _ in }
    /// Asks "Take notes for <app>?".
    var ask: (_ appName: String) async -> Answer = { _ in .no }
    var notify: (_ text: String) -> Void = { _ in }
    /// Keep the mic open while recording (the wake-word policy would otherwise close it in a call).
    var holdMic: (Bool) -> Void = { _ in }
    /// Notes are ready: offer to add the owner's own action items as reminders.
    var offerReminders: (_ items: [String]) -> Void = { _ in }
    /// Something the app window shows changed (live segment, notes, finished meeting).
    var onChange: () -> Void = {}
    /// Notes started (open the live transcript) / notes are written (open them).
    var onStarted: (_ meetingID: String) -> Void = { _ in }
    var onNotesReady: (_ meetingID: String) -> Void = { _ in }

    init(database: OmiDatabase, memory: MemoryStore, bridge: BridgeServer?, timeline: ActivityRecorder, micRing: AudioRingBuffer,
         llm: LLMClient?, transcriber: any MeetingTranscriber = AppleChunkTranscriber()) {
        let store = MeetingStore(database)
        self.store = store
        self.bridge = bridge
        self.timeline = timeline
        self.micRing = micRing
        recorder = MeetingRecorder(store: store, transcriber: transcriber)
        pipeline = llm.map { MeetingNotesPipeline(store: store, summarizer: MeetingSummarizer(llm: $0, masker: Masker(entities: [])), memory: memory) }
        qa = llm.map { MeetingQA(store: store, llm: $0) }
        // Anything left from a crashed recording is dropped (temp audio never outlives a call).
        _ = MeetingTempFiles().removeAll()
    }

    // MARK: Call detection (any app, no extension)

    func startDetecting() {
        guard detectorTimer == nil else { return }
        detectorTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func poll() {
        let me = ProcessInfo.processInfo.processIdentifier
        var active: [MeetingApp] = []
        var browserChecked: [String: Bool] = [:]
        for p in AudioProcesses.list() where p.isRunningInput && p.pid != me {
            guard let bundle = p.bundleID, let app = MeetingApps.identify(bundleID: bundle), !active.contains(app) else { continue }
            if app.isBrowser {
                guard let owner = MeetingApps.windowOwner(for: app) else { continue }
                let isCall = browserChecked[owner] ?? Self.browserHasCallWindow(owner)
                browserChecked[owner] = isCall
                if !isCall { continue }
            }
            active.append(app)
        }
        callActive = !active.isEmpty || activeCode != nil
        guard let event = detector.update(active: active, now: Date()) else { return }
        switch event {
        case .started(let app): Task { await self.callStarted(app) }
        case .ended(let app): Task { await self.callEnded(app) }
        }
    }

    static func browserHasCallWindow(_ bundleID: String) -> Bool {
        guard let app = AXNode.app(bundleID: bundleID) else { return false }
        let windows: [AXUIElement] = app.attr(kAXWindowsAttribute as String) ?? []
        return windows.contains { MeetingApps.callService(inWindowTitle: AXNode($0).title ?? "") != nil }
    }

    static func browserCallTitle(_ bundleID: String) -> String? {
        guard let app = AXNode.app(bundleID: bundleID) else { return nil }
        let windows: [AXUIElement] = app.attr(kAXWindowsAttribute as String) ?? []
        for w in windows {
            let t = AXNode(w).title ?? ""
            if let service = MeetingApps.callService(inWindowTitle: t) { return service }
        }
        return nil
    }

    private func callStarted(_ app: MeetingApp) async {
        guard liveMeetingID == nil, mode() != .never else { return }
        var name = app.name
        if app.isBrowser, let owner = MeetingApps.windowOwner(for: app), let service = Self.browserCallTitle(owner) { name = service }
        let always = mode() == .always || alwaysApps().contains(app.platform)
        if !always {
            switch await ask(name) {
            case .no: declinedApp = app; return
            case .always: rememberAlways(app.platform)
            case .yes: break
            }
        }
        detectedApp = app
        await startRecording(title: name, platform: app.isBrowser ? (name == "Google Meet" ? "meet" : "browser") : app.platform,
                             tapPrefixes: app.tapPrefixes)
    }

    private func callEnded(_ app: MeetingApp) async {
        if declinedApp == app { declinedApp = nil }
        guard detectedApp == app else { return }
        detectedApp = nil
        await stopRecording()
    }

    /// Menu: "Start meeting notes" (in person, or an app we don't detect). Mic only.
    func startManual() {
        guard liveMeetingID == nil else { return }
        detector.reset()
        Task { await startRecording(title: "Meeting", platform: "manual", tapPrefixes: []) }
    }

    /// Menu / pill: stop now.
    func stopNow() {
        guard liveMeetingID != nil else { return }
        detectedApp = nil
        activeCode = nil
        detector.reset()
        Task { await stopRecording() }
    }

    var isRecording: Bool { liveMeetingID != nil }

    // MARK: Chrome extension (Meet speaker names)

    func handle(_ event: BridgeEvent) {
        switch event {
        case .connected(let s):
            let kinds: [String] = ["tab.activated", "tab.updated", "meet.call", "meet.speaker"]
            Task { [bridge] in
                _ = try? await bridge?.request("events.subscribe", args: .object(["kinds": .array(kinds.map { .string($0) })]), profile: s.profile.email)
            }
        case .event(_, let kind, let data):
            if kind == "tab.activated" || kind == "tab.updated" {
                if let url = data["url"]?.stringValue { timeline.pageVisited(title: data["title"]?.stringValue, url: url, profile: nil) }
            } else if let signal = MeetSignal(kind: kind, data: data) {
                Task { await self.handle(signal) }
            }
        case .disconnected:
            break
        }
    }

    private func handle(_ signal: MeetSignal) async {
        switch signal {
        case .callStarted(let code, let title, _):
            // The mic detector usually gets there first; the extension only adds the Meet title and speaker names.
            guard liveMeetingID == nil, activeCode == nil, mode() != .never else {
                if let id = liveMeetingID, let title { try? await store.setTitle(id, title); liveTitle = title; onChange() }
                return
            }
            activeCode = code
            let answer: Answer = mode() == .always || alwaysApps().contains("meet") ? .yes : await ask(title ?? "Google Meet")
            if answer == .no { activeCode = nil; return }
            if answer == .always { rememberAlways("meet") }
            await startRecording(title: title ?? "Google Meet", platform: "meet", tapPrefixes: AudioProcesses.chromeBundlePrefixes)
        case .callEnded(let code, _):
            guard activeCode != nil, code.isEmpty || code == activeCode else { return }
            activeCode = nil
            if detectedApp == nil { await stopRecording() }
        case .speaker:
            await recorder.handle(signal)
        }
    }

    // MARK: Recording

    private func startRecording(title: String?, platform: String, tapPrefixes: [String]) async {
        do {
            let id = try await recorder.start(title: title, platform: platform)
            liveMeetingID = id; liveStartedAt = Date(); liveTitle = title; liveNotes = []; rolledSegments = 0; seenSegments = 0
            holdMic(true)
            var others: AsyncStream<AudioFrame>?
            if !tapPrefixes.isEmpty {
                let tap = ProcessAudioTap(configuration: .init(bundleIDPrefixes: tapPrefixes))
                do {
                    try tap.start()
                    self.tap = tap
                    let p = AudioProcessingActor(ring: tap.ring)
                    processors.append(p)
                    others = await p.chunks()
                } catch {
                    Log.app.error("meeting: process tap unavailable, recording your side only")
                }
            }
            let mic = AudioProcessingActor(ring: micRing)
            processors.append(mic)
            await recorder.attach(mic: await mic.chunks(), others: others)
            startRolling()
            onChange()
            notify("Taking notes for \(title ?? "this meeting"). The live transcript is in the Nument window.")
            onStarted(id)
        } catch {
            Log.app.error("meeting: recorder failed to start")
            liveMeetingID = nil
            activeCode = nil
            holdMic(false)
        }
    }

    private func stopRecording() async {
        rollingTask?.cancel(); rollingTask = nil
        tap?.stop(); tap = nil
        for p in processors { await p.finishAll() }
        processors.removeAll()
        holdMic(false)
        let record = try? await recorder.stop()
        liveMeetingID = nil; liveStartedAt = nil
        onChange()
        guard let record else { return }
        guard let pipeline else { notify("Meeting transcript saved."); return }
        notify("Writing your meeting notes…")
        let id = record.id
        summarizing.insert(id); onChange()
        let done = await Task.detached(priority: .utility) { (try? await pipeline.run(meetingID: id)) != nil }.value
        summarizing.remove(id)
        onChange()
        guard done else { notify("Saved the transcript; the notes failed, I'll retry later."); return }
        notify("Meeting notes are ready. Ask me about it, or chat with it in the Nument window.")
        onNotesReady(id)
        if let json = try? await store.meeting(id)?.summaryJSON,
           let notes = try? JSONDecoder().decode(MeetingNotes.self, from: Data(json.utf8)) {
            let mine = notes.yourActionItems.map { item in item.due.map { "\(item.text) (by \($0))" } ?? item.text }
            if !mine.isEmpty { offerReminders(mine) }
        }
    }

    /// Rolling notes every 3 minutes (or sooner after ~40 new lines), from the new lines only.
    private func startRolling() {
        rollingTask?.cancel()
        guard let qa else { return }
        rollingTask = Task { [weak self] in
            var lastRun = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, let id = self.liveMeetingID else { return }
                let segments = (try? await self.store.segments(id)) ?? []
                if segments.count != self.seenSegments { self.seenSegments = segments.count; self.onChange() }   // live transcript
                let fresh = Array(segments.dropFirst(self.rolledSegments))
                guard !fresh.isEmpty, Date().timeIntervalSince(lastRun) >= 180 || fresh.count >= 40 else { continue }
                lastRun = Date()
                if let notes = try? await qa.rollingNotes(previous: self.liveNotes, newSegments: fresh) {
                    self.liveNotes = notes
                    self.rolledSegments = segments.count
                    self.onChange()
                }
            }
        }
    }
}
