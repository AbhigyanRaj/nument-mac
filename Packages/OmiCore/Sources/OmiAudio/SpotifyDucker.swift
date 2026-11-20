import AppKit
import Foundation
import OmiFoundation

/// Runs AppleScript source and returns the result's string value. The app injects its shared serial
/// `ScriptExecutor` (D.3); `NSAppleScriptRunner` is the standalone default.
public protocol AppleScriptRunning: Sendable {
    func run(_ source: String) async throws(OmiError) -> String?
}

/// Serial NSAppleScript executor (NSAppleScript is not thread-safe, so everything goes through one actor).
public actor NSAppleScriptRunner: AppleScriptRunning {
    public init() {}

    public func run(_ source: String) throws(OmiError) -> String? {
        guard let script = NSAppleScript(source: source) else {
            throw OmiError(.internalError, underlying: "AppleScript did not compile")
        }
        var errorInfo: NSDictionary?
        let result = script.executeAndReturnError(&errorInfo)
        if let errorInfo {
            let number = (errorInfo[NSAppleScript.errorNumber] as? Int) ?? 0
            // -1743: not authorized to send Apple events (Automation permission).
            if number == -1743 { throw OmiError.permission(.automation, app: "Spotify") }
            throw OmiError(.appNotAvailable, underlying: "AppleScript error \(number)")
        }
        return result.stringValue
    }
}

/// Polite ducking (Step 6.6): while Omi listens or speaks, lower Spotify to 30 % with a 3-step fade,
/// remember the old volume, and restore it 400 ms after the session ends. Never touches the system
/// output volume. Does nothing when Spotify isn't running or isn't playing (never launches it).
public actor SpotifyDucker {
    public static let bundleID = "com.spotify.client"

    public struct Options: Sendable {
        /// Target volume while ducked (Spotify's 0…100 scale).
        public var duckedVolume: Int = 30
        public var fadeSteps: Int = 3
        public var stepInterval: Duration = .milliseconds(60)
        public var restoreDelay: Duration = .milliseconds(400)
        public init() {}
    }

    private let runner: any AppleScriptRunning
    private let isSpotifyRunning: @Sendable () -> Bool
    private let clock: any OmiClock
    public let options: Options

    /// Volume before ducking; nil when not ducked.
    public private(set) var savedVolume: Int?
    /// The volume we last set (to detect the owner changing it by hand while ducked).
    private var appliedVolume: Int?
    private var restoreTask: Task<Void, Never>?

    public init(
        runner: any AppleScriptRunning = NSAppleScriptRunner(),
        isSpotifyRunning: @escaping @Sendable () -> Bool = SpotifyDucker.spotifyIsRunning,
        clock: any OmiClock = SystemClock(),
        options: Options = Options()
    ) {
        self.runner = runner
        self.isSpotifyRunning = isSpotifyRunning
        self.clock = clock
        self.options = options
    }

    public var isDucked: Bool { savedVolume != nil }

    /// Ducks if Spotify is playing. Idempotent; cancels a pending restore (a new session started).
    public func duck() async {
        if let restoreTask {
            restoreTask.cancel()
            self.restoreTask = nil
            if savedVolume != nil { return }  // still ducked from the previous session
        }
        guard savedVolume == nil, isSpotifyRunning() else { return }
        do {
            guard let current = try await readVolumeIfPlaying() else { return }
            guard current > options.duckedVolume else { return }
            savedVolume = current
            try await fade(from: current, to: options.duckedVolume)
            appliedVolume = options.duckedVolume
            Log.event(.audio, "spotify_ducked", ["from": .count(current)])
        } catch {
            Log.error(.audio, error, context: "spotify_duck_failed")
        }
    }

    /// Restores the saved volume after `restoreDelay` (smooth fade). Calling `duck()` before the delay
    /// elapses cancels the restore.
    public func restore() {
        guard savedVolume != nil, restoreTask == nil else { return }
        let delay = options.restoreDelay
        let clock = clock
        restoreTask = Task {
            do {
                try await clock.sleep(for: delay)
            } catch {
                return
            }
            await self.performRestore()
        }
    }

    /// Restores immediately (app quitting).
    public func restoreNow() async {
        restoreTask?.cancel()
        restoreTask = nil
        await performRestore()
    }

    /// Waits for a scheduled restore to finish (tests).
    public func waitForRestore() async {
        await restoreTask?.value
    }

    private func performRestore() async {
        defer { restoreTask = nil }
        guard let saved = savedVolume else { return }
        savedVolume = nil
        let applied = appliedVolume
        appliedVolume = nil
        guard isSpotifyRunning() else { return }
        do {
            guard let current = try await readVolume() else { return }
            // The owner changed the volume by hand while ducked: respect it.
            if let applied, abs(current - applied) > 2 { return }
            try await fade(from: current, to: saved)
            Log.event(.audio, "spotify_restored", ["to": .count(saved)])
        } catch {
            Log.error(.audio, error, context: "spotify_restore_failed")
        }
    }

    private func fade(from: Int, to: Int) async throws(OmiError) {
        let steps = max(1, options.fadeSteps)
        for step in 1...steps {
            let value = from + (to - from) * step / steps
            try await setVolume(value)
            if step < steps { try? await clock.sleep(for: options.stepInterval) }
        }
    }

    // MARK: AppleScript

    static func readScript(onlyIfPlaying: Bool) -> String {
        let body =
            onlyIfPlaying
            ? "if player state is playing then return (sound volume as string)"
            : "return (sound volume as string)"
        return """
            if application id "\(bundleID)" is running then
                tell application id "\(bundleID)"
                    \(body)
                end tell
            end if
            return ""
            """
    }

    static func setScript(_ volume: Int) -> String {
        let v = min(max(volume, 0), 100)
        return """
            if application id "\(bundleID)" is running then
                tell application id "\(bundleID)" to set sound volume to \(v)
            end if
            """
    }

    private func readVolumeIfPlaying() async throws(OmiError) -> Int? {
        try await runner.run(Self.readScript(onlyIfPlaying: true)).flatMap { Int($0) }
    }

    private func readVolume() async throws(OmiError) -> Int? {
        try await runner.run(Self.readScript(onlyIfPlaying: false)).flatMap { Int($0) }
    }

    private func setVolume(_ value: Int) async throws(OmiError) {
        _ = try await runner.run(Self.setScript(value))
    }

    /// True when Spotify is running (checked without Apple events, so it never launches Spotify).
    public static let spotifyIsRunning: @Sendable () -> Bool = {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }
}
