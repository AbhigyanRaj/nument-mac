import AppKit
import OmiASR
import OmiAudio
import OmiBridge
import OmiFoundation
import OmiLLM
import OmiMemory
import OmiPrivacy
import OmiStore
import OmiTools

/// Meeting chunk ASR on Apple's on-device transcriber (one short session per VAD chunk).
/// Swapped for Qwen3-ASR when that engine lands (Step 8.3).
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

/// Google Meet notes in the app (implementation.md Step 25): bridge events → recorder (mic + Chrome process tap)
/// → after-call summary → memory episode + your action items as open loops. Also routes Chrome tab events
/// to the activity timeline.
@MainActor
final class MeetingCoordinator {
    let store: MeetingStore
    private let bridge: BridgeServer
    private let timeline: ActivityRecorder
    private let micRing: AudioRingBuffer
    private let recorder: MeetingRecorder
    private let pipeline: MeetingNotesPipeline?
    private var tap: ProcessAudioTap?
    private var processors: [AudioProcessingActor] = []
    private var activeCode: String?
    /// A Meet call is on (whether or not notes are being taken).
    private(set) var callActive = false
    private var declined: Set<String> = []

    var mode: () -> MeetingsMode = { .ask }
    /// Shows a yes/no card; true = take notes.
    var ask: (_ title: String) async -> Bool = { _ in false }
    var notify: (_ text: String) -> Void = { _ in }

    init(database: OmiDatabase, memory: MemoryStore, bridge: BridgeServer, timeline: ActivityRecorder, micRing: AudioRingBuffer, llm: LLMClient?) {
        let store = MeetingStore(database)
        self.store = store
        self.bridge = bridge
        self.timeline = timeline
        self.micRing = micRing
        recorder = MeetingRecorder(store: store, transcriber: AppleChunkTranscriber())
        pipeline = llm.map { MeetingNotesPipeline(store: store, summarizer: MeetingSummarizer(llm: $0, masker: Masker(entities: [])), memory: memory) }
        // Anything left from a crashed recording is dropped (temp audio never outlives a call).
        _ = MeetingTempFiles().removeAll()
    }

    func handle(_ event: BridgeEvent) {
        switch event {
        case .connected(let s):
            let kinds: [String] = ["tab.activated", "tab.updated", "meet.call", "meet.speaker"]
            Task { [bridge] in
                _ = try? await bridge.request("events.subscribe", args: .object(["kinds": .array(kinds.map { .string($0) })]), profile: s.profile.email)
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
            callActive = true
            guard activeCode == nil, !declined.contains(code), mode() != .never else { return }
            activeCode = code
            if mode() == .ask, !(await ask(title ?? "this Meet")) {
                declined.insert(code); activeCode = nil; return
            }
            await startRecording(title: title)
        case .callEnded(let code, _):
            callActive = false
            declined.remove(code)
            guard activeCode != nil, code.isEmpty || code == activeCode else { return }
            activeCode = nil
            await stopRecording()
        case .speaker:
            await recorder.handle(signal)
        }
    }

    private func startRecording(title: String?) async {
        do {
            _ = try await recorder.start(title: title)
            let tap = ProcessAudioTap()
            var others: AsyncStream<AudioFrame>?
            do {
                try tap.start()
                self.tap = tap
                let p = AudioProcessingActor(ring: tap.ring)
                processors.append(p)
                others = await p.chunks()
            } catch {
                Log.app.error("meet: process tap unavailable, recording your side only")
            }
            let mic = AudioProcessingActor(ring: micRing)
            processors.append(mic)
            await recorder.attach(mic: await mic.chunks(), others: others)
            notify("Taking notes for this Meet.")
        } catch {
            Log.app.error("meet: recorder failed to start")
            activeCode = nil
        }
    }

    private func stopRecording() async {
        tap?.stop(); tap = nil
        for p in processors { await p.finishAll() }
        processors.removeAll()
        guard let record = try? await recorder.stop() else { return }
        guard let pipeline else { notify("Meeting transcript saved."); return }
        notify("Writing your meeting notes…")
        let id = record.id
        let done = await Task.detached(priority: .utility) { (try? await pipeline.run(meetingID: id)) != nil }.value
        notify(done ? "Meeting notes are ready. Ask me \"what did we decide?\"" : "Saved the transcript; notes failed, I'll retry later.")
    }
}
