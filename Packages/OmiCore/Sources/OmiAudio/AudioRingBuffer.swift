import Synchronization

/// Lock-free ring buffer of 16 kHz mono samples (Step 6.3).
///
/// - One producer (the capture tap) calls `write`. It never allocates, locks or blocks.
/// - Readers (the `AudioProcessingActor`) call `read(from:into:)` with a **monotonic sample index**:
///   sample `n` is the n-th sample ever written, across engine rebuilds, so consumers can ask for
///   "from sample N" (pre-roll, Smart Turn slices from speech start).
/// - Capacity defaults to 30 s (≈1.9 MB). Older samples are overwritten; a read that asks for
///   overwritten audio is clamped forward and reports how many samples were skipped.
///
/// Concurrency: a seqlock-style pair of atomics. The producer publishes `pendingEnd` before copying and
/// `end` after; a reader validates its copy against `pendingEnd` after an acquire fence, so it never
/// returns samples that were being overwritten during the copy.
public final class AudioRingBuffer: @unchecked Sendable {
    // @unchecked: `storage` is only written by the single producer in regions readers have been told
    // (via `pendingEnd`) not to trust; all index publication goes through atomics.

    /// Number of samples retained.
    public let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    /// One past the last fully written sample (published with release ordering).
    private let end = Atomic<Int64>(0)
    /// One past the last sample the producer may be writing right now.
    private let pendingEnd = Atomic<Int64>(0)

    /// - Parameter capacity: samples kept (default 30 s at 16 kHz).
    public init(capacity: Int = AudioFormat.samplesPerSecond * AudioFormat.ringCapacitySeconds) {
        self.capacity = max(1, capacity)
        storage = UnsafeMutablePointer<Float>.allocate(capacity: self.capacity)
        storage.initialize(repeating: 0, count: self.capacity)
    }

    deinit {
        storage.deallocate()
    }

    // MARK: Producer (real-time safe)

    /// Appends samples. Producer only; real-time safe (no allocation, no locks).
    public func write(_ samples: UnsafeBufferPointer<Float>) {
        guard let base = samples.baseAddress, samples.count > 0 else { return }
        write(base, count: samples.count)
    }

    /// Appends `count` samples from `source`. Producer only; real-time safe.
    public func write(_ source: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        let start = end.load(ordering: .relaxed)  // only the producer stores `end`
        let newEnd = start + Int64(count)
        // Only the newest `capacity` samples can survive this write.
        let keep = min(count, capacity)
        let src = source + (count - keep)
        let firstIndex = newEnd - Int64(keep)

        pendingEnd.store(newEnd, ordering: .relaxed)
        atomicMemoryFence(ordering: .releasing)  // pendingEnd becomes visible before the data stores

        let offset = Int(firstIndex % Int64(capacity))
        let firstPart = min(keep, capacity - offset)
        (storage + offset).update(from: src, count: firstPart)
        if keep > firstPart {
            storage.update(from: src + firstPart, count: keep - firstPart)
        }
        end.store(newEnd, ordering: .releasing)
    }

    // MARK: Readers

    /// One past the newest sample (the next sample to be written gets this index).
    public var endIndex: Int64 { end.load(ordering: .acquiring) }

    /// Oldest sample index still retained.
    public var startIndex: Int64 { max(0, endIndex - Int64(capacity)) }

    /// Number of samples currently readable.
    public var availableCount: Int { Int(endIndex - startIndex) }

    /// Result of a read.
    public struct ReadResult: Sendable, Equatable {
        /// Index of the first sample copied (may be later than requested if audio was overwritten).
        public let startIndex: Int64
        /// Samples copied into the destination.
        public let count: Int
        /// Samples between the requested index and `startIndex` that were lost (0 normally).
        public let skipped: Int64

        /// One past the last copied sample — pass this as the next read's index.
        public var nextIndex: Int64 { startIndex + Int64(count) }
    }

    /// Copies up to `destination.count` samples starting at sample `index`.
    ///
    /// Never allocates. Returns `count == 0` when nothing at or after `index` has been written yet.
    @discardableResult
    public func read(from index: Int64, into destination: UnsafeMutableBufferPointer<Float>) -> ReadResult {
        let requested = max(0, index)
        guard let dst = destination.baseAddress, destination.count > 0 else {
            return ReadResult(startIndex: requested, count: 0, skipped: 0)
        }
        var from = requested
        // A retry only happens when the producer laps the reader mid-copy (reader ≥ 30 s behind).
        for _ in 0..<4 {
            let available = end.load(ordering: .acquiring)
            let oldest = max(0, available - Int64(capacity))
            if from < oldest { from = oldest }
            let count = Int(max(0, min(Int64(destination.count), available - from)))
            if count == 0 {
                return ReadResult(startIndex: from, count: 0, skipped: from - requested)
            }
            copyOut(from: from, count: count, to: dst)
            atomicMemoryFence(ordering: .acquiring)
            let pending = pendingEnd.load(ordering: .relaxed)
            if from >= pending - Int64(capacity) {
                return ReadResult(startIndex: from, count: count, skipped: from - requested)
            }
            from = pending - Int64(capacity)
        }
        return ReadResult(startIndex: from, count: 0, skipped: from - requested)
    }

    /// Copies samples in `[from, to)` into a new array, clamped to what is retained. Allocates; not for
    /// real-time use. Returns the actual start index with the samples.
    public func copy(from: Int64, to: Int64) -> (startIndex: Int64, samples: [Float]) {
        let upper = min(to, endIndex)
        let lower = max(from, startIndex)
        guard upper > lower else { return (max(from, 0), []) }
        var result = ReadResult(startIndex: lower, count: 0, skipped: 0)
        let samples = [Float](unsafeUninitializedCapacity: Int(upper - lower)) { buffer, initialized in
            result = read(from: lower, into: buffer)
            initialized = result.count
        }
        return (result.startIndex, samples)
    }

    /// The index `milliseconds` before `reference` (default: now), clamped to the retained window.
    /// Use for pre-roll: Control tap → 300 ms before the release; wake → end of the wake phrase.
    public func preRollIndex(milliseconds: Int, before reference: Int64? = nil) -> Int64 {
        let ref = min(reference ?? endIndex, endIndex)
        return max(startIndex, ref - AudioFormat.samples(milliseconds: Int64(milliseconds)))
    }

    private func copyOut(from index: Int64, count: Int, to dst: UnsafeMutablePointer<Float>) {
        let offset = Int(index % Int64(capacity))
        let firstPart = min(count, capacity - offset)
        dst.update(from: storage + offset, count: firstPart)
        if count > firstPart {
            (dst + firstPart).update(from: storage, count: count - firstPart)
        }
    }
}
