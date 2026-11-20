import Darwin
import Foundation
import OmiFoundation
import Security
import Synchronization

/// A connected Chrome profile (one extension instance).
public struct BridgeSession: Sendable, Equatable {
    public let id: String
    public let profile: Envelope.Profile
    public let connectedAt: Date
}

public enum BridgeEvent: Sendable {
    case connected(BridgeSession)
    case disconnected(BridgeSession)
    case event(sessionID: String, kind: String, data: JSONValue)
}

// MARK: - Peer verification

public protocol PeerVerifier: Sendable {
    func verify(fd: Int32) -> Bool
}

/// Only processes of the same macOS user may connect (the socket is also mode 0600).
public struct SameUserVerifier: PeerVerifier {
    public init() {}
    public func verify(fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }
}

/// Same user **and** the peer must be signed with the same leaf certificate as Omi itself
/// (i.e., our own `omi-native-host`). Falls back to same-user if Omi itself is ad-hoc signed (dev builds).
public struct SameSignerVerifier: PeerVerifier {
    public init() {}
    public func verify(fd: Int32) -> Bool {
        guard SameUserVerifier().verify(fd: fd) else { return false }
        guard let own = Self.ownLeaf() else { return true }
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0, pid > 0 else { return false }
        return Self.leaf(pid: pid) == own
    }

    static func ownLeaf() -> Data? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        return leaf(of: code)
    }
    static func leaf(pid: pid_t) -> Data? {
        var code: SecCode?
        let attrs = [kSecGuestAttributePid: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], nil) == errSecSuccess else { return nil }
        return leaf(of: code)
    }
    static func leaf(of code: SecCode) -> Data? {
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let certs = dict[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let first = certs.first else { return nil }
        return SecCertificateCopyData(first) as Data
    }
}

// MARK: - Server

/// Unix-socket server that Chrome extensions reach through `omi-native-host`.
/// Thread-per-connection blocking I/O (few connections: one per Chrome profile).
public final class BridgeServer: Sendable {
    public let socketPath: String
    public let events: AsyncStream<BridgeEvent>
    private let eventSink: AsyncStream<BridgeEvent>.Continuation
    private let verifier: any PeerVerifier
    private let state = Mutex(State())

    private struct Pending { let connID: String; let continuation: CheckedContinuation<JSONValue, any Error> }
    private struct State {
        var listenFD: Int32 = -1
        var running = false
        var conns: [String: Connection] = [:]
        var pending: [String: Pending] = [:]
    }

    final class Connection: Sendable {
        let id: String
        let fd: Int32
        let connectedAt: Date
        let profile = Mutex<Envelope.Profile?>(nil)
        private let writeLock = Mutex(())
        init(id: String, fd: Int32) { self.id = id; self.fd = fd; self.connectedAt = Date() }

