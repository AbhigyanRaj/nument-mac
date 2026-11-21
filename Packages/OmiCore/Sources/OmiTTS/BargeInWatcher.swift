import Foundation
import OmiAudio
import OmiFoundation

/// Where Omi's voice comes out. Speakers leak more echo into the mic than headphones.
public enum OutputRoute: String, Sendable, Codable, CaseIterable {
    /// AirPods and other headphones (Bluetooth, wired jack).
    case headphones
    /// The MacBook's own speakers: most echo, strictest thresholds.
    case builtInSpeakers
    /// Monitor/USB/AirPlay speakers.
    case externalSpeakers

    /// Best guess from the default output device. Built-in output is treated as speakers (the wired jack
    /// can't be told apart reliably), which is the safe, stricter choice.
    public static func from(_ device: AudioDevice?) -> OutputRoute {
        guard let device else { return .builtInSpeakers }
        switch device.transport {
        // USB audio on a laptop is almost always a headset or a headphone DAC: no speaker echo into the mic.
        case .bluetooth, .bluetoothLE, .usb: return .headphones
        case .builtIn: return .builtInSpeakers
        default: return .externalSpeakers
        }
    }

    /// The current default output device's route.
    public static func current() -> OutputRoute { from(AudioDevices.defaultOutputDevice()) }
}

/// Thresholds for one route (Steps 7.4, 10.8).
public struct BargeInThresholds: Sendable, Equatable {
    /// VAD speech probability a frame needs.
    public var minProbability: Float
    /// Continuous qualifying speech needed.
    public var minSpeechMs: Int
    /// The mic must be this many times louder than the echo expected from playback (linear RMS ratio).
    public var energyRatio: Float
    /// Absolute mic floor (linear RMS) so room noise never counts.
    public var minMicLevel: Float
    /// One short dip below the thresholds (Silero flicker) doesn't break a run.
    public var toleranceMs: Int
    /// Echo cancellation converges in a few hundred ms: ignore the start of each reply.
    public var ignoreInitialMs: Int
    /// Starting estimate of how much playback leaks into the mic (linear RMS gain).
    public var initialEchoGain: Float

    public init(
        minProbability: Float, minSpeechMs: Int, energyRatio: Float, minMicLevel: Float = 0.003,
        toleranceMs: Int = 40, ignoreInitialMs: Int = 250, initialEchoGain: Float
    ) {
        self.minProbability = minProbability
        self.minSpeechMs = minSpeechMs
        self.energyRatio = energyRatio
        self.minMicLevel = minMicLevel
        self.toleranceMs = toleranceMs
        self.ignoreInitialMs = ignoreInitialMs
        self.initialEchoGain = initialEchoGain
    }

    /// Headphones: P ≥ 0.7 for ≥ 200 ms, mic ≥ 2× expected echo.
    public static let headphones = BargeInThresholds(
        minProbability: 0.7, minSpeechMs: 200, energyRatio: 2, initialEchoGain: 0.02)
    /// Built-in speakers: P ≥ 0.85 for ≥ 300 ms, mic ≥ 4× expected echo.
    public static let builtInSpeakers = BargeInThresholds(
        minProbability: 0.85, minSpeechMs: 300, energyRatio: 4, minMicLevel: 0.006, initialEchoGain: 0.3)
    /// External speakers: between the two.
    public static let externalSpeakers = BargeInThresholds(
        minProbability: 0.8, minSpeechMs: 260, energyRatio: 3, minMicLevel: 0.005, initialEchoGain: 0.2)

    public static func forRoute(_ route: OutputRoute) -> BargeInThresholds {
        switch route {
        case .headphones: return .headphones
        case .builtInSpeakers: return .builtInSpeakers
        case .externalSpeakers: return .externalSpeakers
        }
    }

    /// One step stricter after a false barge-in (Step 10.8: "requires stronger evidence for the rest of the session").
    public func stricter() -> BargeInThresholds {
        var t = self
        t.minProbability = min(0.95, minProbability + 0.05)
        t.minSpeechMs = minSpeechMs + 100
        t.energyRatio = energyRatio * 1.5
        return t
    }
}

