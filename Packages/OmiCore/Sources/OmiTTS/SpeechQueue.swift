import Foundation
import OmiAudio
import OmiFoundation

/// How a spoken reply ended.
public enum SpeechOutcome: Sendable, Equatable {
    /// Everything was spoken. `words` counts words of the original (un-normalized) text.
    case finished(words: Int)
    /// Cut by `stop` (barge-in, Esc, Control tap) or the player stopping. `atWord` words of the original text
    /// were heard; `spokenText` is that prefix (Step 10.8: memory records what was actually said).
    case interrupted(atWord: Int, spokenText: String)
    /// Nothing could be spoken (no voice, engine failure). `TTS-001` is silent: show text only.
    case failed(OmiError)
}

/// Queue events for the UI (speaking glow) and the turn controller.
public enum SpeechEvent: Sendable, Equatable {
    /// The first audio of utterance `utterance` was scheduled.
    case started(utterance: Int)
    case finished(utterance: Int, words: Int)
    case interrupted(utterance: Int, atWord: Int, spokenText: String)
    case failed(utterance: Int, error: OmiError)
}

/// Returned by `SpeechQueue.speak`.
public struct SpeechHandle: Sendable {
    public let id: Int
    let task: Task<SpeechOutcome, Never>

    /// Waits until the utterance finished, was interrupted or failed.
    public func outcome() async -> SpeechOutcome { await task.value }
}

/// Tunables (Steps 10.3, 10.5). `init(settings:)` maps the Settings snapshot.
public struct SpeechQueueConfiguration: Sendable, Equatable {
    /// Speed multiplier (Settings → voice rate, default 1.05×).
    public var rate: Double
    /// Silence between chunks.
    public var gapMs: Int
    /// Default fade for `stop()`.
    public var fadeMs: Int
    /// Owner's voice picks (onboarding); nil = best installed.
    public var englishVoice: VoiceID?
    public var hinglishVoice: VoiceID?
    public var firstClauseMinWords: Int
    public var firstChunkMaxChars: Int
    /// Chunks synthesized ahead of the one playing (1 = "synthesize N+1 while N plays").
    public var lookahead: Int
    /// Per-engine voice options (Phonon/Pocket expressiveness, Supertonic quality).
    public var voiceOptions: [VoiceEngineKind: VoiceOptions] = [:]

    public init(
        rate: Double = 1.05, gapMs: Int = 120, fadeMs: Int = 60, englishVoice: VoiceID? = nil,
        hinglishVoice: VoiceID? = nil, firstClauseMinWords: Int = 4, firstChunkMaxChars: Int = 60, lookahead: Int = 1
    ) {
        self.rate = rate
        self.gapMs = gapMs
        self.fadeMs = fadeMs
        self.englishVoice = englishVoice
        self.hinglishVoice = hinglishVoice
        self.firstClauseMinWords = firstClauseMinWords
        self.firstChunkMaxChars = firstChunkMaxChars
        self.lookahead = lookahead
    }

    /// The Hindi voice (Settings → Hindi voice; stored as the old "Hinglish voice" key). Same as `hinglishVoice`.
    public var hindiVoice: VoiceID? {
        get { hinglishVoice }
        set { hinglishVoice = newValue }
    }

    /// `ready` says whether a library voice's pack is installed (defaults to the shared voice library).
    public init(settings: SettingsSnapshot,
                ready: @Sendable (VoiceID) -> Bool = { VoiceLibrary.shared.isReady(voice: $0) }) {
        self.init(
            rate: settings.voiceRate,
            englishVoice: settings.ttsVoiceEnglish.isEmpty ? nil : VoiceID(settings.ttsVoiceEnglish),
            hinglishVoice: Self.hindiVoice(chosen: settings.ttsVoiceHinglish.isEmpty ? nil : VoiceID(settings.ttsVoiceHinglish),
                                           ready: ready))
        voiceOptions = [
            .phonon: VoiceOptions(expressiveness: settings.voicePhononExpressiveness),
            .pocket: VoiceOptions(expressiveness: settings.voicePocketExpressiveness),
            .supertonic: VoiceOptions(qualitySteps: settings.voiceSupertonicSteps),
        ]
    }

