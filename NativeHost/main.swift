// omi-native-host — launched by Chrome (native messaging, stdio). Pure byte relay between Chrome and
// Omi's Unix socket; both sides use the same 4-byte-length framing, so no parsing is needed here.
// Exits when either side closes. If Omi isn't running, exits immediately (the extension retries).
import Darwin
import Foundation
import OmiFoundation

let socketPath = AppPaths.standard.bridgeSocket.path

let sock = socket(AF_UNIX, SOCK_STREAM, 0)
guard sock >= 0 else { exit(1) }
var addr = sockaddr_un()
addr.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(socketPath.utf8) + [0]
guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { exit(1) }
withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: pathBytes) }
let connected = withUnsafePointer(to: &addr) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
}
guard connected == 0 else { exit(2) }

/// Copies bytes from one fd to another until EOF, then exits the process.
func pump(from src: Int32, to dst: Int32) -> Never {
    var buf = [UInt8](repeating: 0, count: 64 * 1024)
    while true {
        let n = buf.withUnsafeMutableBytes { read(src, $0.baseAddress, $0.count) }
        if n < 0 && errno == EINTR { continue }
        if n <= 0 { exit(0) }
        var off = 0
        while off < n {
            let w = buf.withUnsafeBytes { write(dst, $0.baseAddress! + off, n - off) }
            if w < 0 { if errno == EINTR { continue }; exit(0) }
            off += w
        }
    }
}

let up = Thread { pump(from: STDIN_FILENO, to: sock) }
up.start()
pump(from: sock, to: STDOUT_FILENO)
