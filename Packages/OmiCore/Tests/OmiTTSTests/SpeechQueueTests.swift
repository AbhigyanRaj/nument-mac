import Foundation
import OmiFoundation
import Testing
@testable import OmiTTS

@Suite struct SpeechQueueTests {
    static let reply = "Okay, I found three emails from Priya, and one needs a reply. Want me to read it?"

    @Test func streamsChunksInOrderWithGaps() async {
        let engine = FakeEngine()
        let output = FakeOutput(auto: true)
        let queue = SpeechQueue(engine: engine, output: output)
        let (text, feed) = textStream()
        let handle = await queue.speak(text, language: .english)
        // LLM-style deltas.
        for piece in ["Okay, I found", " three emails from Pri", "ya, and one needs a reply.", " Want me to read it?"] {
            feed.yield(piece)
            try? await Task.sleep(for: .milliseconds(3))
        }
        feed.finish()
        #expect(await handle.outcome() == .finished(words: 17))
        let texts = await engine.log.texts
        #expect(texts == [
            "Okay, I found three emails from Priya,", "and one needs a reply.", "Want me to read it?",
        ])
        // Chunk 1, gap, chunk 2, gap, chunk 3 — a gap only when audio was still queued.
        let markers = await output.played
        #expect(markers.filter { $0 != 0 } == [1, 1, 2, 2, 3, 3])
        #expect(await engine.log.requests.allSatisfy { $0.sampleRate == 24_000 && $0.rate == 1.05 })
    }

    @Test func insertsGapBetweenQueuedChunks() async {
        let engine = FakeEngine()
        let output = FakeOutput(auto: false)
        let queue = SpeechQueue(engine: engine, output: output)
        let handle = await queue.speak(Self.reply, language: .english)
        #expect(await eventually { await output.pendingCount == 5 })  // 2 + gap + 2 (lookahead 1)
        #expect(await output.markers == [1, 1, 0, 2, 2])
        // Keep playing whatever gets scheduled until the utterance ends.
        let player = Task {
            while !Task.isCancelled {
                await output.playAll()
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        #expect(await handle.outcome() == .finished(words: 17))
        player.cancel()
        let markers = await output.markers
        #expect(markers.filter { $0 != 0 } == [1, 1, 2, 2, 3, 3])
        #expect(markers.prefix(5) == [1, 1, 0, 2, 2])
    }

    @Test func synthesizesOnlyOneChunkAhead() async {
        let engine = FakeEngine()
        let output = FakeOutput(auto: false)
        let queue = SpeechQueue(engine: engine, output: output)
        _ = await queue.speak(Self.reply, language: .english)
        #expect(await eventually { await engine.log.count == 2 })
        try? await Task.sleep(for: .milliseconds(40))
        #expect(await engine.log.count == 2)  // chunk 3 waits until chunk 1 has played
        await output.playNext()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(await engine.log.count == 2)
        await output.playNext()  // chunk 1 done
        #expect(await eventually { await engine.log.count == 3 })
    }

    @Test func stopInterruptsAtTheWordReached() async {
        let engine = FakeEngine()
        let output = FakeOutput(auto: false)
        let queue = SpeechQueue(engine: engine, output: output)
        let handle = await queue.speak(Self.reply, language: .english)
        #expect(await eventually { await output.pendingCount == 5 })
        // Chunk 1 (2 buffers), the gap, and half of chunk 2.
        for _ in 0..<4 { await output.playNext() }
        #expect(await eventually { await queue.isSpeaking })
        try? await Task.sleep(for: .milliseconds(10))
        await queue.stop(fadeMs: 0)
        let outcome = await handle.outcome()
        #expect(outcome == .interrupted(atWord: 9, spokenText: "Okay, I found three emails from Priya, and one"))
        #expect(await output.stopFades == [0])
        #expect(await output.pendingCount == 0)
        #expect(await engine.log.count == 3)  // chunk 3 was synthesized once chunk 1 played, then dropped
        #expect(await !queue.isSpeaking)
    }

    @Test func stopDropsQueuedUtterances() async {
        let engine = FakeEngine()
        let output = FakeOutput(auto: false)
        let queue = SpeechQueue(engine: engine, output: output)
        let first = await queue.speak("Here is the first reply for you.", language: .english)
        let second = await queue.speak("And this one should never play.", language: .english)
        #expect(await eventually { await output.pendingCount == 2 })
        await queue.stop()
        #expect(await first.outcome() == .interrupted(atWord: 0, spokenText: ""))
        #expect(await second.outcome() == .interrupted(atWord: 0, spokenText: ""))
        #expect(await engine.log.texts == ["Here is the first reply for you."])
        #expect(await output.stopFades == [60])
    }

    @Test func utterancesPlayFirstInFirstOut() async {
        let engine = FakeEngine()
        let output = FakeOutput(auto: true)
        let queue = SpeechQueue(engine: engine, output: output)
        let a = await queue.speak("Sent the message to Rahul.", language: .english)
        let b = await queue.speak("Your next meeting starts at five.", language: .english)
        #expect(await a.outcome() == .finished(words: 5))
        #expect(await b.outcome() == .finished(words: 6))
        #expect(await output.played.filter { $0 != 0 } == [1, 1, 2, 2])
    }

    @Test func emitsEvents() async {
        let engine = FakeEngine()
        let output = FakeOutput(auto: true)
        let queue = SpeechQueue(engine: engine, output: output)
        let handle = await queue.speak("Sent the message to Rahul.", language: .english)
        _ = await handle.outcome()
        var events: [SpeechEvent] = []
        for await e in queue.events {
            events.append(e)
            if events.count == 2 { break }
        }
        #expect(events == [.started(utterance: handle.id), .finished(utterance: handle.id, words: 5)])
    }

    @Test func normalizesBeforeSynthesis() async {
        let engine = FakeEngine()
        let queue = SpeechQueue(engine: engine, output: FakeOutput(auto: true))
        _ = await queue.speak("It costs ₹1,200 at 5:30 PM.", language: .english).outcome()
        _ = await queue.speak("Bill ₹1,200 hai aur 5:30 PM tak bhejna hai.", language: .hinglish).outcome()
        #expect(await engine.log.texts == [
            "It costs twelve hundred rupees at five thirty PM.",
            "Bill baarah sau rupaye hai aur saade paanch baje tak bhejna hai.",
        ])
    }

    @Test func picksVoiceAndRatePerLanguage() async {
        let engine = FakeEngine(voices: FakeVoices.withDownloads)
        let config = SpeechQueueConfiguration(rate: 1.2, hinglishVoice: "com.apple.voice.compact.en-IN.Rishi")
        let queue = SpeechQueue(engine: engine, output: FakeOutput(auto: true), configuration: config)
        _ = await queue.speak("Your meeting starts soon.", language: .english).outcome()
        _ = await queue.speak("Haan, bhej diya hai.", language: .hinglish).outcome()
        _ = await queue.speak("हाँ, भेज दिया है।", language: .hinglish).outcome()
        let requests = await engine.log.requests
        #expect(requests.map(\.voice.rawValue) == [
            "com.apple.voice.premium.en-US.Ava",  // best quality wins automatically
            "com.apple.voice.compact.en-IN.Rishi",  // the owner's Hinglish pick
            "com.apple.voice.enhanced.hi-IN.Lekha",  // Devanagari needs a hi-IN voice
        ])
        #expect(requests.allSatisfy { $0.rate == 1.2 })
        await queue.setRate(0.9)
        _ = await queue.speak("Slower now please.", language: .english).outcome()
        #expect(await engine.log.requests.last?.rate == 0.9)
    }

    @Test func settingsSnapshotMapsToConfiguration() {
        var s = SettingsSnapshot()
        s.voiceRate = 1.1
        s.ttsVoiceEnglish = "com.apple.voice.compact.en-IN.Rishi"
        let c = SpeechQueueConfiguration(settings: s, ready: { _ in false })
        #expect(c.rate == 1.1)
        #expect(c.englishVoice == "com.apple.voice.compact.en-IN.Rishi")
        #expect(c.hinglishVoice == nil)
        #expect(c.gapMs == 120)
    }

    @Test func failureBeforeAnyAudioIsSilentFailure() async {
        let engine = FakeEngine()
        let queue = SpeechQueue(engine: engine, output: FakeOutput(auto: true))
        let outcome = await queue.speak("Please FAIL this one now.", language: .english).outcome()
        guard case .failed(let error) = outcome else {
            Issue.record("expected failure, got \(outcome)")
            return
        }
        #expect(error.code == .voiceFailed)
        #expect(error.code.isSilent)
    }

    @Test func laterChunkFailureIsSkipped() async {
        let engine = FakeEngine()
        let queue = SpeechQueue(engine: engine, output: FakeOutput(auto: true))
        let outcome = await queue.speak("This first part is fine. FAIL here. And the end works.", language: .english)
            .outcome()
        guard case .finished = outcome else {
            Issue.record("expected finished, got \(outcome)")
            return
        }
    }

    @Test func externalPlayerStopInterrupts() async {
        let engine = FakeEngine()
        let output = FakeOutput(auto: false)
        let queue = SpeechQueue(engine: engine, output: output)
        let handle = await queue.speak(Self.reply, language: .english)
        #expect(await eventually { await output.pendingCount == 5 })
        await output.playNext()
        await output.playNext()
        try? await Task.sleep(for: .milliseconds(10))
        await output.externalStop()
        #expect(await handle.outcome() == .interrupted(atWord: 7, spokenText: "Okay, I found three emails from Priya,"))
    }

    @Test func emptyOrUnspeakableTextFinishesQuietly() async {
        let engine = FakeEngine()
        let queue = SpeechQueue(engine: engine, output: FakeOutput(auto: true))
        #expect(await queue.speak("👍", language: .english).outcome() == .finished(words: 0))
        #expect(await engine.log.count == 0)
    }

    @Test func stopWhenIdleIsANoOp() async {
        let output = FakeOutput(auto: true)
        let queue = SpeechQueue(engine: FakeEngine(), output: output)
        await queue.stop()
        #expect(await output.stopFades.isEmpty)
    }
}
