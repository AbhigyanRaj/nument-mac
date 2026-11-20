import Testing
@testable import OmiTTS

@Suite struct BargeInWatcherTests {
    /// Runs frames (32 ms each) and returns the events with the frame index they fired on.
    static func run(_ watcher: inout BargeInWatcher, _ frames: [BargeInFrame]) -> [(Int, BargeInEvent)] {
        var out: [(Int, BargeInEvent)] = []
        for (i, f) in frames.enumerated() {
            if let e = watcher.process(f) { out.append((i, e)) }
        }
        return out
    }

    static func frames(_ n: Int, p: Float, mic: Float, playback: Float) -> [BargeInFrame] {
        Array(repeating: BargeInFrame(probability: p, micLevel: mic, playbackLevel: playback), count: n)
    }

    /// Omi talking alone: VAD low, mic hears a bit of echo.
    static func echo(_ n: Int, playback: Float = 0.1, leak: Float) -> [BargeInFrame] {
        frames(n, p: 0.1, mic: playback * leak, playback: playback)
    }

    @Test func headphonesTriggerAfter200msOfSpeech() {
        var w = BargeInWatcher(route: .headphones)
        w.begin()
        let events = Self.run(&w, Self.echo(10, leak: 0.02) + Self.frames(10, p: 0.9, mic: 0.05, playback: 0.1))
        // Speech starts at frame 10 (320 ms); 7 frames = 224 ms ≥ 200 ms → fires on frame 16.
        #expect(events.count == 1)
        #expect(events.first?.0 == 16)
        #expect(events.first?.1 == .bargeIn(startMs: 320))
    }

    @Test func ignoresTheFirst250ms() {
        var w = BargeInWatcher(route: .headphones)
        w.begin()
        // Loud speech in the first 8 frames (0–256 ms), then silence: nothing.
        let early = Self.frames(8, p: 0.95, mic: 0.1, playback: 0.1) + Self.frames(10, p: 0.05, mic: 0.001, playback: 0.1)
        #expect(Self.run(&w, early).isEmpty)
        // Speech that started inside the window only counts from 256 ms on.
        var w2 = BargeInWatcher(route: .headphones)
        w2.begin()
        let events = Self.run(&w2, Self.frames(20, p: 0.95, mic: 0.1, playback: 0.1))
        #expect(events.first?.1 == .bargeIn(startMs: 256))
        #expect(events.first?.0 == 14)
    }

    @Test func builtInSpeakersAreStricter() {
        // 0.8 probability passes on headphones but not on built-in speakers (≥ 0.85).
        let speech = Self.echo(10, leak: 0.3) + Self.frames(12, p: 0.8, mic: 0.2, playback: 0.1)
        var hp = BargeInWatcher(route: .headphones)
        var sp = BargeInWatcher(route: .builtInSpeakers)
        hp.begin()
        sp.begin()
        #expect(Self.run(&hp, speech).count == 1)
        #expect(Self.run(&sp, speech).isEmpty)

        // 256 ms of clear speech: enough for headphones (200 ms), not for speakers (300 ms).
        let short = Self.echo(10, leak: 0.02) + Self.frames(8, p: 0.95, mic: 0.2, playback: 0.1) + Self.echo(10, leak: 0.02)
        hp = BargeInWatcher(route: .headphones)
        sp = BargeInWatcher(route: .builtInSpeakers)
        hp.begin()
        sp.begin()
        #expect(Self.run(&hp, short).count == 1)
        #expect(Self.run(&sp, short).isEmpty)
    }

    @Test func loudEchoFoolingVADDoesNotTrigger() {
        // Built-in speakers: playback 0.3 leaks at 0.3 → mic 0.09. VAD says 0.95 (it hears Omi's voice).
        var w = BargeInWatcher(route: .builtInSpeakers)
        w.begin()
        let frames = Self.echo(10, playback: 0.3, leak: 0.3) + Self.frames(30, p: 0.95, mic: 0.09, playback: 0.3)
        #expect(Self.run(&w, frames).isEmpty)
        // The owner talking well above the echo does trigger.
        let louder = Self.frames(12, p: 0.95, mic: 0.6, playback: 0.3)
        #expect(Self.run(&w, louder).count == 1)
    }

