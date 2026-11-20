import Foundation
import Synchronization

/// Identifies an on-device model (Appendix G registry name).
public struct ModelID: RawRepresentable, Hashable, Sendable, Codable, ExpressibleByStringLiteral,
    CustomStringConvertible
{
    public let rawValue: String

    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }

    public var description: String { rawValue }

    public static let qwenASR: ModelID = "qwen3-asr"
    public static let smartTurn: ModelID = "smart-turn"
    public static let sileroVAD: ModelID = "silero-vad"
    public static let kokoro: ModelID = "kokoro"
    public static let embedding: ModelID = "embedding-gemma"
    public static let wakeFeatures: ModelID = "wake-features"
    public static let wakeHey: ModelID = "wake-hey-omi"
    public static let wakePlain: ModelID = "wake-omi"
    public static let voiceID: ModelID = "voice-id"

    /// Models that stay loaded even under critical memory pressure (Step 3.10: wake + VAD).
    public static let pinnedUnderPressure: Set<ModelID> = [.wakeFeatures, .wakeHey, .wakePlain, .sileroVAD]
}

public enum MemoryPressureLevel: String, Sendable {
    case warning, critical
}

/// Holding a lease keeps the model loaded. Release exactly once (extra calls are ignored).
public protocol ModelLease: Sendable {
    var model: ModelID { get }
    func release() async
}

/// Lazy model lifecycle (Step 3.10). The app's implementation adds downloads + Core ML compilation;
/// `LeasedModelManager` provides the lease/idle/pressure logic over a `ModelLoading`.
public protocol ModelManager: Sendable {
    /// Loads the model if needed and returns a lease. Throws `OmiError` when loading fails.
    func acquire(_ model: ModelID) async throws -> any ModelLease
    /// Starts loading without taking a lease (the model unloads after the idle timeout if nobody acquires it).
    func prewarm(_ models: [ModelID]) async
    /// Warning: unload idle models. Critical: unload everything except wake + VAD.
    func handleMemoryPressure(_ level: MemoryPressureLevel) async
    func loadedModels() async -> Set<ModelID>
}

/// Does the actual load/unload of model weights.
public protocol ModelLoading: Sendable {
    func load(_ model: ModelID) async throws
    func unload(_ model: ModelID) async
}

/// Pure lease bookkeeping: counts, loaded set, idle timestamps. No I/O, no timers.
public struct LeaseBook: Sendable, Equatable {
    public enum ReleaseOutcome: Sendable, Equatable {
        case stillLeased
        /// Last lease released; the idle timer should start.
        case becameIdle
        /// Last lease released and the model was flagged by critical pressure: unload now.
        case unloadNow
    }

    public private(set) var leaseCounts: [ModelID: Int] = [:]
    public private(set) var loaded: Set<ModelID> = []
    public private(set) var idleSince: [ModelID: Date] = [:]
    public private(set) var unloadOnRelease: Set<ModelID> = []

    public init() {}

    public func leases(for model: ModelID) -> Int { leaseCounts[model] ?? 0 }

    /// Takes a lease. Returns true if the model still needs loading.
    public mutating func acquire(_ model: ModelID) -> Bool {
        leaseCounts[model, default: 0] += 1
        idleSince[model] = nil
        unloadOnRelease.remove(model)
        return !loaded.contains(model)
    }

    public mutating func release(_ model: ModelID, now: Date) -> ReleaseOutcome {
        let count = max(0, leases(for: model) - 1)
        leaseCounts[model] = count == 0 ? nil : count
        guard count == 0 else { return .stillLeased }
        if unloadOnRelease.remove(model) != nil { return .unloadNow }
        if loaded.contains(model) { idleSince[model] = now }
        return .becameIdle
    }

    public mutating func markLoaded(_ model: ModelID, now: Date) {
        loaded.insert(model)
        if leases(for: model) == 0 { idleSince[model] = now }
    }

    public mutating func markUnloaded(_ model: ModelID) {
        loaded.remove(model)
        idleSince[model] = nil
        unloadOnRelease.remove(model)
    }

    /// Loaded, unleased models idle for at least `timeout`.
    public func expired(now: Date, timeout: Duration) -> [ModelID] {
        idleSince.compactMap { model, since in
            loaded.contains(model) && leases(for: model) == 0
                && now.timeIntervalSince(since) >= timeout.timeInterval ? model : nil
        }.sorted { $0.rawValue < $1.rawValue }
    }

