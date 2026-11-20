import CryptoKit
import Foundation
import OmiFoundation
import Synchronization

/// Where a voice pack stands, for Settings and routing.
public enum VoicePackStatus: Sendable, Equatable {
    /// Ships with Omi and is installed.
    case builtIn
    /// Built in but its files are missing (Omi falls back to Apple voices).
    case missing
    case notDownloaded
    /// 0 … 1.
    case downloading(Double)
    case ready
    /// Download or verification failed, or the voice stopped Omi last time; the message is for the owner.
    case failed(String)
    case comingSoon(String)

    /// The pack can speak.
    public var isUsable: Bool { self == .ready || self == .builtIn }
}

/// Fetches byte ranges. HTTP uses `Range` requests; `file://` reads the range from disk (tests, local mirrors).
public protocol VoiceDownloadTransport: Sendable {
    /// Bytes `range` of `url`. A server that ignores ranges returns the whole file with `startOffset` 0.
    func fetch(_ url: URL, range: Range<Int64>) async throws -> (data: Data, startOffset: Int64)
}

public struct DefaultVoiceTransport: VoiceDownloadTransport {
    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.httpAdditionalHeaders = ["User-Agent": "Omi-VoiceLibrary/1"]
        session = URLSession(configuration: config)
    }

    public func fetch(_ url: URL, range: Range<Int64>) async throws -> (data: Data, startOffset: Int64) {
        if url.isFileURL {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(range.lowerBound))
            return (try handle.read(upToCount: Int(range.count)) ?? Data(), range.lowerBound)
        }
        guard url.scheme == "https" else { throw VoiceLibraryError.insecureURL(url.absoluteString) }
        var request = URLRequest(url: url)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound - 1)", forHTTPHeaderField: "Range")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 206: return (data, range.lowerBound)
        case 200: return (data, 0)
        default: throw VoiceLibraryError.http(status, url.lastPathComponent)
        }
    }
}

public enum VoiceLibraryError: Error, Equatable, CustomStringConvertible {
    case unknownPack(String)
    case notDownloadable(String)
    case unsafePath(String)
    case insecureURL(String)
    case http(Int, String)
    case sizeMismatch(String)
    case checksumMismatch(String)
    case notEnoughSpace(needed: Int64)

    public var description: String {
        switch self {
        case .unknownPack(let id): return "unknown voice pack \(id)"
        case .notDownloadable(let id): return "\(id) can't be downloaded"
        case .unsafePath(let p): return "unsafe path \(p)"
        case .insecureURL(let u): return "not https: \(u)"
        case .http(let code, let file): return "HTTP \(code) for \(file)"
        case .sizeMismatch(let p): return "wrong size: \(p)"
        case .checksumMismatch(let p): return "checksum mismatch: \(p)"
        case .notEnoughSpace(let n): return "needs \(n / 1_000_000) MB free"
        }
    }

    /// One plain sentence for Settings.
    public var ownerMessage: String {
        switch self {
        case .checksumMismatch, .sizeMismatch: return "Download was damaged. Try again."
        case .http, .insecureURL: return "Couldn't reach the download server. Try again."
        case .notEnoughSpace(let n): return "Not enough disk space (needs \(n / 1_000_000) MB)."
        default: return "Download failed. Try again."
        }
    }
}

/// Library change events (status of one pack changed).
public struct VoiceLibraryEvent: Sendable, Equatable {
    public let pack: String
    public let status: VoicePackStatus
}

/// The downloadable voice library (Settings → Voice). Packs install into `models/<pack>/` with resumable range
/// downloads, a SHA-256 check per file, and an atomic rename into place. Downloads are untrusted: only pinned
/// files with matching size and hash are ever installed; anything else is deleted.
///
/// Thread-safe; `shared` is the app's instance. Engines read readiness from here; Settings drives it.
public final class VoiceLibrary: Sendable {
    public static let shared = VoiceLibrary()

    public let root: URL
    public let packs: [VoicePack]
    let transport: any VoiceDownloadTransport
    let chunkSize: Int64