    @Test func speechDuringAGapNeedsOnlyVAD() {
        // Between sentences playback is silent: expected echo is ~0, so the ratio passes.
        var w = BargeInWatcher(route: .builtInSpeakers)
        w.begin()
        let frames = Self.echo(10, leak: 0.3) + Self.frames(12, p: 0.9, mic: 0.02, playback: 0)
        #expect(Self.run(&w, frames).count == 1)
    }

    @Test func oneShortDipIsTolerated() {
        var w = BargeInWatcher(route: .headphones)
        w.begin()
        let speech = Self.frames(4, p: 0.9, mic: 0.05, playback: 0.1)
        let dip = Self.frames(1, p: 0.4, mic: 0.05, playback: 0.1)
        let frames = Self.echo(10, leak: 0.02) + speech + dip + speech
        // 4 + 4 frames of speech = 256 ms (dip not counted) → fires.
        #expect(Self.run(&w, frames).first?.1 == .bargeIn(startMs: 320))

        var w2 = BargeInWatcher(route: .headphones)
        w2.begin()
        let longDip = Self.frames(2, p: 0.4, mic: 0.05, playback: 0.1)  // 64 ms > 40 ms tolerance
        #expect(Self.run(&w2, Self.echo(10, leak: 0.02) + speech + longDip + speech).isEmpty)
    }

    @Test func firesOncePerReply() {
        var w = BargeInWatcher(route: .headphones)
        w.begin()
        let frames = Self.echo(10, leak: 0.02) + Self.frames(40, p: 0.9, mic: 0.05, playback: 0.1)
        #expect(Self.run(&w, frames).count == 1)
        #expect(w.triggered)
        w.begin()
        #expect(!w.triggered)
        #expect(Self.run(&w, frames).count == 1)
    }

    @Test func falseBargeInMakesItStricterForTheSession() {
        let frames = Self.echo(10, leak: 0.02) + Self.frames(8, p: 0.75, mic: 0.05, playback: 0.1) + Self.echo(5, leak: 0.02)
        var w = BargeInWatcher(route: .headphones)
        w.begin()
        #expect(Self.run(&w, frames).count == 1)
        w.noteFalseBargeIn()
        #expect(w.strictness == 1)
        #expect(w.thresholds.minProbability >= 0.75 - 0.0001)
        #expect(w.thresholds.minSpeechMs == 300)
        w.begin()
        #expect(Self.run(&w, frames).isEmpty)
        // Survives a route change.
        w.setRoute(.builtInSpeakers)
        #expect(w.thresholds.minSpeechMs == 400)
    }

    @Test func learnsEchoGain() {
        var w = BargeInWatcher(route: .builtInSpeakers)
        w.begin()
        _ = Self.run(&w, Self.echo(60, playback: 0.2, leak: 0.6))
        #expect(abs(w.echoGain - 0.6) < 0.02)
        // With the learned gain, mic at 4× the old guess but under 4× the real leak doesn't trigger.
        #expect(!w.qualifies(BargeInFrame(probability: 0.95, micLevel: 0.3, playbackLevel: 0.2)))
        #expect(w.qualifies(BargeInFrame(probability: 0.95, micLevel: 0.6, playbackLevel: 0.2)))
    }

    @Test func roomNoiseFloor() {
        let w = BargeInWatcher(route: .builtInSpeakers)
        #expect(!w.qualifies(BargeInFrame(probability: 0.99, micLevel: 0.002, playbackLevel: 0)))
    }

    @Test func thresholdsMatchTheSpec() {
        #expect(BargeInThresholds.headphones.minProbability == 0.7)
        #expect(BargeInThresholds.headphones.minSpeechMs == 200)
        #expect(BargeInThresholds.builtInSpeakers.minProbability == 0.85)
        #expect(BargeInThresholds.builtInSpeakers.minSpeechMs == 300)
        #expect(BargeInThresholds.headphones.ignoreInitialMs == 250)
    }
}
