import Foundation
import OmiAudio
import OmiBridge
import OmiFoundation
import OmiStore
import OmiVAD
import Synchronization
import Testing
@testable import OmiTools

// MARK: - Helpers

enum MeetingAudio {
    /// Deterministic low-level noise (≈ −66 dBFS) so the energy VAD sees a floor.
    static func noise(_ n: Int, seed: UInt64 = 7) -> [Float] {
        var x = seed
        return (0..<n).map { _ in
            x = x &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return (Float(x >> 40) / Float(1 << 24) - 0.5) * 0.001
        }
    }

    static func tone(_ n: Int, amplitude: Float = 0.3) -> [Float] {
        (0..<n).map { amplitude * sin(2 * .pi * 220 * Float($0) / 16_000) }
    }

    /// `silence s` + `tone s` + `silence s`, in seconds.
    static func utterance(lead: Double, speech: Double, tail: Double) -> [Float] {
        noise(Int(lead * 16_000)) + tone(Int(speech * 16_000)) + noise(Int(tail * 16_000), seed: 11)
    }

    static func frames(_ samples: [Float], start: Int64 = 0, size: Int = 1_600) -> [AudioFrame] {
        stride(from: 0, to: samples.count, by: size).map { i in
            AudioFrame(startIndex: start + Int64(i), samples: Array(samples[i..<min(i + size, samples.count)]))
        }
    }
}

func meetingTempRoot() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("omi-meeting-tests-\(UUID().uuidString)", isDirectory: true)
}

// MARK: - Store

@Suite struct MeetingStoreTests {
    @Test func roundTripAndFTSSearch() async throws {
        let clock = ManualClock()
        let store = MeetingStore(try OmiDatabase.inMemory(), clock: clock)
        let id = try await store.createMeeting(title: "Launch sync", calendarEventID: "evt1")
        try await store.addSegments([
            MeetingSegment(meetingID: id, startMs: 0, endMs: 2_000, speaker: "You", text: "Let's lock the launch date."),
            MeetingSegment(meetingID: id, startMs: 2_500, endMs: 6_000, speaker: "Priya Sharma",
                           text: "The launch moves to Friday because QA needs two more days."),
            MeetingSegment(meetingID: id, startMs: 7_000, endMs: 9_000, speaker: "Rahul", text: "I'll update the deck."),
        ])
        clock.advance(by: .seconds(600))
        try await store.finishMeeting(id, participants: ["Priya Sharma", "Rahul"])

        let m = try #require(try await store.meeting(id))
        #expect(m.title == "Launch sync")
        #expect(m.calendarEventID == "evt1")
        #expect(m.participants == ["Priya Sharma", "Rahul"])
        #expect(m.endedAt == clock.now)
        #expect(try await store.segments(id).map(\.speaker) == ["You", "Priya Sharma", "Rahul"])

        let launch = try await store.search("launch")
        #expect(launch.count == 2)
        let priya = try await store.search("what did Priya say about the launch")
        #expect(priya.first?.segment.speaker == "Priya Sharma")
        #expect(priya.first?.meetingTitle == "Launch sync")
        #expect(priya.first?.spokenAt == m.startedAt.addingTimeInterval(2.5))
        let bySpeaker = try await store.search("launch", speaker: "priya")
        #expect(bySpeaker.map(\.segment.speaker) == ["Priya Sharma"])
        #expect(try await store.search("deck", from: clock.now).isEmpty)
        #expect(try await store.search("").count == 3)

        let tool = await MeetingsSearch(store: store).run(["query": "friday", "limit": 5])
        #expect(tool.ok)
        #expect(tool.data.arrayValue?.first?["speaker"]?.stringValue == "Priya Sharma")

        try await store.setSummary(id, json: "{}", episodeID: nil)
        #expect(try await store.meeting(id)?.summaryJSON == "{}")
        try await store.deleteMeeting(id)
        #expect(try await store.search("launch").isEmpty)
    }
}

// MARK: - Meet signals and speaker mapping

