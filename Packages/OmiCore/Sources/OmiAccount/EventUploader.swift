import Foundation
import OmiFoundation
import Synchronization

/// Analytics events waiting to upload, kept in a local file (one JSON event per line, mode 0600) so they survive
/// quits, crashes and offline days. Events older than 7 days are dropped; the file is capped.
public final class EventQueue: Sendable {
    public static let maxAge: TimeInterval = 7 * 24 * 3600
    public static let maxEvents = 5_000

    public let file: URL?
    private let events: Mutex<[TelemetryEvent]>

    /// `file` nil = memory only (tests).
    public init(file: URL?) {
        self.file = file
        var loaded: [TelemetryEvent] = []
        if let file, let data = try? Data(contentsOf: file) {
            let decoder = JSONDecoder()
            for line in data.split(separator: UInt8(ascii: "\n")) {
                if let e = try? decoder.decode(TelemetryEvent.self, from: Data(line)) { loaded.append(e) }
            }
        }
        events = Mutex(loaded)
    }

    public static var standardFile: URL { AppPaths.standard.root.appendingPathComponent("events-queue.jsonl") }

    public var count: Int { events.withLock { $0.count } }
    public var all: [TelemetryEvent] { events.withLock { $0 } }

    public func append(_ event: TelemetryEvent) {
        let snapshot = events.withLock { list -> [TelemetryEvent] in
            list.append(event)
            if list.count > Self.maxEvents { list.removeFirst(list.count - Self.maxEvents) }
            return list
        }
        persist(snapshot)
    }

    /// The oldest events, at most `limit`.
    public func batch(limit: Int) -> [TelemetryEvent] { events.withLock { Array($0.prefix(limit)) } }

    public func remove(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        persist(events.withLock { list in
            list.removeAll { ids.contains($0.id) }
            return list
        })
    }

    /// Drops events older than 7 days. Returns how many were dropped.
    @discardableResult
    public func prune(now: Date) -> Int {
        let cutoff = Int64(((now.timeIntervalSince1970 - Self.maxAge) * 1000).rounded())
        var dropped = 0
        let snapshot = events.withLock { list -> [TelemetryEvent] in
            let before = list.count
            list.removeAll { $0.ts < cutoff }
            dropped = before - list.count
            return list
        }
        if dropped > 0 { persist(snapshot) }
        return dropped
    }

    private func persist(_ list: [TelemetryEvent]) {
        guard let file else { return }
        let encoder = JSONEncoder()
        var data = Data()
        for e in list {
            if let line = try? encoder.encode(e) { data.append(line); data.append(UInt8(ascii: "\n")) }
        }
        let dir = file.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: file.path) {
            try? data.write(to: file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } else {
            FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
        }
    }
}

/// Uploads queued events in batches: every 60 s, as soon as 50 are waiting, and on quit. At most 200 per request;
/// a failed upload keeps the events and backs off (1 min, 2, 4 … up to 1 h).
public actor EventUploader {
    public typealias Send = @Sendable ([TelemetryEvent]) async throws -> Void

    public static let flushInterval: Duration = .seconds(60)
    public static let flushThreshold = 50
    public static let maxBatch = 200

    public let queue: EventQueue
    private let send: Send
    private let now: @Sendable () -> Date
    private var failures = 0
    private var nextAttempt: Date = .distantPast
    private var flushing = false
    private var timer: Task<Void, Never>?

    public init(queue: EventQueue, now: @escaping @Sendable () -> Date = { Date() }, send: @escaping Send) {
        self.queue = queue
        self.send = send
        self.now = now
    }

    /// Queues one event; starts an upload once 50 are waiting.
    public func record(_ event: TelemetryEvent) {
        queue.append(event)
        if queue.count >= Self.flushThreshold, !flushing {
            Task { await self.flush() }
        }
    }

    /// Uploads everything waiting, 200 at a time. Returns false when an upload failed (events kept).
    @discardableResult
    public func flush(force: Bool = false) async -> Bool {
        guard !flushing else { return true }
        let t = now()
        guard force || t >= nextAttempt else { return false }
        flushing = true
        defer { flushing = false }
        queue.prune(now: t)
        while true {
            let batch = queue.batch(limit: Self.maxBatch)
            guard !batch.isEmpty else { break }
            do {
                try await send(batch)
            } catch {
                failures += 1
                let delay = min(60 * pow(2, Double(failures - 1)), 3600)
                nextAttempt = now().addingTimeInterval(delay)
                return false
            }
            failures = 0
            nextAttempt = .distantPast
            queue.remove(ids: Set(batch.map(\.id)))
        }
        return true
    }

    /// Seconds until the next upload may be tried (0 = now). For tests and the log.
    public var backoffRemaining: TimeInterval { max(0, nextAttempt.timeIntervalSince(now())) }
    public var failureCount: Int { failures }

    /// Periodic uploads every 60 s until `stop()`.
    public func start(interval: Duration = EventUploader.flushInterval) {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                await self.flush()
            }
        }
    }

    public func stop() {
        timer?.cancel()
        timer = nil
    }
}
