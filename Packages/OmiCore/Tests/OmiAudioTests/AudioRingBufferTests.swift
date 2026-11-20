import Foundation
import Testing
@testable import OmiAudio

@Suite struct AudioRingBufferTests {
    /// Writes 0, 1, 2, … so every sample's value equals its index.
    private func writeRamp(_ ring: AudioRingBuffer, from start: Int, count: Int) {
        let values = (start..<(start + count)).map { Float($0) }
        values.withUnsafeBufferPointer { ring.write($0) }
    }

    private func read(_ ring: AudioRingBuffer, from index: Int64, count: Int) -> (AudioRingBuffer.ReadResult, [Float]) {
        var out = [Float](repeating: -1, count: count)
        let result = out.withUnsafeMutableBufferPointer { ring.read(from: index, into: $0) }
        return (result, Array(out.prefix(result.count)))
    }

    @Test func defaultCapacityIs120SecondsAt16k() {
        let ring = AudioRingBuffer()
        #expect(ring.capacity == 1_920_000)
        #expect(ring.endIndex == 0)
        #expect(ring.startIndex == 0)
    }

    @Test func readFromIndexBeforeWrap() {
        let ring = AudioRingBuffer(capacity: 100)
        writeRamp(ring, from: 0, count: 60)
        let (r, samples) = read(ring, from: 10, count: 20)
        #expect(r == .init(startIndex: 10, count: 20, skipped: 0))
        #expect(samples == (10..<30).map(Float.init))
        // Asking for more than is available returns what exists.
        let (r2, s2) = read(ring, from: 50, count: 40)
        #expect(r2.count == 10)
        #expect(s2 == (50..<60).map(Float.init))
        #expect(r2.nextIndex == 60)
        // Nothing written yet at or after the end.
        #expect(read(ring, from: 60, count: 10).0.count == 0)
        #expect(read(ring, from: 500, count: 10).0.count == 0)
    }

    @Test func wraparoundKeepsMonotonicIndices() {
        let ring = AudioRingBuffer(capacity: 100)
        var written = 0
        for chunk in [30, 30, 30, 30, 30, 30, 30, 37] {  // 247 samples, wraps twice
            writeRamp(ring, from: written, count: chunk)
            written += chunk
        }
        #expect(ring.endIndex == 247)
        #expect(ring.startIndex == 147)
        // A read spanning the physical wrap point (index 200 → slot 0).
        let (r, samples) = read(ring, from: 190, count: 30)
        #expect(r == .init(startIndex: 190, count: 30, skipped: 0))
        #expect(samples == (190..<220).map(Float.init))
        // The whole retained window.
        let (all, allSamples) = read(ring, from: 147, count: 100)
        #expect(all.count == 100)
        #expect(allSamples == (147..<247).map(Float.init))
    }

    @Test func overwrittenAudioIsClampedAndReported() {
        let ring = AudioRingBuffer(capacity: 100)
        writeRamp(ring, from: 0, count: 250)
        let (r, samples) = read(ring, from: 20, count: 10)
        #expect(r.startIndex == 150)
        #expect(r.skipped == 130)
        #expect(samples == (150..<160).map(Float.init))
    }

    @Test func writeLargerThanCapacityKeepsNewest() {
        let ring = AudioRingBuffer(capacity: 64)
        writeRamp(ring, from: 0, count: 10)
        writeRamp(ring, from: 10, count: 200)
        #expect(ring.endIndex == 210)
        let (r, samples) = read(ring, from: 0, count: 64)
        #expect(r.startIndex == 146)
        #expect(samples == (146..<210).map(Float.init))
    }

    @Test func preRollBoundaries() {
        let ring = AudioRingBuffer()
        writeRamp(ring, from: 0, count: 16_000)  // 1 s
        // Control tap: 300 ms before the release = 4,800 samples.
        #expect(ring.preRollIndex(milliseconds: 300) == 11_200)
        // Relative to an earlier reference (wake phrase end at 0.5 s).
        #expect(ring.preRollIndex(milliseconds: 300, before: 8_000) == 3_200)
        // Clamped at the oldest retained sample.
        #expect(ring.preRollIndex(milliseconds: 5_000) == 0)
        // A reference in the future is treated as "now".
        #expect(ring.preRollIndex(milliseconds: 0, before: 99_999) == 16_000)

        let small = AudioRingBuffer(capacity: 1_600)  // 100 ms
        writeRamp(small, from: 0, count: 16_000)
        #expect(small.preRollIndex(milliseconds: 300) == 14_400)  // clamped to startIndex
        let (start, samples) = small.copy(from: small.preRollIndex(milliseconds: 300), to: small.endIndex)
        #expect(start == 14_400)
        #expect(samples.count == 1_600)
        #expect(samples.first == 14_400)
    }

    @Test func copyRange() {
        let ring = AudioRingBuffer(capacity: 100)
        writeRamp(ring, from: 0, count: 130)
        let (start, samples) = ring.copy(from: 40, to: 70)
        #expect(start == 40)
        #expect(samples == (40..<70).map(Float.init))
        #expect(ring.copy(from: 0, to: 10).samples.isEmpty)  // overwritten
        #expect(ring.copy(from: 120, to: 999).samples == (120..<130).map(Float.init))
    }

    /// One producer thread and one reader racing; every sample read must equal its index.
    @Test func concurrentProducerConsumerNeverReturnsTornData() async {
        let ring = AudioRingBuffer(capacity: 4_096)
        let total = 2_000_000
        let producer = Thread {
            var chunk = [Float](repeating: 0, count: 160)
            var next = 0
            while next < total {
                let n = min(chunk.count, total - next)
                for i in 0..<n { chunk[i] = Float(next + i) }
                chunk.withUnsafeBufferPointer { ring.write(UnsafeBufferPointer(rebasing: $0[0..<n])) }
                next += n
            }
        }
        producer.start()

        var index: Int64 = 0
        var mismatches = 0
        var skippedTotal: Int64 = 0
        var reads = 0
        var buffer = [Float](repeating: 0, count: 512)
        while index < Int64(total) {
            let result = buffer.withUnsafeMutableBufferPointer { ring.read(from: index, into: $0) }
            skippedTotal += result.skipped
            for i in 0..<result.count where buffer[i] != Float(result.startIndex + Int64(i)) {
                mismatches += 1
            }
            index = result.nextIndex
            reads += 1
            if result.count == 0 { await Task.yield() }
        }
        #expect(mismatches == 0)
        #expect(reads > 0)
        #expect(index == Int64(total))
        _ = skippedTotal  // lapping is allowed; torn data is not
    }
}
