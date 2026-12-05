import AppKit
import Foundation
import OmiAgent
import OmiComputer
import OmiFoundation

/// Dev-only test harness (OMI_DEV_SECRETS=1): accepts typed requests over a distributed notification and writes
/// every agent event of a turn, with timings, to debug/trace.jsonl. Never active in release builds for users.
@MainActor
enum DevTrace {
    static let enabled = AppEnvironment.devSecrets
    static let askName = Notification.Name("com.nument.dev.ask")
    static var url: URL { AppPaths.standard.debug.appendingPathComponent("trace.jsonl") }
    private static var observer: NSObjectProtocol?

    static func listen(_ submit: @escaping @MainActor (String) -> Void) {
        guard enabled, observer == nil else { return }
        try? FileManager.default.createDirectory(at: AppPaths.standard.debug, withIntermediateDirectories: true)
        observer = DistributedNotificationCenter.default().addObserver(forName: askName, object: nil, queue: .main) { n in
            guard let text = n.object as? String else { return }
            MainActor.assumeIsolated { submit(text) }
        }
    }

    /// Dev demo: three Omi cursors working at once (overlay only; the owner's mouse never moves).
    static let cursorsName = Notification.Name("com.nument.dev.cursors")
    private static var demoObserver: NSObjectProtocol?
    static func listenDemo() {
        guard enabled, demoObserver == nil else { return }
        demoObserver = DistributedNotificationCenter.default().addObserver(forName: cursorsName, object: nil, queue: .main) { _ in
            Task { await runCursorDemo() }
        }
    }

    static func runCursorDemo() async {
        let f = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let w = f.width, h = f.height
        let lanes: [(id: String, label: String, pts: [CGPoint])] = [
            ("demo-mail", "Mail · drafting", [CGPoint(x: w * 0.15, y: h * 0.25), CGPoint(x: w * 0.30, y: h * 0.40), CGPoint(x: w * 0.20, y: h * 0.60), CGPoint(x: w * 0.35, y: h * 0.30)]),
            ("demo-notes", "Notes · writing", [CGPoint(x: w * 0.50, y: h * 0.70), CGPoint(x: w * 0.60, y: h * 0.50), CGPoint(x: w * 0.45, y: h * 0.40), CGPoint(x: w * 0.55, y: h * 0.75)]),
            ("demo-web", "Chrome · searching", [CGPoint(x: w * 0.80, y: h * 0.30), CGPoint(x: w * 0.70, y: h * 0.55), CGPoint(x: w * 0.85, y: h * 0.65), CGPoint(x: w * 0.75, y: h * 0.25)]),
        ]
        for l in lanes { await OmiCursor.create(session: l.id, label: l.label) }
        for round in 0..<3 {
            for i in 0..<4 {
                await withTaskGroup(of: Void.self) { g in
                    for (n, l) in lanes.enumerated() {
                        g.addTask {
                            try? await Task.sleep(for: .milliseconds(n * 120))
                            let p = l.pts[(i + round) % l.pts.count]
                            await OmiCursor.move(session: l.id, to: p, label: l.label, action: i % 2 == 0 ? .click : .point)
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(450))
            }
        }
        for l in lanes { await OmiCursor.finish(session: l.id) }
    }

    static func write(_ fields: [String: Any]) {
        guard enabled, let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]) else { return }
        var line = data; line.append(0x0A)
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line); try? h.close() }
        else { try? line.write(to: url) }
    }

    static func event(_ e: AgentEvent, turn: String, said: String, ms: Int) {
        guard enabled else { return }
        var f: [String: Any] = ["turn": turn, "ms": ms]
        switch e {
        case .stepStarted(let s): f["ev"] = "start"; f["tool"] = s.tool; f["id"] = s.id
        case .stepProgress(let id, let line): f["ev"] = "progress"; f["id"] = id; f["line"] = line
        case .stepFinished(let s): f["ev"] = "finish"; f["tool"] = s.tool; f["id"] = s.id; f["status"] = s.status.rawValue
            f["summary"] = s.summary ?? ""; f["verify"] = s.verification ?? ""
        case .askUser(let q, let o): f["ev"] = "ask"; f["q"] = q; f["options"] = o
        case .error(let c, let m): f["ev"] = "error"; f["code"] = c; f["msg"] = m
        case .unsupported(let feat, _, let m): f["ev"] = "unsupported"; f["feature"] = feat; f["msg"] = m
        case .premiumLocked(let feat): f["ev"] = "locked"; f["feature"] = feat
        case .confirmationNeeded(let p):
            f["ev"] = "confirm"; f["preview"] = String(describing: p).prefix(300).description
            f["tool"] = p.tool; f["risk"] = "\(p.risk)"; f["reasons"] = p.reasons.joined(separator: "; "); f["warnings"] = p.warnings.joined(separator: "; ")
        case .done(let o): f["ev"] = "done"; f["status"] = o.status.rawValue; f["spoken"] = o.spoken; f["usedLLM"] = o.usedLLM
            f["steps"] = o.steps.count
        default: return
        }
        write(f)
    }
}
