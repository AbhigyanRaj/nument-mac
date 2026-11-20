import Foundation
import OmiFoundation
import Synchronization
import Testing
@testable import OmiAudio

/// A fake Spotify behind the AppleScript interface (no Apple events are sent).
final class FakeSpotify: AppleScriptRunning {
    private struct State {
        var volume = 80
        var playing = true
        var sets: [Int] = []
    }
    private let state = Mutex(State())

    init(volume: Int = 80, playing: Bool = true) {
        state.withLock {
            $0.volume = volume
            $0.playing = playing
        }
    }

    var volume: Int { state.withLock { $0.volume } }
    var sets: [Int] { state.withLock { $0.sets } }
    func setByHand(_ v: Int) { state.withLock { $0.volume = v } }

    func run(_ source: String) async throws(OmiError) -> String? {
        state.withLock { s in
            if source.contains("set sound volume to") {
                let tail = source.components(separatedBy: "set sound volume to ").last ?? ""
                if let v = Int(tail.prefix { $0.isNumber }) {
                    s.volume = v
                    s.sets.append(v)
                }
                return nil
            }
            if source.contains("player state is playing") {
                return s.playing ? String(s.volume) : ""
            }
            return String(s.volume)
        }
    }
}

/// A clock whose sleeps return immediately.
struct InstantClock: OmiClock {
    var now: Date { Date(timeIntervalSince1970: 1_800_000_000) }
    func sleep(for duration: Duration) async throws { try Task.checkCancellation() }
}

@Suite struct SpotifyDuckerTests {
    @Test func ducksInThreeStepsAndRestores() async {
        let spotify = FakeSpotify(volume: 80)
        let ducker = SpotifyDucker(runner: spotify, isSpotifyRunning: { true }, clock: InstantClock())
        await ducker.duck()
        #expect(spotify.sets == [64, 47, 30])
        #expect(await ducker.isDucked)
        #expect(await ducker.savedVolume == 80)

        await ducker.duck()  // idempotent
        #expect(spotify.sets.count == 3)

        await ducker.restore()
        await ducker.waitForRestore()
        #expect(spotify.sets == [64, 47, 30, 46, 63, 80])
        #expect(spotify.volume == 80)
        #expect(await ducker.isDucked == false)
    }

    @Test func doesNothingWhenNotRunningOrNotPlaying() async {
        let spotify = FakeSpotify(volume: 80, playing: false)
        let notRunning = SpotifyDucker(runner: spotify, isSpotifyRunning: { false }, clock: InstantClock())
        await notRunning.duck()
        let paused = SpotifyDucker(runner: spotify, isSpotifyRunning: { true }, clock: InstantClock())
        await paused.duck()
        #expect(spotify.sets.isEmpty)
        #expect(await paused.isDucked == false)
    }

    @Test func alreadyQuietIsLeftAlone() async {
        let spotify = FakeSpotify(volume: 20)
        let ducker = SpotifyDucker(runner: spotify, isSpotifyRunning: { true }, clock: InstantClock())
        await ducker.duck()
        #expect(spotify.sets.isEmpty)
    }

    @Test func manualChangeWhileDuckedIsRespected() async {
        let spotify = FakeSpotify(volume: 90)
        let ducker = SpotifyDucker(runner: spotify, isSpotifyRunning: { true }, clock: InstantClock())
        await ducker.duck()
        spotify.setByHand(55)
        await ducker.restoreNow()
        #expect(spotify.volume == 55)
    }

    @Test func newSessionCancelsPendingRestore() async {
        let spotify = FakeSpotify(volume: 80)
        let clock = ManualClock()
        let ducker = SpotifyDucker(runner: spotify, isSpotifyRunning: { true }, clock: clock)
        // Fade steps sleep on the manual clock; advance it from a helper task.
        let pump = Task {
            while !Task.isCancelled {
                clock.advance(by: .milliseconds(100))
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
        await ducker.duck()
        pump.cancel()
        #expect(spotify.volume == 30)
        await ducker.restore()  // waits 400 ms of manual time — never advanced
        await ducker.duck()  // next session starts before the restore fires
        await ducker.waitForRestore()
        #expect(spotify.volume == 30)
        #expect(await ducker.isDucked)
    }

    @Test func scriptsNeverLaunchSpotify() {
        #expect(SpotifyDucker.readScript(onlyIfPlaying: true).hasPrefix("if application id \"com.spotify.client\" is running"))
        #expect(SpotifyDucker.setScript(150).contains("set sound volume to 100"))
        #expect(SpotifyDucker.setScript(-3).contains("set sound volume to 0"))
    }
}