    /// Options for the engine that speaks `voice`.
    public func options(for voice: VoiceID) -> VoiceOptions {
        VoiceEngineKind.of(voice).flatMap { voiceOptions[$0] } ?? VoiceOptions()
    }

    /// The voice for Hindi replies: the owner's pick when it reads Hindi (Supertonic F1/M1 installed, or any Apple
    /// voice they chose), else Supertonic F1 when installed, else nil (the picker then uses Apple's best hi-IN voice).
    /// An English library voice (Juniper, Heart, a leftover "Hinglish voice") is not a Hindi pick.
    public static func hindiVoice(chosen: VoiceID?, ready: (VoiceID) -> Bool) -> VoiceID? {
        if let chosen {
            if VoiceEngineKind.of(chosen) == nil { return chosen }
            if VoiceCatalog.voice(chosen)?.alsoSpeaks.contains("hi-IN") == true, ready(chosen) { return chosen }
        }
        return ready(VoiceCatalog.defaultHindiVoice) ? VoiceCatalog.defaultHindiVoice : nil
    }

    func preferredVoice(for language: SpokenLanguage) -> VoiceID? {
        switch language {
        case .english: return englishVoice
        case .hinglish, .hindi: return hinglishVoice
        }
    }
}

/// Speaks streamed reply text (Step 10.3): chunks it for fast first audio, normalizes each chunk, synthesizes
/// chunk N+1 while N plays, inserts a 120 ms gap between chunks and plays everything in order through the
/// shared speech node. Utterances queue FIFO. `stop(fadeMs:)` cuts everything for barge-in/cancel.
///
/// Consumes `output.events` (the `SpeechPlayer`'s single-consumer stream): don't read it elsewhere.
public actor SpeechQueue {
    private let engine: any SpeechEngine
    private let output: any SpeechOutput
    public private(set) var configuration: SpeechQueueConfiguration
    public private(set) var normalizer: SpeechText
    public private(set) var picker: VoicePicker

    public nonisolated let events: AsyncStream<SpeechEvent>
    private let eventSink: AsyncStream<SpeechEvent>.Continuation

    private var nextUtteranceID = 0
    private var tail: Task<SpeechOutcome, Never>?
    private var runs: [Int: UtteranceRun] = [:]
    /// Output buffer id → where it belongs.
    private var buffers: [Int: BufferRef] = [:]
    /// Finish events that arrived before `enqueue` returned the id.
    private var earlyFinished: Set<Int> = []
    private var waiters: [Waiter] = []
    private var listener: Task<Void, Never>?
    /// `.stopped` events caused by our own `stop`, to be ignored.
    private var ownStops = 0

    public init(
        engine: any SpeechEngine, output: any SpeechOutput, configuration: SpeechQueueConfiguration = .init(),
        lexicon: PronunciationLexicon = .builtIn, voices: [VoiceInfo]? = nil
    ) {
        self.engine = engine
        self.output = output
        self.configuration = configuration
        self.normalizer = SpeechText(lexicon: lexicon)
        self.picker = VoicePicker(voices: voices ?? engine.availableVoices())
        (events, eventSink) = AsyncStream.makeStream(of: SpeechEvent.self, bufferingPolicy: .bufferingNewest(64))
        // A voice pack finished installing (Supertonic in the background at launch) or was removed: re-read
        // the installed voices so Hindi text reaches F1 without a restart.
        if voices == nil, let library = (engine as? RoutedSpeechEngine)?.library {
            let events = library.events()
            Task { [weak self] in
                for await e in events {
                    if case .downloading = e.status { continue }
                    guard let self else { return }
                    await self.refreshVoices()
                }
            }
        }
    }

    // MARK: Settings

    public func update(configuration: SpeechQueueConfiguration) {
        let previous = self.configuration.englishVoice
        self.configuration = configuration
        refreshIfUnknown(configuration.englishVoice, configuration.hinglishVoice)
        // Switched voice (Settings → Use): load and warm it now, not on the next reply.
        if let voice = configuration.englishVoice, voice != previous, let routed = engine as? RoutedSpeechEngine {
            Task.detached(priority: .utility) { await routed.prewarm(voice: voice) }
        }
    }
    public func update(settings: SettingsSnapshot) {
        var c = SpeechQueueConfiguration(settings: settings)
        c.gapMs = configuration.gapMs
        c.fadeMs = configuration.fadeMs
        c.lookahead = configuration.lookahead
        update(configuration: c)
    }
    /// A voice picked that the picker hasn't seen (just downloaded): re-read the installed voices.
    private func refreshIfUnknown(_ voices: VoiceID?...) {
        if voices.contains(where: { $0 != nil && picker.voice(id: $0!) == nil }) { refreshVoices() }
    }
    /// "Slower" / "faster" for the session (Step 26.2).
    public func setRate(_ rate: Double) { configuration.rate = min(max(rate, 0.5), 2) }
    public func setLexicon(_ lexicon: PronunciationLexicon) { normalizer.lexicon = lexicon }
    /// Re-reads installed voices (after the owner downloads an Enhanced/Premium voice).
    public func refreshVoices() { picker = VoicePicker(voices: engine.availableVoices()) }

    /// The voice an utterance in `language` would use.
    public func voice(for language: SpokenLanguage, text: String = "") -> VoiceInfo? {
        picker.voice(for: language, text: text, preferred: configuration.preferredVoice(for: language))
    }

    /// Whether any utterance has audio scheduled or is still being produced.
    public var isSpeaking: Bool { runs.values.contains { !$0.stopped && !$0.done } }

    // MARK: Speak

    /// Speaks streamed text (spoken-part deltas from `ReplySplitter`). Queued after earlier utterances.
    /// `voice` overrides the configured/auto voice.
    public func speak(_ text: AsyncStream<String>, language: SpokenLanguage, voice: VoiceID? = nil) -> SpeechHandle {
        startListening()
        refreshIfUnknown(voice)
        nextUtteranceID += 1
        let run = UtteranceRun(id: nextUtteranceID)
        runs[run.id] = run
        let previous = tail
        let task = Task {
            _ = await previous?.value
            return await self.perform(run, text: text, language: language, voice: voice)
        }
        run.task = task
        tail = task
        return SpeechHandle(id: run.id, task: task)
    }

    /// Speaks a complete line.
    public func speak(_ text: String, language: SpokenLanguage, voice: VoiceID? = nil) -> SpeechHandle {
        let (stream, continuation) = AsyncStream.makeStream(of: String.self)
        continuation.yield(text)
        continuation.finish()
        return speak(stream, language: language, voice: voice)
    }

    /// Stops everything now: fades out over `fadeMs` (default 60 ms), drops queued audio and utterances, and
    /// resolves them as interrupted at the word reached. 📏 detection → silence ≤ 100 ms.
    public func stop(fadeMs: Int? = nil) async {
        let active = runs.values.filter { !$0.stopped && !$0.done }
        guard !active.isEmpty || !buffers.isEmpty else { return }
        for run in active {
            run.stopped = true
            run.interruption = interruptionPoint(run)
            run.task?.cancel()
        }
        if !buffers.isEmpty { ownStops += 1 }
        buffers.removeAll()
        earlyFinished.removeAll()
        resumeWaiters()
        await output.stop(fadeMs: fadeMs ?? configuration.fadeMs)
    }

    // MARK: Utterance pipeline

    private func perform(
        _ run: UtteranceRun, text: AsyncStream<String>, language: SpokenLanguage, voice: VoiceID?
    ) async -> SpeechOutcome {
        defer {
            run.done = true
            runs[run.id] = nil
        }
        if run.stopped { return finish(run, failure: nil) }

        let sampleRate = await output.sampleRate()
        let config = configuration
        let chunks = Self.chunkStream(text, config: config)
        var failure: OmiError?

        for await raw in chunks {
            if run.stopped { break }
            let arrived = ContinuousClock.now
            let spoken = normalizer.normalize(raw, language: language)
            guard SpeechText.isSpeakable(spoken) else { continue }
            guard
                let chosen = picker.voice(
                    for: language, text: spoken, preferred: voice ?? config.preferredVoice(for: language))
            else {
                failure = OmiError(.voiceFailed, underlying: "no voice installed")
                break
            }

            // Synthesize chunk N+1 while N plays: wait until chunk N-1 has played out.
            let index = run.chunks.count
            let mustHavePlayed = index - config.lookahead - 1
            if mustHavePlayed >= 0 {
                await wait { run.stopped || run.chunks[mustHavePlayed].played }
            }
            if run.stopped { break }

            run.chunks.append(ChunkRecord(original: raw, originalWords: SpeechText.wordCount(raw)))
            if index > 0, run.outstanding > 0, config.gapMs > 0,
                let gap = AudioFormatFactory.silence(ms: config.gapMs, sampleRate: sampleRate)
            {
                do {
                    let id = try await output.enqueue(SpeechAudio(gap))
                    register(id, run: run, chunk: nil, frames: 0)
                } catch {
                    failure = OmiError(.voiceFailed, underlying: error)
                    break
                }
            }

            do {
                let request = SynthesisRequest(
                    text: spoken, voice: chosen.id, rate: config.rate, sampleRate: sampleRate,
                    options: config.options(for: chosen.id))
                for try await audio in engine.synthesize(request) {
                    if run.stopped { break }
                    let id = try await output.enqueue(audio)
                    if run.stopped { break }
                    register(id, run: run, chunk: index, frames: audio.frames)
                    if !run.started {
                        run.started = true
                        eventSink.yield(.started(utterance: run.id))
                        Perf.record(.ttsFirstAudio, duration: ContinuousClock.now - arrived)
                    }
                }
            } catch {
                if run.stopped { break }
                let omiError = (error as? OmiError) ?? OmiError(.voiceFailed, underlying: error)
                Log.error(.tts, omiError, context: "tts_chunk_failed")
                if !run.started {
                    failure = omiError
                    break
                }
                // Later chunk failed: skip it, keep going (the panel shows the full text anyway).
            }
            run.chunks[index].synthesisDone = true
            resumeWaiters()
        }

        if failure == nil, !run.stopped {
            await wait { run.stopped || run.outstanding == 0 }
        }
        return finish(run, failure: failure)
    }

    private func finish(_ run: UtteranceRun, failure: OmiError?) -> SpeechOutcome {
        if run.stopped {
            let point = run.interruption ?? (0, "")
            eventSink.yield(.interrupted(utterance: run.id, atWord: point.words, spokenText: point.text))
            return .interrupted(atWord: point.words, spokenText: point.text)
        }
        if let failure, !run.started {
            eventSink.yield(.failed(utterance: run.id, error: failure))
            return .failed(failure)
        }
        let words = run.chunks.reduce(0) { $0 + $1.originalWords }
        eventSink.yield(.finished(utterance: run.id, words: words))
        return .finished(words: words)
    }

    /// Words heard so far: fully played chunks plus the played fraction of the current one.
    private func interruptionPoint(_ run: UtteranceRun) -> (words: Int, text: String) {
        var words = 0
        var parts: [String] = []
        for chunk in run.chunks {
            if chunk.played {
                words += chunk.originalWords
                parts.append(chunk.original)
                continue
            }
            guard chunk.enqueuedFrames > 0, chunk.playedFrames > 0 else { break }
            let fraction = Double(chunk.playedFrames) / Double(chunk.enqueuedFrames)
            let heard = Int((fraction * Double(chunk.originalWords)).rounded(.down))
            if heard > 0 {
                words += heard
                parts.append(SpeechText.prefix(words: heard, of: chunk.original))
            }
            break
        }
        return (words, parts.joined(separator: " "))
    }

    private static func chunkStream(_ text: AsyncStream<String>, config: SpeechQueueConfiguration) -> AsyncStream<String> {
        let (stream, continuation) = AsyncStream.makeStream(of: String.self)
        let producer = Task {
            var chunker = SpeechChunker(
                firstClauseMinWords: config.firstClauseMinWords, firstChunkMaxChars: config.firstChunkMaxChars)
            for await delta in text {
                for chunk in chunker.feed(delta) { continuation.yield(chunk) }
            }
            for chunk in chunker.finish() { continuation.yield(chunk) }
            continuation.finish()
        }
        continuation.onTermination = { _ in producer.cancel() }
        return stream
    }

    // MARK: Playback accounting

    private func register(_ id: Int, run: UtteranceRun, chunk: Int?, frames: Int) {
        if let chunk { run.chunks[chunk].enqueuedFrames += frames }
        if earlyFinished.remove(id) != nil {
            if let chunk { run.chunks[chunk].playedFrames += frames }
            resumeWaiters()
            return
        }
        run.outstanding += 1
        if let chunk { run.chunks[chunk].outstanding += 1 }
        buffers[id] = BufferRef(run: run.id, chunk: chunk, frames: frames)
    }

    private func startListening() {
        guard listener == nil else { return }
        let events = output.events
        listener = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                await self.handle(event)
            }
        }
    }

    private func handle(_ event: SpeechPlaybackEvent) {
        switch event {
        case .finished(let id):
            guard let ref = buffers.removeValue(forKey: id) else {
                earlyFinished.insert(id)
                return
            }
            if let run = runs[ref.run] {
                run.outstanding -= 1
                if let chunk = ref.chunk, chunk < run.chunks.count {
                    run.chunks[chunk].outstanding -= 1
                    run.chunks[chunk].playedFrames += ref.frames
                }
            }
            resumeWaiters()
        case .stopped:
            if ownStops > 0 {
                ownStops -= 1
                return
            }
            // Someone else stopped the player (engine rebuild, device change): our audio is gone.
            for run in runs.values where !run.stopped && run.outstanding > 0 {
                run.stopped = true
                run.interruption = interruptionPoint(run)
                run.task?.cancel()
            }
            buffers.removeAll()
            resumeWaiters()
        case .started, .drained:
            break
        }
    }

    // MARK: Waiting

    private struct Waiter {
        let condition: () -> Bool
        let continuation: CheckedContinuation<Void, Never>
    }

    private func wait(until condition: @escaping () -> Bool) async {
        if condition() { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters.append(Waiter(condition: condition, continuation: continuation))
        }
    }

    private func resumeWaiters() {
        var remaining: [Waiter] = []
        for waiter in waiters {
            if waiter.condition() { waiter.continuation.resume() } else { remaining.append(waiter) }
        }
        waiters = remaining
    }
}

/// Book-keeping for one utterance (actor-isolated to `SpeechQueue`).
private final class UtteranceRun {
    let id: Int
    var task: Task<SpeechOutcome, Never>?
    var chunks: [ChunkRecord] = []
    /// Buffers (speech + gaps) scheduled and not yet played.
    var outstanding = 0
    var started = false
    var stopped = false
    var done = false
    var interruption: (words: Int, text: String)?

    init(id: Int) { self.id = id }
}

private struct ChunkRecord {
    let original: String
    let originalWords: Int
    var enqueuedFrames = 0
    var playedFrames = 0
    var outstanding = 0
    var synthesisDone = false

    init(original: String, originalWords: Int) {
        self.original = original
        self.originalWords = originalWords
    }

    var played: Bool { synthesisDone && outstanding == 0 }
}

private struct BufferRef {
    let run: Int
    let chunk: Int?
    let frames: Int
}