@Suite struct MeetSpeakerMappingTests {
    @Test func parsesBridgeEvents() {
        let started = MeetSignal(.event(sessionID: "s", kind: "meet.call",
                                        data: ["state": "started", "code": "abc-defg-hij", "title": "Standup", "at": 1_800_000_000_000]))
        #expect(started == .callStarted(code: "abc-defg-hij", title: "Standup", at: Date(timeIntervalSince1970: 1_800_000_000)))
        #expect(MeetSignal(kind: "meet.call", data: ["state": "ended", "code": "x", "at": 0]) == .callEnded(code: "x", at: Date(timeIntervalSince1970: 0)))
        #expect(MeetSignal(kind: "meet.speaker", data: ["name": "  Priya ", "self": false, "at": 1_000])
                == .speaker(name: "Priya", isSelf: false, at: Date(timeIntervalSince1970: 1)))
        #expect(MeetSignal(kind: "meet.speaker", data: ["name": .null, "at": 1_000]) == .speaker(name: nil, isSelf: false, at: Date(timeIntervalSince1970: 1)))
        #expect(MeetSignal(kind: "tab.updated", data: [:]) == nil)
        #expect(MeetSignal(kind: "meet.call", data: ["state": "weird"]) == nil)
    }

    @Test func labelsByTimestampOverlap() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        var tl = SpeakerTimeline()
        tl.record(name: "Priya", isSelf: false, at: at(0))
        tl.record(name: "Abhigyan", isSelf: true, at: at(10))   // the owner's own tile
        tl.record(name: "Rahul", isSelf: false, at: at(20))
        tl.record(name: nil, isSelf: false, at: at(30))
        tl.record(name: "Priya", isSelf: false, at: at(5))       // out of order → inserted
        tl.record(name: "Rahul", isSelf: false, at: at(20.5))    // duplicate → ignored

        #expect(tl.label(start: at(1), end: at(4)) == "Priya")
        #expect(tl.label(start: at(21), end: at(29)) == "Rahul")
        #expect(tl.label(start: at(17), end: at(26)) == "Rahul")      // mostly Rahul
        #expect(tl.label(start: at(11), end: at(19)) == nil)          // only the owner highlighted
        #expect(tl.label(start: at(31), end: at(40)) == nil)          // nobody highlighted
        #expect(tl.label(start: at(19.8), end: at(20.1)) == "Rahul")  // tolerance
        #expect(tl.participants == ["Priya", "Rahul"])
        #expect(SpeakerTimeline().label(start: at(0), end: at(1)) == nil)
    }
}

// MARK: - Chunk files and VAD chunking

@Suite struct MeetingChunkTests {
    @Test func writerRoundTripAndCleanup() throws {
        let temp = MeetingTempFiles(root: meetingTempRoot())
        let dir = try temp.directory(for: "m1")
        let url = dir.appendingPathComponent("you-0.wav")
        let writer = try PCMChunkWriter(url: url)
        let samples: [Float] = [0, 0.5, -0.5, 1, -1, 1.7, -2, 0.25]
        try writer.append(Array(samples[0..<3]))
        try writer.append(Array(samples[3...]))
        try writer.finish()
        #expect(writer.sampleCount == samples.count)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attrs[.size] as? Int) == PCMChunkWriter.headerSize + samples.count * 2)
        let back = try PCMChunkFile.readSamples(url)
        let expected: [Float] = [0, 0.5, -0.5, 1, -1, 1, -1, 0.25]
        #expect(back.count == expected.count)
        for (a, b) in zip(back, expected) { #expect(abs(a - b) < 1.0 / 16_000) }

        let discarded = try PCMChunkWriter(url: dir.appendingPathComponent("x.wav"))
        discarded.discard()
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("x.wav").path))

        _ = try temp.directory(for: "m2")
        temp.remove(meetingID: "m1")
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        #expect(temp.removeAll() == 1)
        try? FileManager.default.removeItem(at: temp.root)
    }

    @Test func chunksSpeechWithPreRoll() {
        var chunker = MeetingChunker(vad: EnergyVAD(thresholds: VADThresholds(speechProbability: 0.5, startFrames: 3,
                                                                               silenceProbability: 0.35, pauseMs: 600)))
        let audio = MeetingAudio.utterance(lead: 1.0, speech: 2.0, tail: 1.5)
        var events: [MeetingChunker.Event] = []
        for f in MeetingAudio.frames(audio, start: 32_000) { events += chunker.feed(f) }
        events += chunker.flush()
        var opens: [Int64] = []
        var closes: [(Int64, Int64)] = []
        var appended = 0
        for e in events {
            switch e {
            case .open(let s, let speech, let pre):
                opens.append(s); appended += pre.count
                #expect(abs(speech - (32_000 + 16_000)) <= 512)
            case .append(let a): appended += a.count
            case .close(let end, let speechEnd): closes.append((end, speechEnd))
            }
        }
        #expect(opens.count == 1)
        #expect(closes.count == 1)
        let speechStart: Int64 = 32_000 + 16_000
        let open = opens.first ?? 0
        #expect(open <= speechStart - 4_000 && open >= speechStart - 6_000)  // 300 ms pre-roll (± a VAD frame)
        let speechEnd = closes.first?.1 ?? 0
        #expect(abs(speechEnd - (speechStart + 32_000)) < 1_600)
        #expect(Int64(appended) == (closes.first?.0 ?? 0) - open)
    }

    @Test func longSpeechIsSplitAtMaxLength() {
        var chunker = MeetingChunker(vad: EnergyVAD(), configuration: .init(preRollMs: 0, maxChunkMs: 1_000))
        var closes = 0
        var opens = 0
        for f in MeetingAudio.frames(MeetingAudio.utterance(lead: 0.5, speech: 3.2, tail: 0.2)) {
            for e in chunker.feed(f) {
                if case .close = e { closes += 1 }
                if case .open = e { opens += 1 }
            }
        }
        #expect(closes >= 3)
        #expect(opens == closes || opens == closes + 1)
    }

    @Test func forcedCutReopensWithOverlap() {
        var chunker = MeetingChunker(vad: EnergyVAD(), configuration: .init(preRollMs: 0, maxChunkMs: 1_000, overlapMs: 300))
        var lastClose: Int64?
        var reopen: (start: Int64, count: Int)?
        for f in MeetingAudio.frames(MeetingAudio.utterance(lead: 0.5, speech: 3.2, tail: 0.2)) {
            for e in chunker.feed(f) {
                if case .close(let end, _) = e { lastClose = end }
                if case .open(let start, _, let samples) = e, let c = lastClose, reopen == nil { reopen = (start, samples.count); _ = c }
            }
        }
        // After the first forced cut the next chunk starts 0.3 s before the cut and carries that audio.
        #expect(reopen != nil)
        if let r = reopen, let c = lastClose {
            #expect(r.count == 4_800)
            #expect(r.start <= c)
        }
    }
}