    private struct State {
        var statuses: [String: VoicePackStatus] = [:]
        var tasks: [String: Task<Void, Never>] = [:]
        var observers: [UUID: AsyncStream<VoiceLibraryEvent>.Continuation] = [:]
        var inFlight: [String: Int] = [:]
        var removalHandlers: [UUID: @Sendable (String) async -> Void] = [:]
    }
    private let state = Mutex(State())

    static let receiptName = ".omi-pack.json"
    static let crashMarkerName = ".omi-speaking"

    public init(root: URL = AppPaths.standard.models, packs: [VoicePack] = VoiceCatalog.packs,
                transport: any VoiceDownloadTransport = DefaultVoiceTransport(), chunkSize: Int64 = 8 << 20) {
        self.root = root
        self.packs = packs
        self.transport = transport
        self.chunkSize = chunkSize
        rescan()
    }

    // MARK: Queries

    public func pack(_ id: String) -> VoicePack? { packs.first { $0.id == id } }
    public func pack(for voice: VoiceID) -> VoicePack? {
        guard let kind = VoiceEngineKind.of(voice) else { return nil }
        return packs.first { $0.engine == kind }
    }
    public func directory(for packID: String) -> URL { root.appendingPathComponent(packID, isDirectory: true) }
    var stagingRoot: URL { root.appendingPathComponent(".staging", isDirectory: true) }
    func stagingDirectory(for packID: String) -> URL { stagingRoot.appendingPathComponent(packID, isDirectory: true) }

    public func status(_ packID: String) -> VoicePackStatus {
        state.withLock { $0.statuses[packID] } ?? .notDownloaded
    }
    public func isReady(_ packID: String) -> Bool { status(packID).isUsable }
    public func isReady(voice: VoiceID) -> Bool { pack(for: voice).map { isReady($0.id) } ?? true }

    /// Re-reads what's on disk (receipts, crash markers). Leaves running downloads alone.
    public func rescan() {
        for pack in packs {
            let s = diskStatus(pack)
            state.withLock { st in
                if case .downloading = st.statuses[pack.id] { return }
                st.statuses[pack.id] = s
            }
        }
    }

