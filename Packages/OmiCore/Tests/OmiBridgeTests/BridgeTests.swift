import Darwin
import Foundation
import Testing
@testable import OmiBridge

@Suite struct FramingTests {
    @Test func roundTripAcrossChunks() throws {
        let a = Data(#"{"v":1,"id":"a","type":"ping"}"#.utf8), b = Data(repeating: 0x41, count: 70_000)
        var stream = NativeFraming.encode(a)
        stream.append(NativeFraming.encode(b))
        var dec = NativeFraming.Decoder()
        var frames: [Data] = []
        var i = 0
        while i < stream.count {                     // feed in odd-sized chunks
            let end = min(stream.count, i + 777)
            frames += try dec.push(stream.subdata(in: i..<end))
            i = end
        }
        #expect(frames == [a, b])
    }

    @Test func rejectsHugeFrames() {
        var dec = NativeFraming.Decoder()
        var len = UInt32(NativeFraming.maxFrame + 1).littleEndian
        #expect(throws: NativeFraming.Decoder.DecodeError.self) { try dec.push(Data(bytes: &len, count: 4)) }
    }

    @Test func envelopeJSON() throws {
        let env = Envelope.request(id: "1", cmd: "tabs.open", args: ["url": "https://example.com", "active": true], timeoutMs: 5000)
        let back = try JSONDecoder().decode(Envelope.self, from: try JSONEncoder().encode(env))
        #expect(back == env)
        #expect(back.args?["url"]?.stringValue == "https://example.com")
    }
}

/// A fake extension speaking the protocol over the Unix socket.
private final class FakeExtension: @unchecked Sendable {
    let fd: Int32
    var decoder = NativeFraming.Decoder()
    init(path: String) throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        if r != 0 { throw BridgeError.closed }
    }
    func send(_ env: Envelope) throws {
        let d = NativeFraming.encode(try JSONEncoder().encode(env))
        _ = d.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }
    func receive() throws -> Envelope {
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n <= 0 { throw BridgeError.closed }
            if let f = try decoder.push(Data(buf[0..<n])).first { return try JSONDecoder().decode(Envelope.self, from: f) }
        }
    }
    deinit { close(fd) }
}

@Suite struct ServerTests {
    func tempSocket() -> String { "/tmp/omi-test-\(UUID().uuidString.prefix(8)).sock" }

    @Test func helloRequestResponseAndEvents() async throws {
        let path = tempSocket()
        let server = BridgeServer(socketPath: path, verifier: SameUserVerifier())
        try server.start()
        defer { server.stop() }

        let ext = try FakeExtension(path: path)
        var hello = Envelope(id: "h1", type: .hello)
        hello.profile = .init(email: "me@example.com", id: "p1")
        try ext.send(hello)
        #expect(try ext.receive().type == .welcome)
        try await Task.sleep(for: .milliseconds(50))
        #expect(server.sessions.first?.profile.email == "me@example.com")

        // Answer one request from a background thread, like the real extension would.
        let responder = Thread {
            guard let req = try? ext.receive(), req.type == .req else { return }
            var res = Envelope(id: req.id, type: .res)
            res.ok = true
            res.data = ["tabs": [["id": 7, "title": "Inbox"]]]
            try? ext.send(res)
        }
        responder.start()
        let data = try await server.request("tabs.list", profile: "ME@example.com", timeout: .seconds(3))
        #expect(data["tabs"]?.arrayValue?.first?["title"]?.stringValue == "Inbox")
    }

    @Test func remoteErrorAndUnknownProfile() async throws {
        let path = tempSocket()
        let server = BridgeServer(socketPath: path, verifier: SameUserVerifier())
        try server.start()
        defer { server.stop() }
        await #expect(throws: BridgeError.self) { _ = try await server.request("tabs.list", profile: "nobody@x.com") }

        let ext = try FakeExtension(path: path)
        var hello = Envelope(id: "h", type: .hello)
        hello.profile = .init(email: "a@b.c", id: "1")
        try ext.send(hello)
        _ = try ext.receive()
        let responder = Thread {
            guard let req = try? ext.receive() else { return }
            var res = Envelope(id: req.id, type: .res)
            res.ok = false
            res.error = .init(code: "NO_TAB", message: "no tab")
            try? ext.send(res)
        }
        responder.start()
        do {
            _ = try await server.request("page.read", timeout: .seconds(3))
            Issue.record("expected error")
        } catch BridgeError.remote(let p) {
            #expect(p.code == "NO_TAB")
        }
    }

    @Test func timesOutWhenExtensionIsSilent() async throws {
        let path = tempSocket()
        let server = BridgeServer(socketPath: path, verifier: SameUserVerifier())
        try server.start()
        defer { server.stop() }
        let ext = try FakeExtension(path: path)
        var hello = Envelope(id: "h", type: .hello)
        hello.profile = .init(email: "a@b.c", id: "1")
        try ext.send(hello)
        _ = try ext.receive()
        await #expect(throws: BridgeError.timeout) { _ = try await server.request("page.read", timeout: .milliseconds(200)) }
    }
}
