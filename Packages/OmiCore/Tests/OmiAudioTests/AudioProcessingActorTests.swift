import Foundation
import Testing
@testable import OmiAudio

@Suite struct AudioProcessingActorTests {
    private func writeRamp(_ ring: AudioRingBuffer, from start: Int, count: Int) {
        let values = (start..<(start + count)).map { Float($0) }
        values.withUnsafeBufferPointer { ring.write($0) }
    }

    /// Collects whatever the stream has buffered without waiting for more.
    private func take<T: Sendable>(_ n: Int, from stream: AsyncStream<T>) async -> [T] {
        var out: [T] = []
        var it = stream.makeAsyncIterator()
        while out.count < n, let v = await it.next() { out.append(v) }
        return out
    }

    @Test func fansOutWakeAndVadFramesFromPreRoll() async {
        let ring = AudioRingBuffer()
        let actor = AudioProcessingActor(ring: ring, drainInterval: .seconds(3_600))
        writeRamp(ring, from: 0, count: 4_000)
        // Pre-roll: wake starts 3,000 samples back; VAD from the live edge.
        let wake = await actor.frames(size: AudioFormat.wakeFrameSize, from: 1_000)
        let vad = await actor.frames(size: AudioFormat.vadFrameSize)
        #expect(await actor.subscriberCount == 2)

        writeRamp(ring, from: 4_000, count: 2_000)
        await actor.drain()

        let wakeFrames = await take(3, from: wake)  // 1,000..<4,840
        #expect(wakeFrames.map(\.startIndex) == [1_000, 2_280, 3_560])
        #expect(wakeFrames.allSatisfy { $0.samples.count == 1_280 && !$0.discontinuity })
        #expect(wakeFrames[1].samples.first == 2_280)
        #expect(wakeFrames[2].samples.last == 4_839)

        let vadFrames = await take(3, from: vad)  // 4,000..<5,536
        #expect(vadFrames.map(\.startIndex) == [4_000, 4_512, 5_024])
        #expect(vadFrames.allSatisfy { $0.samples.count == 512 })

        await actor.finishAll()
        #expect(await actor.subscriberCount == 0)
    }

    @Test func incompleteFramesWaitForMoreAudio() async {
        let ring = AudioRingBuffer()
        let actor = AudioProcessingActor(ring: ring, drainInterval: .seconds(3_600))
        let vad = await actor.frames(size: 512)
        writeRamp(ring, from: 0, count: 500)
        await actor.drain()
        writeRamp(ring, from: 500, count: 20)
        await actor.drain()
        let frames = await take(1, from: vad)
        #expect(frames.first?.startIndex == 0)
        #expect(frames.first?.samples == (0..<512).map(Float.init))
        await actor.finishAll()
    }

    @Test func laggingSubscriberGetsDiscontinuity() async throws {
        let ring = AudioRingBuffer(capacity: 2_048)
        let actor = AudioProcessingActor(ring: ring, drainInterval: .seconds(3_600))
        let stream = await actor.frames(size: 512, from: 0)
        writeRamp(ring, from: 0, count: 10_000)  // laps the ring
        await actor.drain()
        let frames = await take(4, from: stream)
        let first = try #require(frames.first)
        #expect(first.discontinuity)
        #expect(first.startIndex == Int64(10_000 - 2_048))
        #expect(frames.dropFirst().allSatisfy { !$0.discontinuity })
        await actor.finishAll()
    }

    @Test func chunksDeliverEverythingNew() async {
        let ring = AudioRingBuffer()
        let actor = AudioProcessingActor(ring: ring, drainInterval: .seconds(3_600))
        let chunks = await actor.chunks(maxSize: 1_000)
        writeRamp(ring, from: 0, count: 2_500)
        await actor.drain()
        let got = await take(3, from: chunks)
        #expect(got.map(\.samples.count) == [1_000, 1_000, 500])
        #expect(got.map(\.startIndex) == [0, 1_000, 2_000])
        await actor.finishAll()
    }

    @Test func levelsEvery20Ms() async {
        let ring = AudioRingBuffer()
        let actor = AudioProcessingActor(ring: ring, drainInterval: .seconds(3_600))
        let levels = await actor.levels()
        let tone = TestSignals.sine(frequency: 500, sampleRate: 16_000, seconds: 0.06, amplitude: 0.5)
        tone.withUnsafeBufferPointer { ring.write($0) }
        await actor.drain()
        let got = await take(3, from: levels)
        #expect(got.map(\.sampleIndex) == [0, 320, 640])
        #expect(got[2].smoothed > got[0].smoothed)
        #expect(abs(got[2].rms - 0.3536) < 0.01)
        await actor.finishAll()
    }

    @Test func drainLoopRunsOnlyWithSubscribers() async throws {
        let ring = AudioRingBuffer()
        let actor = AudioProcessingActor(ring: ring, drainInterval: .milliseconds(5))
        #expect(await actor.isDraining == false)
        let stream = await actor.frames(size: 160)
        #expect(await actor.isDraining)
        writeRamp(ring, from: 0, count: 320)
        let frames = await take(2, from: stream)  // delivered by the loop, no manual drain
        #expect(frames.map(\.startIndex) == [0, 160])
        await actor.finishAll()
        #expect(await actor.isDraining == false)
    }
}
