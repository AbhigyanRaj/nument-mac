import Foundation
import Synchronization
import Testing
@testable import OmiFoundation

/// Records load/unload calls; can be told to fail.
final class FakeLoader: ModelLoading {
    private let log = Mutex<[String]>([])
    private let failing = Mutex<Set<ModelID>>([])

    func load(_ model: ModelID) async throws {
        if failing.withLock({ $0.contains(model) }) { throw OmiError(.asrModelLoadFailed) }
        log.withLock { $0.append("load \(model)") }
    }

    func unload(_ model: ModelID) async {
        log.withLock { $0.append("unload \(model)") }
    }

    func fail(_ model: ModelID) { failing.withLock { _ = $0.insert(model) } }
    var calls: [String] { log.withLock { $0 } }
}

@Suite struct LeaseBookTests {
    @Test func countsAndIdle() {
        var book = LeaseBook()
        let t0 = Date(epochMilliseconds: 1_000)
        let needsLoad = book.acquire(.qwenASR)
        #expect(needsLoad)
        book.markLoaded(.qwenASR, now: t0)
        let needsLoadAgain = book.acquire(.qwenASR)
        #expect(!needsLoadAgain)
        #expect(book.leases(for: .qwenASR) == 2)
        let r1 = book.release(.qwenASR, now: t0)
        let r2 = book.release(.qwenASR, now: t0)
        #expect(r1 == .stillLeased)
        #expect(r2 == .becameIdle)
        #expect(book.expired(now: t0.addingTimeInterval(299), timeout: .seconds(300)).isEmpty)
        #expect(book.expired(now: t0.addingTimeInterval(300), timeout: .seconds(300)) == [.qwenASR])
    }

    @Test func extraReleaseNeverGoesNegative() {
        var book = LeaseBook()
        _ = book.release(.kokoro, now: Date())
        #expect(book.leases(for: .kokoro) == 0)
    }

    @Test func pressureVictims() {
        var book = LeaseBook()
        let now = Date()
        for model in [ModelID.qwenASR, .kokoro, .sileroVAD, .wakeHey] {
            _ = book.acquire(model)
            book.markLoaded(model, now: now)
        }
        _ = book.release(.kokoro, now: now)
        _ = book.release(.sileroVAD, now: now)
        // warning: only unleased models, pinned included.
        var warning = book
        let warned = warning.pressureVictims(.warning, pinned: ModelID.pinnedUnderPressure)
        #expect(warned == [ModelID.kokoro, .sileroVAD])
        // critical: unleased non-pinned now; leased non-pinned flagged for unload on release.
        let critical = book.pressureVictims(.critical, pinned: ModelID.pinnedUnderPressure)
        #expect(critical == [.kokoro])
        #expect(book.unloadOnRelease == [.qwenASR])
        let asr = book.release(.qwenASR, now: now)
        let wake = book.release(.wakeHey, now: now)
        #expect(asr == .unloadNow)
        #expect(wake == .becameIdle)
    }
}

@Suite struct LeasedModelManagerTests {
    @Test func loadsOnceAndUnloadsAfterIdleTimeout() async throws {
        let clock = ManualClock()
        let loader = FakeLoader()
        let manager = LeasedModelManager(loader: loader, clock: clock, idleTimeout: .seconds(300))

        let a = try await manager.acquire(.qwenASR)
        let b = try await manager.acquire(.qwenASR)
        #expect(loader.calls == ["load qwen3-asr"])
        await a.release()
        await a.release()  // ignored
        #expect(await manager.bookkeeping.leases(for: .qwenASR) == 1)
        await b.release()
        #expect(await eventually { clock.sleeperCount == 1 })

        clock.advance(by: .seconds(299))
        await manager.sweep()
        #expect(await manager.loadedModels() == [.qwenASR])

        clock.advance(by: .seconds(1))
        #expect(await eventually { await manager.loadedModels().isEmpty })
        #expect(loader.calls == ["load qwen3-asr", "unload qwen3-asr"])
    }

    @Test func reacquireCancelsIdleTimer() async throws {
        let clock = ManualClock()
        let loader = FakeLoader()
        let manager = LeasedModelManager(loader: loader, clock: clock, idleTimeout: .seconds(300))
        let first = try await manager.acquire(.kokoro)
        await first.release()
        #expect(await eventually { clock.sleeperCount == 1 })
        clock.advance(by: .seconds(200))
        let second = try await manager.acquire(.kokoro)
        #expect(await eventually { clock.sleeperCount == 0 })  // timer cancelled
        clock.advance(by: .seconds(200))
        await manager.sweep()
        #expect(await manager.loadedModels() == [.kokoro])
        #expect(loader.calls == ["load kokoro"])
        await second.release()
    }

    @Test func prewarmLoadsWithoutLeaseAndExpires() async {
        let clock = ManualClock()
        let loader = FakeLoader()
        let manager = LeasedModelManager(loader: loader, clock: clock, idleTimeout: .seconds(60))
        await manager.prewarm([.qwenASR, .smartTurn])
        #expect(await manager.loadedModels() == [.qwenASR, .smartTurn])
        clock.advance(by: .seconds(60))
        #expect(await eventually { await manager.loadedModels().isEmpty })
    }

    @Test func memoryPressure() async throws {
        let clock = ManualClock()
        let loader = FakeLoader()
        let manager = LeasedModelManager(loader: loader, clock: clock, idleTimeout: .seconds(300))
        let vad = try await manager.acquire(.sileroVAD)
        let asr = try await manager.acquire(.qwenASR)
        let tts = try await manager.acquire(.kokoro)
        await tts.release()

        await manager.handleMemoryPressure(.critical)
        #expect(await manager.loadedModels() == [.sileroVAD, .qwenASR])  // leased ASR survives until released
        await asr.release()
        #expect(await manager.loadedModels() == [.sileroVAD])
        await vad.release()

        await manager.handleMemoryPressure(.warning)
        #expect(await manager.loadedModels().isEmpty)
    }

    @Test func loadFailureThrowsAndLeavesNoLease() async {
        let clock = ManualClock()
        let loader = FakeLoader()
        loader.fail(.embedding)
        let manager = LeasedModelManager(loader: loader, clock: clock)
        await #expect(throws: OmiError.self) { _ = try await manager.acquire(.embedding) }
        #expect(await manager.bookkeeping.leases(for: .embedding) == 0)
        #expect(await manager.loadedModels().isEmpty)
    }
}