/// One analysis frame while Omi speaks: VAD on the echo-cancelled mic plus mic and playback levels.
public struct BargeInFrame: Sendable, Equatable {
    public var probability: Float
    /// Mic RMS (linear) of this frame.
    public var micLevel: Float
    /// RMS (linear) of what Omi was playing during this frame.
    public var playbackLevel: Float
    public var durationMs: Int

    public init(probability: Float, micLevel: Float, playbackLevel: Float, durationMs: Int = 32) {
        self.probability = probability
        self.micLevel = micLevel
        self.playbackLevel = playbackLevel
        self.durationMs = durationMs
    }
}

public enum BargeInEvent: Sendable, Equatable {
    /// The owner started talking over Omi. `startMs` is when the qualifying speech began (ms since
    /// `begin()`), so listening can take pre-roll from there.
    case bargeIn(startMs: Int)
}

/// Pure barge-in decision logic (Steps 7.4, 10.8). Feed one frame per VAD hop while Omi speaks; the app
/// stops the `SpeechQueue` on `.bargeIn`. A Control tap is the keyboard barge-in and bypasses this.
///
/// A frame counts as the owner talking when VAD probability, absolute mic level and the mic-to-expected-echo
/// ratio all pass. The echo gain (how much playback leaks into the mic) is learned on frames where VAD
/// says nobody's talking. The first 250 ms of each reply are ignored while echo cancellation converges.
public struct BargeInWatcher: Sendable {
    public private(set) var route: OutputRoute
    public private(set) var thresholds: BargeInThresholds
    /// How many false barge-ins tightened the thresholds this session.
    public private(set) var strictness = 0
    public private(set) var echoGain: Float

    public private(set) var elapsedMs = 0
    private var runMs = 0
    private var runStartMs = 0
    private var dipMs = 0
    public private(set) var triggered = false

    public init(route: OutputRoute, thresholds: BargeInThresholds? = nil) {
        self.route = route
        let t = thresholds ?? .forRoute(route)
        self.thresholds = t
        self.echoGain = t.initialEchoGain
    }

    /// Call when Omi starts a reply (resets timing; keeps learned echo gain and session strictness).
    public mutating func begin() {
        elapsedMs = 0
        runMs = 0
        dipMs = 0
        triggered = false
    }

    /// The output device changed mid-session.
    public mutating func setRoute(_ newRoute: OutputRoute) {
        guard newRoute != route else { return }
        route = newRoute
        var t = BargeInThresholds.forRoute(newRoute)
        for _ in 0..<strictness { t = t.stricter() }
        thresholds = t
        echoGain = t.initialEchoGain
        begin()
    }

    /// The owner (or the agent) judged the last barge-in false: tighten for the rest of the session.
    public mutating func noteFalseBargeIn() {
        strictness += 1
        thresholds = thresholds.stricter()
        Log.event(.tts, "barge_in_stricter", ["level": .count(strictness)], level: .notice)
    }

    /// Whether one frame looks like the owner speaking (exposed for tests and diagnostics).
    public func qualifies(_ f: BargeInFrame) -> Bool {
        guard f.probability >= thresholds.minProbability, f.micLevel >= thresholds.minMicLevel else { return false }
        let expectedEcho = echoGain * f.playbackLevel
        return f.micLevel >= expectedEcho * thresholds.energyRatio
    }

    public mutating func process(_ f: BargeInFrame) -> BargeInEvent? {
        let frameStart = elapsedMs
        elapsedMs += f.durationMs
        learnEcho(f)
        guard !triggered else { return nil }
        if frameStart < thresholds.ignoreInitialMs {
            runMs = 0
            dipMs = 0
            return nil
        }
        if qualifies(f) {
            if runMs == 0 { runStartMs = frameStart }
            runMs += f.durationMs
            dipMs = 0
        } else if runMs > 0 {
            dipMs += f.durationMs
            if dipMs > thresholds.toleranceMs {
                runMs = 0
                dipMs = 0
            }
        }
        if runMs >= thresholds.minSpeechMs {
            triggered = true
            return .bargeIn(startMs: runStartMs)
        }
        return nil
    }

    /// Learns the playback→mic leak on frames where nobody is talking.
    private mutating func learnEcho(_ f: BargeInFrame) {
        guard f.probability < 0.3, f.playbackLevel > 0.001 else { return }
        let observed = min(max(f.micLevel / f.playbackLevel, 0.005), 2)
        echoGain = 0.9 * echoGain + 0.1 * observed
    }
}
