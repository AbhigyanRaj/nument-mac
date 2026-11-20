import Foundation
import OmiFoundation

/// A fixed-size block of 16 kHz mono samples taken from the ring buffer.
public struct AudioFrame: Sendable, Equatable {
    /// Ring-buffer index of `samples[0]`.
    public let startIndex: Int64
    public let samples: [Float]
    /// True when audio between the previous frame and this one was lost (the consumer fell more than
    /// the ring's capacity behind). Stateful consumers (Silero, wake) should reset on it.
    public let discontinuity: Bool

    public init(startIndex: Int64, samples: [Float], discontinuity: Bool = false) {
        self.startIndex = startIndex
        self.samples = samples
        self.discontinuity = discontinuity
    }

    /// One past the last sample.
    public var endIndex: Int64 { startIndex + Int64(samples.count) }
}

/// Drains the ring buffer every 20 ms and fans out to subscribers via `AsyncStream` (Step 6.3).
///
/// | Subscriber | API |
/// |---|---|
/// | Wake (1,280 samples) | `frames(size: AudioFormat.wakeFrameSize)` |
/// | VAD (512 samples) | `frames(size: AudioFormat.vadFrameSize)` |
/// | Live ASR / meeting recorder | `chunks()` (whatever arrived, ≥ 1 sample) |
/// | Level meter | `levels()` (one `AudioLevel` per 20 ms) |
///
/// Each subscriber has its own read index, so it can start in the past (`from:` = pre-roll) and a
/// slow subscriber never holds back the others. The drain loop runs only while someone is subscribed.
public actor AudioProcessingActor {
    public nonisolated let ring: AudioRingBuffer
    public let drainInterval: Duration

    private enum Kind {
        case frames(size: Int, AsyncStream<AudioFrame>.Continuation)
        case chunks(maxSize: Int, AsyncStream<AudioFrame>.Continuation)
        case levels(LevelMeter, AsyncStream<AudioLevel>.Continuation)
    }

    private struct Subscriber {
        var kind: Kind
        var nextIndex: Int64
    }

    private var subscribers: [UInt64: Subscriber] = [:]
    private var nextID: UInt64 = 0
    private var loop: Task<Void, Never>?
    private var levelScratch: [Float] = Array(repeating: 0, count: AudioFormat.levelBlockSize)

    public init(ring: AudioRingBuffer, drainInterval: Duration = .milliseconds(20)) {
        self.ring = ring
        self.drainInterval = drainInterval
    }

    /// Number of live subscribers.
    public var subscriberCount: Int { subscribers.count }

    /// Whether the periodic drain loop is running.
    public var isDraining: Bool { loop != nil }

    // MARK: Subscriptions

    /// Fixed-size frames (wake: 1,280; VAD: 512). Starts at `from` (pre-roll) or at the live edge.
    /// `bufferLimit` caps undelivered frames; the oldest are dropped if the consumer stalls.
    public func frames(size: Int, from start: Int64? = nil, bufferLimit: Int = 64) -> AsyncStream<AudioFrame> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: AudioFrame.self, bufferingPolicy: .bufferingNewest(max(1, bufferLimit)))
        add(.frames(size: max(1, size), continuation), start: start, continuation: continuation)
        return stream
    }

    /// Variable-size chunks of everything new since the last drain (≤ `maxSize` samples each).
    public func chunks(from start: Int64? = nil, maxSize: Int = 16_000, bufferLimit: Int = 256) -> AsyncStream<AudioFrame> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: AudioFrame.self, bufferingPolicy: .bufferingNewest(max(1, bufferLimit)))
        add(.chunks(maxSize: max(1, maxSize), continuation), start: start, continuation: continuation)
        return stream
    }

    /// Smoothed RMS levels, one per 20 ms block, for the panel/capsule meter.
    public func levels(meter: LevelMeter = LevelMeter()) -> AsyncStream<AudioLevel> {
        let (stream, continuation) = AsyncStream.makeStream(of: AudioLevel.self, bufferingPolicy: .bufferingNewest(8))
        let id = register(Subscriber(kind: .levels(meter, continuation), nextIndex: ring.endIndex))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.remove(id) }
        }
        return stream
    }

    /// Ends every subscription and stops the loop.
    public func finishAll() {
        for (_, sub) in subscribers { finish(sub.kind) }
        subscribers.removeAll()
        stopLoop()
    }

    // MARK: Draining

    /// One drain pass: delivers every complete frame to every subscriber. Called by the loop every
    /// `drainInterval`; tests call it directly.
    public func drain() {
        guard !subscribers.isEmpty else { return }
        for id in subscribers.keys.sorted() {
            guard var sub = subscribers[id] else { continue }
            switch sub.kind {
            case .frames(let size, let continuation):
                deliverFrames(size: size, exact: true, sub: &sub, continuation: continuation)
            case .chunks(let maxSize, let continuation):
                deliverFrames(size: maxSize, exact: false, sub: &sub, continuation: continuation)
            case .levels(var meter, let continuation):
                deliverLevels(meter: &meter, sub: &sub, continuation: continuation)
                sub.kind = .levels(meter, continuation)
            }
            subscribers[id] = sub
        }
    }

    // MARK: - Private

    private func add(_ kind: Kind, start: Int64?, continuation: AsyncStream<AudioFrame>.Continuation) {
        let begin = start.map { max($0, ring.startIndex) } ?? ring.endIndex
        let id = register(Subscriber(kind: kind, nextIndex: begin))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.remove(id) }
        }
    }

    private func register(_ sub: Subscriber) -> UInt64 {
        nextID += 1
        subscribers[nextID] = sub
        startLoopIfNeeded()
        return nextID
    }

    private func remove(_ id: UInt64) {
        subscribers[id] = nil
        if subscribers.isEmpty { stopLoop() }
    }

    private func finish(_ kind: Kind) {
        switch kind {
        case .frames(_, let c), .chunks(_, let c): c.finish()
        case .levels(_, let c): c.finish()
        }
    }

    private func deliverFrames(
        size: Int, exact: Bool, sub: inout Subscriber, continuation: AsyncStream<AudioFrame>.Continuation
    ) {
        while true {
            let end = ring.endIndex
            let oldest = ring.startIndex
            var lost = false
            if sub.nextIndex < oldest {
                sub.nextIndex = oldest
                lost = true
            }
            let available = end - sub.nextIndex
            if available <= 0 || (exact && available < Int64(size)) { return }
            let want = exact ? size : Int(min(available, Int64(size)))
            var result = AudioRingBuffer.ReadResult(startIndex: sub.nextIndex, count: 0, skipped: 0)
            let samples = [Float](unsafeUninitializedCapacity: want) { buffer, initialized in
                result = ring.read(from: sub.nextIndex, into: buffer)
                initialized = result.count
            }
            if result.count == 0 { return }
            if exact && result.count < size {
                // Lapped mid-read: realign and try again next pass.
                sub.nextIndex = result.startIndex
                return
            }
            sub.nextIndex = result.nextIndex
            continuation.yield(
                AudioFrame(startIndex: result.startIndex, samples: samples, discontinuity: lost || result.skipped > 0))
        }
    }

    private func deliverLevels(
        meter: inout LevelMeter, sub: inout Subscriber, continuation: AsyncStream<AudioLevel>.Continuation
    ) {
        let block = AudioFormat.levelBlockSize
        // Only the newest blocks matter for a meter: skip anything older than ~100 ms.
        let end = ring.endIndex
        let newestStart = end - Int64(block * 5)
        if sub.nextIndex < newestStart { sub.nextIndex = max(newestStart, ring.startIndex) }
        var last: AudioLevel?
        while end - sub.nextIndex >= Int64(block) {
            let result = levelScratch.withUnsafeMutableBufferPointer { ring.read(from: sub.nextIndex, into: $0) }
            guard result.count == block else { break }
            last = levelScratch.withUnsafeBufferPointer { meter.process($0, sampleIndex: result.startIndex) }
            sub.nextIndex = result.nextIndex
            if let level = last { continuation.yield(level) }
        }
    }

    private func startLoopIfNeeded() {
        guard loop == nil else { return }
        let interval = drainInterval
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.drain()
                try? await Task.sleep(for: interval, tolerance: .milliseconds(5))
            }
        }
    }

    private func stopLoop() {
        loop?.cancel()
        loop = nil
    }
}