    private func diskStatus(_ pack: VoicePack) -> VoicePackStatus {
        switch pack.availability {
        case .comingSoon(let why): return .comingSoon(why)
        case .builtIn:
            return pack.engine == .phonon && !PhononSpeechEngine.isInstalled(at: directory(for: pack.id)) ? .missing : .builtIn
        case .download:
            let dir = directory(for: pack.id)
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(Self.crashMarkerName).path) {
                return .failed("Omi closed unexpectedly while this voice was speaking, so it's paused. Click Retry to use it again.")
            }
            guard let receipt = Receipt.read(dir.appendingPathComponent(Self.receiptName)),
                  receipt.fingerprint == pack.fingerprint
            else { return .notDownloaded }
            return .ready
        }
    }

    /// Installed under an older catalog (a file was added, e.g. Supertonic's M1 style): an update fetches only
    /// what changed and reuses the rest (see `performInstall`).
    public func isOutdated(_ packID: String) -> Bool {
        guard let pack = pack(packID), pack.availability == .download,
              let receipt = Receipt.read(directory(for: packID).appendingPathComponent(Self.receiptName))
        else { return false }
        return receipt.fingerprint != pack.fingerprint
    }

    /// App launch: brings outdated packs up to date and installs the default packs (Supertonic, the Hindi voice)
    /// when missing, in the background. `skip` lists packs the owner removed on purpose (not reinstalled).
    /// Returns the packs it started.
    @discardableResult
    public func ensureInstalled(defaults: [VoicePack] = VoiceCatalog.defaultPacks, skip: Set<String> = []) -> [String] {
        var started: [String] = []
        for pack in packs where pack.availability == .download && status(pack.id) == .notDownloaded {
            let wanted = isOutdated(pack.id) || (defaults.contains { $0.id == pack.id } && !skip.contains(pack.id))
            guard wanted else { continue }
            download(pack.id)
            started.append(pack.id)
        }
        if !started.isEmpty { Log.event(.tts, "voice_pack_auto_install", ["packs": .identifier(started.joined(separator: ","))]) }
        return started
    }

    // MARK: Observing

    /// Status changes from now on (multi-consumer; each call gets its own stream).
    public func events() -> AsyncStream<VoiceLibraryEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: VoiceLibraryEvent.self, bufferingPolicy: .bufferingNewest(64))
        let id = UUID()
        state.withLock { $0.observers[id] = continuation }
        continuation.onTermination = { [weak self] _ in _ = self?.state.withLock { $0.observers.removeValue(forKey: id) } }
        return stream
    }

    /// Called before a pack's files are removed (engines unload). Lives as long as the library.
    public func onRemoval(_ handler: @escaping @Sendable (String) async -> Void) {
        state.withLock { $0.removalHandlers[UUID()] = handler }
    }

    private func set(_ packID: String, _ status: VoicePackStatus) {
        let observers = state.withLock { st -> [AsyncStream<VoiceLibraryEvent>.Continuation] in
            st.statuses[packID] = status
            return Array(st.observers.values)
        }
        for o in observers { o.yield(VoiceLibraryEvent(pack: packID, status: status)) }
    }

    // MARK: Download / delete

    /// Starts (or resumes) downloading a pack in the background. No-op when ready or already downloading.
    public func download(_ packID: String) {
        guard let pack = pack(packID), pack.availability == .download else { return }
        let started = state.withLock { st -> Bool in
            if st.tasks[packID] != nil { return false }
            if st.statuses[packID] == .ready { return false }
            st.statuses[packID] = .downloading(0)
            st.tasks[packID] = Task { [weak self] in
                await self?.runDownload(pack)
            }
            return true
        }
        if started { set(packID, .downloading(0)) }
    }

    /// Downloads and waits (tests, scripts). Throws the failure.
    public func install(_ packID: String) async throws {
        guard let pack = pack(packID) else { throw VoiceLibraryError.unknownPack(packID) }
        guard pack.availability == .download else { throw VoiceLibraryError.notDownloadable(packID) }
        try await performInstall(pack)
    }

    /// Stops a running download; partial files stay so the next download resumes.
    public func cancelDownload(_ packID: String) {
        let task = state.withLock { $0.tasks.removeValue(forKey: packID) }
        task?.cancel()
        if task != nil, let pack = pack(packID) { set(packID, diskStatus(pack)) }
    }

    /// Removes a downloaded pack (and any partial download). Engines unload first.
    public func delete(_ packID: String) async throws {
        guard let pack = pack(packID), pack.availability == .download else { throw VoiceLibraryError.notDownloadable(packID) }
        cancelDownload(packID)
        let handlers = state.withLock { Array($0.removalHandlers.values) }
        for h in handlers { await h(packID) }
        let fm = FileManager.default
        let dir = directory(for: packID)
        if fm.fileExists(atPath: dir.path) {
            // Rename first so a half-deleted folder never looks installed.
            let trash = root.appendingPathComponent(".trash-\(packID)-\(UUID().uuidString)", isDirectory: true)
            try fm.moveItem(at: dir, to: trash)
            try? fm.removeItem(at: trash)
        }
        try? fm.removeItem(at: stagingDirectory(for: packID))
        set(packID, .notDownloaded)
    }

    /// Clears a failure (including the "stopped unexpectedly" pause) and re-reads the disk.
    public func retry(_ packID: String) {
        try? FileManager.default.removeItem(at: directory(for: packID).appendingPathComponent(Self.crashMarkerName))
        guard let pack = pack(packID) else { return }
        let s = diskStatus(pack)
        set(packID, s)
        if s == .notDownloaded { download(packID) }
    }

    private func runDownload(_ pack: VoicePack) async {
        do {
            try await performInstall(pack)
        } catch {
            // Cancelled: cancelDownload already reset the status (URLSession may throw URLError.cancelled).
            if !Task.isCancelled, !(error is CancellationError) {
                let message = (error as? VoiceLibraryError)?.ownerMessage ?? "Download failed. Try again."
                Log.event(.tts, "voice_pack_download_failed", ["pack": .identifier(pack.id), "error": .identifier("\(error)")],
                          level: .error)
                set(pack.id, .failed(message))
            }
        }
        _ = state.withLock { $0.tasks.removeValue(forKey: pack.id) }
    }

    func performInstall(_ pack: VoicePack) async throws {
        let fm = FileManager.default
        for f in pack.files where !f.isSafePath { throw VoiceLibraryError.unsafePath(f.path) }
        let staging = stagingDirectory(for: pack.id)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        try Self.excludeFromBackup(stagingRoot)

        let total = max(pack.size, 1)
        // Updating an installed pack: files already in place (same size; the hash is checked before reuse) are
        // cloned, not downloaded again, so a pack that gained one small file fetches only that file.
        let installed = directory(for: pack.id)
        let reusable = pack.files.filter { Self.fileSize(installed.appendingPathComponent($0.path)) == $0.size }
        let needed = pack.size - reusable.reduce(0) { $0 + $1.size }
        if let free = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, free < needed + (200 << 20)
        {
            throw VoiceLibraryError.notEnoughSpace(needed: needed)
        }

        var done: Int64 = 0
        var lastReported = -1.0
        func report(_ bytes: Int64) {
            let p = min(Double(bytes) / Double(total), 0.999)
            if p - lastReported >= 0.005 || p >= 0.999 {
                lastReported = p
                set(pack.id, .downloading(p))
            }
        }
        set(pack.id, .downloading(0))

        for file in pack.files {
            try Task.checkCancellation()
            let dest = staging.appendingPathComponent(file.path)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if Self.fileSize(dest) == file.size, (try? Self.sha256(of: dest)) == file.sha256 {
                done += file.size
                report(done)
                continue
            }
            try? fm.removeItem(at: dest)
            let current = installed.appendingPathComponent(file.path)
            if Self.fileSize(current) == file.size, (try? Self.sha256(of: current)) == file.sha256,
               (try? fm.copyItem(at: current, to: dest)) != nil
            {
                done += file.size
                report(done)
                continue
            }
            let part = dest.appendingPathExtension("part")
            var offset = Self.fileSize(part) ?? 0
            if offset > file.size {
                try? fm.removeItem(at: part)
                offset = 0
            }
            if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
            done += offset
            while offset < file.size {
                try Task.checkCancellation()
                let upper = min(offset + chunkSize, file.size)
                let (data, start) = try await transport.fetch(file.url, range: offset..<upper)
                let handle = try FileHandle(forWritingTo: part)
                do {
                    if start == offset {
                        guard !data.isEmpty, offset + Int64(data.count) <= file.size else {
                            try handle.close()
                            try? fm.removeItem(at: part)
                            throw VoiceLibraryError.sizeMismatch(file.path)
                        }
                        try handle.seek(toOffset: UInt64(offset))
                        try handle.write(contentsOf: data)
                        done += Int64(data.count)
                        offset += Int64(data.count)
                    } else {
                        // The server ignored the range and sent the whole file.
                        guard start == 0, Int64(data.count) == file.size else {
                            try handle.close()
                            try? fm.removeItem(at: part)
                            throw VoiceLibraryError.sizeMismatch(file.path)
                        }
                        try handle.truncate(atOffset: 0)
                        try handle.write(contentsOf: data)
                        done += file.size - offset
                        offset = file.size
                    }
                    try handle.close()
                } catch {
                    try? handle.close()
                    throw error
                }
                report(done)
            }
            guard try Self.sha256(of: part) == file.sha256 else {
                try? fm.removeItem(at: part)
                throw VoiceLibraryError.checksumMismatch(file.path)
            }
            try fm.moveItem(at: part, to: dest)
        }

        // Drop anything in staging the catalog doesn't list (stale or foreign files never get installed).
        Self.removeUnlisted(in: staging, keeping: Set(pack.files.map(\.path)))
        try Receipt(id: pack.id, fingerprint: pack.fingerprint, files: pack.files.count)
            .write(staging.appendingPathComponent(Self.receiptName))

        // Atomic install: the old folder moves aside, the staged one renames into place.
        let dir = directory(for: pack.id)
        let handlers = state.withLock { Array($0.removalHandlers.values) }
        var trash: URL?
        if fm.fileExists(atPath: dir.path) {
            for h in handlers { await h(pack.id) }
            let t = root.appendingPathComponent(".trash-\(pack.id)-\(UUID().uuidString)", isDirectory: true)
            try fm.moveItem(at: dir, to: t)
            trash = t
        }
        do {
            try fm.moveItem(at: staging, to: dir)
        } catch {
            if let trash { try? fm.moveItem(at: trash, to: dir) }
            throw error
        }
        if let trash { try? fm.removeItem(at: trash) }
        try? Self.excludeFromBackup(dir)
        Log.event(.tts, "voice_pack_installed", ["pack": .identifier(pack.id), "bytes": .int(pack.size)])
        set(pack.id, .ready)
    }

    // MARK: Crash guard

    /// Marks a pack as speaking. If Omi dies mid-synthesis (a Core ML crash on some OS builds), the marker
    /// survives and the pack is paused at next launch instead of crashing Omi again. Balanced by `endSynthesis`.
    public func beginSynthesis(_ packID: String) {
        let first = state.withLock { st -> Bool in
            st.inFlight[packID, default: 0] += 1
            return st.inFlight[packID] == 1
        }
        guard first else { return }
        let marker = directory(for: packID).appendingPathComponent(Self.crashMarkerName)
        FileManager.default.createFile(atPath: marker.path, contents: Data("\(getpid())".utf8))
        CrashMarkers.add(marker.path)
    }

    public func endSynthesis(_ packID: String) {
        let last = state.withLock { st -> Bool in
            let n = max((st.inFlight[packID] ?? 1) - 1, 0)
            st.inFlight[packID] = n
            return n == 0
        }
        guard last else { return }
        let marker = directory(for: packID).appendingPathComponent(Self.crashMarkerName)
        try? FileManager.default.removeItem(at: marker)
        CrashMarkers.remove(marker.path)
    }

    // MARK: Helpers

    /// Deletes every regular file under `dir` whose relative path isn't in `keeping`.
    static func removeUnlisted(in dir: URL, keeping: Set<String>) {
        let fm = FileManager.default
        let base = dir.standardizedFileURL.path
        guard let walker = fm.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            let rel = String(url.standardizedFileURL.path.dropFirst(base.count + 1))
            if !keeping.contains(rel) { try? fm.removeItem(at: url) }
        }
    }

    static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// Streaming SHA-256 (4 MB reads).
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func excludeFromBackup(_ url: URL) throws {
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try u.setResourceValues(values)
    }

    struct Receipt: Codable {
        let id: String
        let fingerprint: String
        let files: Int

        static func read(_ url: URL) -> Receipt? {
            (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Receipt.self, from: $0) }
        }
        func write(_ url: URL) throws { try JSONEncoder().encode(self).write(to: url, options: .atomic) }
    }
}

/// Crash markers to clear on a normal exit (quit while speaking is not a crash).
enum CrashMarkers {
    private static let paths = Mutex<Set<String>>([])
    private static let registered: Void = { atexit { CrashMarkers.clearAll() } }()

    static func add(_ path: String) {
        _ = registered
        paths.withLock { _ = $0.insert(path) }
    }
    static func remove(_ path: String) { paths.withLock { _ = $0.remove(path) } }
    static func clearAll() {
        for p in paths.withLock({ $0 }) { unlink(p) }
    }
}

/// SHA-256 over strings (pack fingerprints).
struct SHA256Hasher {
    private var inner = SHA256()
    mutating func update(_ s: String) { inner.update(data: Data(s.utf8)) }
    func hexDigest() -> String { inner.finalize().map { String(format: "%02x", $0) }.joined() }
}