        func write(_ data: Data) throws {
            try writeLock.withLock { _ in
                var offset = 0
                try data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    while offset < raw.count {
                        let n = Darwin.write(fd, base + offset, raw.count - offset)
                        if n < 0 { if errno == EINTR { continue }; throw BridgeError.closed }
                        offset += n
                    }
                }
            }
        }
        var session: BridgeSession? {
            profile.withLock { p in p.map { BridgeSession(id: id, profile: $0, connectedAt: connectedAt) } }
        }
    }

    public init(socketPath: String, verifier: any PeerVerifier = SameSignerVerifier()) {
        self.socketPath = socketPath
        self.verifier = verifier
        (events, eventSink) = AsyncStream.makeStream(of: BridgeEvent.self)
    }

    public var sessions: [BridgeSession] {
        state.withLock { s in s.conns.values.compactMap(\.session) }.sorted { $0.connectedAt > $1.connectedAt }
    }

    public func start() throws {
        let dir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        unlink(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BridgeError.closed }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8) + [0]
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); throw BridgeError.tooLarge }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: pathBytes) }
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, chmod(socketPath, 0o600) == 0, listen(fd, 8) == 0 else { close(fd); throw BridgeError.closed }
        state.withLock { $0.listenFD = fd; $0.running = true }
        let thread = Thread { [self] in acceptLoop(fd) }
        thread.name = "omi.bridge.accept"
        thread.start()
        Log.bridge.info("bridge listening")
    }

    public func stop() {
        let (fd, conns) = state.withLock { s -> (Int32, [Connection]) in
            s.running = false
            let r = (s.listenFD, Array(s.conns.values))
            s.listenFD = -1
            return r
        }
        if fd >= 0 { shutdown(fd, SHUT_RDWR); close(fd) }
        for c in conns { shutdown(c.fd, SHUT_RDWR) }
        unlink(socketPath)
    }

    /// Sends a command to the extension of the given profile (email, case-insensitive), or the most recent one.
    public func request(_ cmd: String, args: JSONValue = .object([:]), profile email: String? = nil,
                        timeout: Duration = .seconds(15)) async throws -> JSONValue {
        guard let conn = pickConnection(email) else { throw BridgeError.notConnected(profile: email) }
        let id = UUID().uuidString.lowercased()
        let ms = Int(timeout.components.seconds * 1000)
        let payload = try JSONEncoder().encode(Envelope.request(id: id, cmd: cmd, args: args, timeoutMs: ms))
        guard payload.count <= NativeFraming.maxToChrome else { throw BridgeError.tooLarge }
        return try await withCheckedThrowingContinuation { cont in
            state.withLock { $0.pending[id] = Pending(connID: conn.id, continuation: cont) }
            do { try conn.write(NativeFraming.encode(payload)) } catch { resolve(id, .failure(error)); return }
            Task { [self] in
                try? await Task.sleep(for: timeout + .seconds(1))
                resolve(id, .failure(BridgeError.timeout))
            }
        }
    }

    // MARK: internals

    private func pickConnection(_ email: String?) -> Connection? {
        state.withLock { s in
            let ready = s.conns.values.filter { $0.session != nil }.sorted { $0.connectedAt > $1.connectedAt }
            guard let email, !email.isEmpty else { return ready.first }
            return ready.first { $0.session?.profile.email.lowercased() == email.lowercased() }
        }
    }

    private func resolve(_ id: String, _ result: Result<JSONValue, any Error>) {
        let pending = state.withLock { $0.pending.removeValue(forKey: id) }
        pending?.continuation.resume(with: result)
    }

    private func acceptLoop(_ listenFD: Int32) {
        while state.withLock({ $0.running }) {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 { if errno == EINTR { continue }; break }
            guard verifier.verify(fd: fd) else {
                Log.bridge.error("bridge rejected an unverified peer")
                close(fd)
                continue
            }
            let conn = Connection(id: UUID().uuidString.lowercased(), fd: fd)
            state.withLock { $0.conns[conn.id] = conn }
            let t = Thread { [self] in readLoop(conn) }
            t.name = "omi.bridge.conn"
            t.start()
        }
    }

    private func readLoop(_ conn: Connection) {
        var decoder = NativeFraming.Decoder()
        var buf = [UInt8](repeating: 0, count: 64 * 1024)
        let json = JSONDecoder()
        outer: while true {
            let n = buf.withUnsafeMutableBytes { read(conn.fd, $0.baseAddress, $0.count) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            do {
                for frame in try decoder.push(Data(buf[0..<n])) {
                    guard let env = try? json.decode(Envelope.self, from: frame) else { continue }
                    handle(env, from: conn)
                }
            } catch {
                Log.bridge.error("bridge frame error; closing connection")
                break outer
            }
        }
        close(conn.fd)
        let failed = state.withLock { s -> [Pending] in
            s.conns.removeValue(forKey: conn.id)
            let mine = s.pending.filter { $0.value.connID == conn.id }
            for k in mine.keys { s.pending.removeValue(forKey: k) }
            return Array(mine.values)
        }
        for p in failed { p.continuation.resume(throwing: BridgeError.closed) }
        if let s = conn.session { eventSink.yield(.disconnected(s)) }
    }

    private func handle(_ env: Envelope, from conn: Connection) {
        switch env.type {
        case .hello:
            conn.profile.withLock { $0 = env.profile ?? Envelope.Profile(email: "", id: "") }
            if let data = try? JSONEncoder().encode(Envelope.welcome(id: env.id, session: conn.id)) {
                try? conn.write(NativeFraming.encode(data))
            }
            if let s = conn.session { eventSink.yield(.connected(s)) }
        case .res:
            if env.ok == true { resolve(env.id, .success(env.data ?? .null)) }
            else { resolve(env.id, .failure(BridgeError.remote(env.error ?? .init(code: "INTERNAL", message: "unknown")))) }
        case .event:
            eventSink.yield(.event(sessionID: conn.id, kind: env.kind ?? "", data: env.data ?? .null))
        case .ping:
            if let data = try? JSONEncoder().encode(Envelope(id: env.id, type: .pong)) { try? conn.write(NativeFraming.encode(data)) }
        case .welcome, .req, .pong:
            break
        }
    }
}
