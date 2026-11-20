import AppKit
import Foundation
import OmiComputer
import Synchronization

/// A throwaway Chrome (own temp profile, DevTools port) for the harness: never the owner's profile or accounts.
final class TestChrome: @unchecked Sendable {
    let profileDir: URL
    let process: Process
    let pid: pid_t

    init(profileDir: URL, width: Int = 1280, height: Int = 860) throws {
        self.profileDir = profileDir
        try? FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
        p.arguments = ["--user-data-dir=\(profileDir.path)", "--remote-debugging-port=0", "--no-first-run",
                       "--no-default-browser-check", "--disable-sync", "--disable-extensions", "--window-position=80,60",
                       "--window-size=\(width),\(height)", "--disable-features=Translate,OptimizationHints", "--force-renderer-accessibility", "about:blank"]
        p.standardError = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        process = p
        pid = p.processIdentifier
    }

    func stop() {
        process.terminate()
        process.waitUntilExit()
    }

    /// The DevTools port this instance picked (`--remote-debugging-port=0` writes it to DevToolsActivePort), so the
    /// harness can never attach to another Chrome.
    func port() async throws -> Int {
        let file = profileDir.appendingPathComponent("DevToolsActivePort")
        for _ in 0..<80 {
            if let text = try? String(contentsOf: file, encoding: .utf8), let first = text.split(separator: "\n").first, let p = Int(first) {
                return p
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CDPError.noPage
    }

    /// The first page target's DevTools WebSocket URL.
    func pageSocket() async throws -> URL {
        let port = try await port()
        for _ in 0..<60 {
            if let (data, _) = try? await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/json/list")!),
               let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
               let page = list.first(where: { ($0["type"] as? String) == "page" }),
               let ws = page["webSocketDebuggerUrl"] as? String, let url = URL(string: ws) {
                return url
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw CDPError.noPage
    }
}

enum CDPError: Error { case noPage, closed, protocolError(String), evalError(String) }

/// Minimal DevTools protocol client over a WebSocket.
final class CDPClient: @unchecked Sendable {
    let task: URLSessionWebSocketTask
    private let state = Mutex<(next: Int, waiters: [Int: CheckedContinuation<[String: Any], any Error>])>((1, [:]))

    init(url: URL) {
        task = URLSession.shared.webSocketTask(with: url)
        task.maximumMessageSize = 64 << 20
        task.resume()
        receive()
    }

    private func receive() {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let e):
                let waiters = self.state.withLock { s in let w = s.waiters; s.waiters = [:]; return w }
                for (_, c) in waiters { c.resume(throwing: e) }
            case .success(let msg):
                var data: Data?
                switch msg {
                case .string(let s): data = Data(s.utf8)
                case .data(let d): data = d
                @unknown default: break
                }
                if let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let id = obj["id"] as? Int {
                    let c = self.state.withLock { $0.waiters.removeValue(forKey: id) }
                    c?.resume(returning: obj)
                }
                self.receive()
            }
        }
    }

    func send(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        let id = state.withLock { s -> Int in defer { s.next += 1 }; return s.next }
        let payload = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        return try await withCheckedThrowingContinuation { c in
            state.withLock { $0.waiters[id] = c }
            task.send(.string(String(decoding: payload, as: UTF8.self))) { [weak self] err in
                if let err, let c = self?.state.withLock({ $0.waiters.removeValue(forKey: id) }) { c.resume(throwing: err) }
            }
        }
    }

    /// Evaluates JS (awaiting promises) and returns the JSON value.
    func eval(_ js: String) async throws -> Any? {
        let r = try await send("Runtime.evaluate", ["expression": js, "awaitPromise": true, "returnByValue": true])
        if let err = r["error"] as? [String: Any] { throw CDPError.protocolError("\(err["message"] ?? "")") }
        let result = r["result"] as? [String: Any]
        if let ex = result?["exceptionDetails"] as? [String: Any] {
            let text = ((ex["exception"] as? [String: Any])?["description"] as? String) ?? (ex["text"] as? String) ?? "exception"
            throw CDPError.evalError(String(text.prefix(300)))
        }
        return (result?["result"] as? [String: Any])?["value"]
    }
}

/// `PageChannel` over DevTools: injects the real extension content script (dist/content.js) and calls `__omi.run`.
struct CDPPageChannel: PageChannel {
    let cdp: CDPClient
    let contentJS: String

    func ensureInjected() async throws {
        let has = try await cdp.eval("Boolean(globalThis.__omi)") as? Bool ?? false
        if !has { _ = try await cdp.eval(contentJS + "\n;true") }
    }

    func call(_ cmd: String, args: Data, timeout: Duration) async throws -> Data {
        let argsJSON = String(decoding: args, as: UTF8.self)
        switch cmd {
        case "tabs.navigate":
            let url = (try JSONSerialization.jsonObject(with: args) as? [String: Any])?["url"] as? String ?? "about:blank"
            _ = try await cdp.send("Page.navigate", ["url": url])
            try await waitLoaded()
            return try JSONSerialization.data(withJSONObject: ["url": url])
        case "tabs.active", "tabs.activate":
            let v = try await cdp.eval("JSON.stringify({url: location.href, title: document.title})") as? String ?? "{}"
            return Data(v.utf8)
        default:
            try await ensureInjected()
            let js = "(async () => JSON.stringify(await globalThis.__omi.run(\(Self.quote(cmd)), \(argsJSON))))()"
            do {
                guard let s = try await cdp.eval(js) as? String else { throw PageChannelError.badReply }
                return Data(s.utf8)
            } catch CDPError.evalError(let m) {
                throw PageChannelError.remote(code: "INTERNAL", message: m)
            }
        }
    }

    func waitLoaded() async throws {
        try await Task.sleep(for: .milliseconds(120))
        for _ in 0..<50 {
            if (try? await cdp.eval("document.readyState")) as? String == "complete" { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    static func quote(_ s: String) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: [s]), as: UTF8.self).dropFirst().dropLast().description
    }
}

struct CDPBrowserLink: BrowserLink {
    let channel: CDPPageChannel
    func channel(profileEmail: String?) -> (any PageChannel)? { channel }
}
