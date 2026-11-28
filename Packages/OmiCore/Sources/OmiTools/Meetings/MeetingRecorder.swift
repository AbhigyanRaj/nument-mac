import Foundation
import OmiAudio
import OmiFoundation
import OmiVAD

/// Speech-to-text for meeting chunks. Inject the real ASR (Qwen3-ASR, Step 8.3) from the app; tests use a fake.
public protocol MeetingTranscriber: Sendable {
    /// 16 kHz mono Float32 samples of one VAD chunk → text ("" when nothing intelligible was said).
    func transcribe(_ samples: [Float], stream: MeetingStream) async throws -> String
}

/// Records a meeting as two streams — the mic ("You") and Chrome's output via the process tap ("Others") —
/// chunks each with a VAD, spools chunks to 16-bit PCM temp files, transcribes them in the background (or
/// after the call when deferred), and stores `meeting_segment` rows. "Others" segments are named from the
/// Meet active-speaker events when they overlap (Step 25.2–25.3).
///
/// Wiring: `let id = try await recorder.start(title:)`, then `await recorder.attach(mic: engineActor.chunks(),
/// others: AudioProcessingActor(ring: tap.ring).chunks())`, feed `recorder.handle(MeetSignal)` from bridge events,
/// `setDeferTranscription(true)` under memory pressure, and `stop()` when the call ends.
public actor MeetingRecorder {
    public struct Configuration: Sendable {
        public var tempFiles: MeetingTempFiles
        public var chunking: MeetingChunker.Configuration
        /// Chunks with less speech than this are dropped without transcription.
        public var minSpeechMs: Int
        /// Pause that closes a chunk (longer than a command's 200 ms so sentences stay whole).
        public var vadThresholds: VADThresholds
        /// Transcribe only after the call (high CPU or memory pressure). Can be changed while recording.
        public var deferTranscription: Bool
        public var makeVAD: @Sendable (VADThresholds) -> any VoiceActivityDetector

        public init(tempFiles: MeetingTempFiles = MeetingTempFiles(), chunking: MeetingChunker.Configuration = .init(),
                    minSpeechMs: Int = 400,
                    vadThresholds: VADThresholds = VADThresholds(speechProbability: 0.5, startFrames: 3,
                                                                 silenceProbability: 0.35, pauseMs: 600),
                    deferTranscription: Bool = false,
                    makeVAD: @escaping @Sendable (VADThresholds) -> any VoiceActivityDetector = { EnergyVAD(thresholds: $0) }) {
            self.tempFiles = tempFiles
            self.chunking = chunking
            self.minSpeechMs = minSpeechMs
            self.vadThresholds = vadThresholds
            self.deferTranscription = deferTranscription
            self.makeVAD = makeVAD
        }
    }

    struct Job: Sendable {
        let url: URL
        let stream: MeetingStream
        let startMs: Int64
        let endMs: Int64
    }

    private struct StreamState {
        var chunker: MeetingChunker
        var writer: PCMChunkWriter?
        var writerStart: Int64 = 0
        var speechStart: Int64 = 0
        /// First sample index seen and its offset from the meeting start.
        var anchor: (sample: Int64, offsetMs: Int64)?
    }

    public let store: MeetingStore
    private let transcriber: any MeetingTranscriber
    private let clock: any OmiClock
    private var configuration: Configuration

    public private(set) var meetingID: String?
    public private(set) var startedAt: Date?
    public private(set) var speakers = SpeakerTimeline()
    /// Segments stored so far in this meeting.
    public private(set) var segmentsStored = 0
    /// Chunks dropped because transcription failed.
    public private(set) var failedChunks = 0
    private var directory: URL?
    private var streams: [MeetingStream: StreamState] = [:]
    private var jobs: [Job] = []
    private var worker: Task<Void, Never>?
    private var consumers: [Task<Void, Never>] = []

    public init(store: MeetingStore, transcriber: any MeetingTranscriber, configuration: Configuration = Configuration(),
                clock: any OmiClock = SystemClock()) {
        self.store = store
        self.transcriber = transcriber
        self.configuration = configuration
        self.clock = clock
    }

    public var isRecording: Bool { meetingID != nil }
    /// Chunks waiting for transcription.
    public var pendingChunks: Int { jobs.count }

    // MARK: Lifecycle

    /// Creates the meeting row and temp folder. Returns the meeting id (the current one if already recording).
    @discardableResult
    public func start(title: String? = nil, calendarEventID: String? = nil, platform: String = "meet") async throws -> String {
        if let meetingID { return meetingID }
        let now = clock.now
        let id = try await store.createMeeting(title: title, calendarEventID: calendarEventID, platform: platform, startedAt: now)
        directory = try configuration.tempFiles.directory(for: id)
        meetingID = id
        startedAt = now
        speakers = SpeakerTimeline()
        segmentsStored = 0
        failedChunks = 0
        streams = [:]
        for s in MeetingStream.allCases {
            streams[s] = StreamState(chunker: MeetingChunker(vad: configuration.makeVAD(configuration.vadThresholds),
                                                             configuration: configuration.chunking))
        }
        Log.event(.tools, "meeting_notes_started")
        return id
    }

    /// Consumes the two audio streams until `stop()` (or until they finish).
    public func attach(mic: AsyncStream<AudioFrame>?, others: AsyncStream<AudioFrame>?) {
        for (stream, frames) in [(MeetingStream.you, mic), (.others, others)] {
            guard let frames else { continue }
            consumers.append(Task { [weak self] in
                for await frame in frames {
                    guard let self else { return }
                    await self.ingest(frame, from: stream)
                }
            })
        }
    }

    /// Feeds one block of 16 kHz audio of `stream`.
    public func ingest(_ frame: AudioFrame, from stream: MeetingStream) {
        guard meetingID != nil, var state = streams[stream] else { return }
        if state.anchor == nil {
            let offset = Int64(((startedAt.map { clock.now.timeIntervalSince($0) } ?? 0) * 1000).rounded())
            let frameMs = AudioFormat.milliseconds(samples: Int64(frame.samples.count))
            state.anchor = (frame.startIndex, max(0, offset - frameMs))
        }
        let events = state.chunker.feed(frame)
        apply(events, to: &state, stream: stream)
        streams[stream] = state
    }

    /// Meet events: speaker marks, and the call title when it starts.
    public func handle(_ signal: MeetSignal) async {
        switch signal {
        case .speaker:
            speakers.record(signal)
        case .callStarted(_, let title, _):
            if let title, let meetingID { try? await store.setTitle(meetingID, title) }
        case .callEnded:
            break
        }
    }

    public func setDeferTranscription(_ deferred: Bool) {
        configuration.deferTranscription = deferred
        if !deferred { startWorkerIfNeeded() }
    }

    /// Closes open chunks, transcribes everything pending, finishes the meeting row, deletes temp audio.
    /// Returns the finished meeting (nil when not recording).
    @discardableResult
    public func stop() async throws -> MeetingRecord? {
        guard let id = meetingID else { return nil }
        consumers.forEach { $0.cancel() }
        consumers = []
        for stream in MeetingStream.allCases {
            guard var state = streams[stream] else { continue }
            let events = state.chunker.flush()
            apply(events, to: &state, stream: stream)
            streams[stream] = state
        }
        configuration.deferTranscription = false
        while true {
            if let worker { await worker.value }
            if jobs.isEmpty { break }
            startWorkerIfNeeded()
        }
        try await store.finishMeeting(id, endedAt: clock.now, participants: speakers.participants)
        configuration.tempFiles.remove(meetingID: id)
        meetingID = nil
        directory = nil
        streams = [:]
        Log.event(.tools, "meeting_notes_stopped", ["segments": .count(segmentsStored), "failed": .count(failedChunks)])
        return try await store.meeting(id)
    }

    // MARK: - Chunk files

    private func apply(_ events: [MeetingChunker.Event], to state: inout StreamState, stream: MeetingStream) {
        for event in events {
            switch event {
            case .open(let start, let speechStart, let samples):
                state.writer?.discard()
                state.writer = nil
                guard let directory else { continue }
                let url = directory.appendingPathComponent("\(stream.rawValue)-\(start).wav")
                do {
                    let writer = try PCMChunkWriter(url: url)
                    try writer.append(samples)
                    state.writer = writer
                    state.writerStart = start
                    state.speechStart = speechStart
                } catch {
                    Log.event(.tools, "meeting_chunk_open_failed", level: .error)
                }
            case .append(let samples):
                do { try state.writer?.append(samples) } catch {
                    state.writer?.discard()
                    state.writer = nil
                    Log.event(.tools, "meeting_chunk_write_failed", level: .error)
                }
            case .close(let end, let speechEnd):
                guard let writer = state.writer else { continue }
                state.writer = nil
                let speechSamples = speechEnd - state.speechStart
                guard speechSamples >= AudioFormat.samples(milliseconds: Int64(configuration.minSpeechMs)) else {
                    writer.discard()
                    continue
                }
                do { try writer.finish() } catch {
                    writer.discard()
                    continue
                }
                let anchor = state.anchor ?? (state.writerStart, 0)
                func ms(_ sample: Int64) -> Int64 { anchor.offsetMs + AudioFormat.milliseconds(samples: sample - anchor.sample) }
                jobs.append(Job(url: writer.url, stream: stream, startMs: ms(state.writerStart), endMs: ms(min(end, speechEnd + 3_200))))
                startWorkerIfNeeded()
            }
        }
    }

    // MARK: - Transcription

    private func startWorkerIfNeeded() {
        guard worker == nil, !configuration.deferTranscription, !jobs.isEmpty else { return }
        worker = Task { [weak self] in await self?.drainJobs() }
    }

    private func drainJobs() async {
        while !configuration.deferTranscription, !jobs.isEmpty {
            let job = jobs.removeFirst()
            await transcribe(job)
        }
        worker = nil
    }

    private func transcribe(_ job: Job) async {
        defer { try? FileManager.default.removeItem(at: job.url) }
        guard let meetingID, let startedAt else { return }
        do {
            let samples = try PCMChunkFile.readSamples(job.url)
            let text = try await transcriber.transcribe(samples, stream: job.stream)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            let speaker: String
            switch job.stream {
            case .you: speaker = MeetingStream.you.label
            case .others:
                speaker = speakers.label(start: startedAt.addingTimeInterval(Double(job.startMs) / 1000),
                                         end: startedAt.addingTimeInterval(Double(job.endMs) / 1000))
                    ?? MeetingStream.others.label
            }
            try await store.addSegment(MeetingSegment(meetingID: meetingID, startMs: job.startMs, endMs: job.endMs,
                                                      speaker: speaker, text: text))
            segmentsStored += 1
        } catch {
            failedChunks += 1
            Log.event(.tools, "meeting_chunk_transcribe_failed", level: .error)
        }
    }
}
