@preconcurrency import AVFoundation
import Foundation
import OmiFoundation

/// Playback state changes of the speech node.
public enum SpeechPlaybackEvent: Sendable, Equatable {
    /// The first buffer of a run started playing.
    case started
    /// Buffer `id` finished playing (returned by `enqueue`).
    case finished(id: Int)
    /// Everything scheduled has played.
    case drained
    /// `stop(fadeMs:)` cut playback; `pending` buffers were dropped.
    case stopped(pending: Int)
}

/// The speech node API used by the TTS `SpeechQueue` (Steps 6.5, 10.1). Buffers play through the shared
/// engine so voice processing gets the echo reference. `stop(fadeMs:)` fades out for barge-in.
@AudioActor public final class SpeechPlayer {
    private let engine: AudioEngine
    private let eventSink: AsyncStream<SpeechPlaybackEvent>.Continuation
    /// Playback events. Single consumer.
    public nonisolated let events: AsyncStream<SpeechPlaybackEvent>

    private var nextID = 0
    private var pending: Set<Int> = []
    /// Bumped by `stop`, so completions from cut buffers are ignored.
    private var generation = 0
    private var stopping = false
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]

    /// Speech volume 0…1 (restored after a fade).
    public var volume: Float = 1 {
        didSet { if !stopping { engine.speechNode.volume = volume } }
    }

    public init(engine: AudioEngine) {
        self.engine = engine
        (events, eventSink) = AsyncStream.makeStream(of: SpeechPlaybackEvent.self, bufferingPolicy: .bufferingNewest(64))
        engine.addTeardownHandler { [weak self] in self?.dropAll() }
    }

    /// Whether buffers are scheduled and not yet played.
    public var isSpeaking: Bool { !pending.isEmpty }

    /// Buffers scheduled but not yet played.
    public var pendingCount: Int { pending.count }

    /// The node's format; buffers in other formats are converted (allocates — not real-time).
    public var format: AVAudioFormat { engine.speechFormat }

    /// Schedules `buffer` after anything already queued and returns its id. Throws `AUD-001` when the
    /// engine isn't running.
    @discardableResult
    public func enqueue(_ buffer: AVAudioPCMBuffer) throws(OmiError) -> Int {
        let node = engine.speechNode
        guard engine.isRunning, let avEngine = engine.avEngine, node.engine === avEngine else {
            throw OmiError(.micUnavailable, underlying: "audio engine not running")
        }
        let playable = try PCMConversion.convert(buffer, to: engine.speechFormat)
        nextID += 1
        let id = nextID
        let wasIdle = pending.isEmpty
        pending.insert(id)
        node.scheduleBuffer(
            playable, completionCallbackType: .dataPlayedBack,
            completionHandler: Self.makeCompletion(self, id: id, generation: generation))
        if !node.isPlaying {
            node.volume = volume
            node.play()
        }
        if wasIdle { eventSink.yield(.started) }
        return id
    }

    /// Schedules `buffer` and waits until it has played (or was cut by `stop`).
    public func play(_ buffer: AVAudioPCMBuffer) async throws(OmiError) {
        let id = try enqueue(buffer)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if pending.contains(id) {
                waiters[id] = continuation
            } else {
                continuation.resume()
            }
        }
    }

    /// Fades out over `fadeMs` and stops, dropping everything queued (barge-in, Esc). 📏 ≤ 100 ms
    /// from detection to silence with the default 60 ms fade.
    public func stop(fadeMs: Int = 60) async {
        let node = engine.speechNode
        guard !pending.isEmpty || node.isPlaying else { return }
        stopping = true
        let steps = max(1, fadeMs / 5)
        let start = node.volume
        if fadeMs > 0 {
            for step in 1...steps {
                node.volume = start * (1 - Float(step) / Float(steps))
                try? await Task.sleep(for: .milliseconds(fadeMs / steps))
            }
        }
        if node.engine != nil { node.stop() }
        node.volume = volume
        stopping = false
        dropAll()
    }

    /// Forgets everything scheduled (after `stop` or an engine rebuild, which discards node schedules).
    private func dropAll() {
        guard !pending.isEmpty else { return }
        let dropped = pending.count
        generation += 1
        pending.removeAll()
        for (_, waiter) in waiters { waiter.resume() }
        waiters.removeAll()
        eventSink.yield(.stopped(pending: dropped))
    }

    private func completed(id: Int, generation: Int) {
        guard generation == self.generation, pending.remove(id) != nil else { return }
        waiters.removeValue(forKey: id)?.resume()
        eventSink.yield(.finished(id: id))
        if pending.isEmpty { eventSink.yield(.drained) }
    }

    /// Built nonisolated: AVFoundation calls completions on its own thread.
    private nonisolated static func makeCompletion(
        _ owner: SpeechPlayer, id: Int, generation: Int
    ) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        return { [weak owner] _ in
            guard let owner else { return }
            Task { @AudioActor in owner.completed(id: id, generation: generation) }
        }
    }
}