// MARK: - Recorder

final class FakeTranscriber: MeetingTranscriber {
    let calls = Mutex<[(MeetingStream, Int)]>([])
    func transcribe(_ samples: [Float], stream: MeetingStream) async throws -> String {
        calls.withLock { $0.append((stream, samples.count)) }
        return stream == .you ? "I'll send the invoices by Monday." : "The launch moves to Friday."
    }
}

@Suite struct MeetingRecorderTests {
    @Test func recordsBothStreamsNamesOthersAndCleansUp() async throws {
        let clock = ManualClock()
        let store = MeetingStore(try OmiDatabase.inMemory(), clock: clock)
        let transcriber = FakeTranscriber()
        let temp = MeetingTempFiles(root: meetingTempRoot())
        let recorder = MeetingRecorder(store: store, transcriber: transcriber,
                                       configuration: .init(tempFiles: temp, deferTranscription: true), clock: clock)
        let id = try await recorder.start(title: nil)
        let t0 = clock.now
        await recorder.handle(.callStarted(code: "abc", title: "Launch sync", at: t0))
        await recorder.handle(.speaker(name: "Abhigyan", isSelf: true, at: t0.addingTimeInterval(0.2)))
        await recorder.handle(.speaker(name: "Priya", isSelf: false, at: t0.addingTimeInterval(4.8)))

        // Mic: speech 1–2.5 s. Chrome: speech 5–7 s. Ring indices start anywhere.
        let mic = MeetingAudio.utterance(lead: 1.0, speech: 1.5, tail: 6.0)
        let others = MeetingAudio.utterance(lead: 5.0, speech: 2.0, tail: 1.5)
        for f in MeetingAudio.frames(mic, start: 1_000_000) { await recorder.ingest(f, from: .you) }
        for f in MeetingAudio.frames(others, start: 0) { await recorder.ingest(f, from: .others) }
        // Deferred: chunk files are on disk, nothing transcribed yet.
        #expect(await recorder.pendingChunks == 2)
        #expect(transcriber.calls.withLock { $0.isEmpty })
        let files = try FileManager.default.contentsOfDirectory(atPath: temp.root.appendingPathComponent(id).path)
        #expect(files.count == 2)

        clock.advance(by: .seconds(9))
        let record = try #require(try await recorder.stop())
        #expect(record.title == "Launch sync")
        #expect(record.participants == ["Priya"])
        #expect(record.endedAt == clock.now)
        let segments = try await store.segments(id)
        #expect(segments.map(\.speaker) == ["You", "Priya"])
        #expect(abs(segments[0].startMs - 700) <= 100)
        #expect(abs(segments[1].startMs - 4_700) <= 100)
        #expect(segments[1].endMs > segments[1].startMs + 1_900)
        #expect(segments.map(\.text) == ["I'll send the invoices by Monday.", "The launch moves to Friday."])
        #expect(!FileManager.default.fileExists(atPath: temp.root.appendingPathComponent(id).path))
        #expect(await recorder.isRecording == false)
        try? FileManager.default.removeItem(at: temp.root)
    }

    @Test func transcribesWhileRecordingAndDropsBlips() async throws {
        let store = MeetingStore(try OmiDatabase.inMemory())
        let transcriber = FakeTranscriber()
        let temp = MeetingTempFiles(root: meetingTempRoot())
        let recorder = MeetingRecorder(store: store, transcriber: transcriber, configuration: .init(tempFiles: temp))
        let id = try await recorder.start()
        // A 150 ms blip (dropped: < 400 ms of speech) then a real utterance.
        let audio = MeetingAudio.utterance(lead: 1.0, speech: 0.15, tail: 1.0) + MeetingAudio.utterance(lead: 0.2, speech: 1.2, tail: 1.0)
        for f in MeetingAudio.frames(audio) { await recorder.ingest(f, from: .others) }
        try await recorder.stop()
        let segments = try await store.segments(id)
        #expect(segments.count == 1)
        #expect(segments.first?.speaker == "Others")
        #expect(transcriber.calls.withLock { $0.count } == 1)
        try? FileManager.default.removeItem(at: temp.root)
    }
}