    /// Models to unload now for a pressure level. Under critical pressure, leased non-pinned models are
    /// flagged to unload as soon as their last lease is released.
    public mutating func pressureVictims(_ level: MemoryPressureLevel, pinned: Set<ModelID>) -> [ModelID] {
        let idle = loaded.filter { leases(for: $0) == 0 }
        switch level {
        case .warning:
            return idle.sorted { $0.rawValue < $1.rawValue }
        case .critical:
            for model in loaded where leases(for: model) > 0 && !pinned.contains(model) {
                unloadOnRelease.insert(model)
            }
            return idle.filter { !pinned.contains($0) }.sorted { $0.rawValue < $1.rawValue }
        }
    }
}

/// Lease-counting `ModelManager`: loads on first acquire, unloads after `idleTimeout` with no leases,
/// reacts to memory pressure. Time comes from the injected clock.
public actor LeasedModelManager: ModelManager {
    public let idleTimeout: Duration
    private let loader: any ModelLoading
    private let clock: any OmiClock
    private let pinned: Set<ModelID>
    private var book = LeaseBook()
    private var loading: [ModelID: Task<Void, any Error>] = [:]
    private var idleTimers: [ModelID: Task<Void, Never>] = [:]

    public init(
        loader: any ModelLoading, clock: any OmiClock = SystemClock(), idleTimeout: Duration = .seconds(300),
        pinned: Set<ModelID> = ModelID.pinnedUnderPressure
    ) {
        self.loader = loader
        self.clock = clock
        self.idleTimeout = idleTimeout
        self.pinned = pinned
    }

    public var bookkeeping: LeaseBook { book }

    public func loadedModels() -> Set<ModelID> { book.loaded }

    public func acquire(_ model: ModelID) async throws -> any ModelLease {
        cancelIdleTimer(model)
        let needsLoad = book.acquire(model)
        if needsLoad {
            do {
                try await ensureLoaded(model)
            } catch {
                _ = book.release(model, now: clock.now)
                throw OmiError.wrap(error)
            }
        }
        return Lease(model: model, manager: self)
    }

    public func prewarm(_ models: [ModelID]) async {
        for model in models where !book.loaded.contains(model) {
            do {
                try await ensureLoaded(model)
                if book.leases(for: model) == 0 { scheduleIdleTimer(model) }
            } catch {
                Log.event(.perf, "model_prewarm_failed", ["model": .identifier(model.rawValue)], level: .error)
            }
        }
    }

    public func handleMemoryPressure(_ level: MemoryPressureLevel) async {
        let victims = book.pressureVictims(level, pinned: pinned)
        Log.event(.perf, "memory_pressure", ["level": .identifier(level.rawValue), "unloading": .count(victims.count)])
        for model in victims { await unload(model) }
    }

    /// Unloads every model whose idle timeout has passed. Called by the idle timers; public for tests/app glue.
    public func sweep() async {
        for model in book.expired(now: clock.now, timeout: idleTimeout) {
            await unload(model)
        }
    }

    func release(_ model: ModelID) async {
        switch book.release(model, now: clock.now) {
        case .stillLeased: break
        case .becameIdle: scheduleIdleTimer(model)
        case .unloadNow: await unload(model)
        }
    }

    // MARK: Private

    private func ensureLoaded(_ model: ModelID) async throws {
        if book.loaded.contains(model) { return }
        if let inFlight = loading[model] {
            try await inFlight.value
            return
        }
        let loader = self.loader
        let task = Task { try await loader.load(model) }
        loading[model] = task
        defer { loading[model] = nil }
        try await task.value
        book.markLoaded(model, now: clock.now)
        Log.event(.perf, "model_loaded", ["model": .identifier(model.rawValue)])
    }

    private func unload(_ model: ModelID) async {
        guard book.loaded.contains(model) else { return }
        cancelIdleTimer(model)
        book.markUnloaded(model)
        await loader.unload(model)
        Log.event(.perf, "model_unloaded", ["model": .identifier(model.rawValue)])
    }

    private func scheduleIdleTimer(_ model: ModelID) {
        cancelIdleTimer(model)
        let clock = self.clock
        let timeout = idleTimeout
        idleTimers[model] = Task { [weak self] in
            do {
                try await clock.sleep(for: timeout)
            } catch {
                return
            }
            await self?.sweep()
        }
    }

    private func cancelIdleTimer(_ model: ModelID) {
        idleTimers.removeValue(forKey: model)?.cancel()
    }

    private final class Lease: ModelLease {
        let model: ModelID
        private let manager: LeasedModelManager
        private let released = Mutex(false)

        init(model: ModelID, manager: LeasedModelManager) {
            self.model = model
            self.manager = manager
        }

        func release() async {
            let first = released.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if first { await manager.release(model) }
        }
    }
}
