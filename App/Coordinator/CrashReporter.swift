import Foundation
import MetricKit
import OmiFoundation

/// Crash and hang reports from macOS (MetricKit), sent as `crash` analytics events on the next launch so the admin
/// page lists them. Stacks hold only binary names and addresses (no text the owner typed or said); capped at 8 KB.
final class CrashReporter: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = CrashReporter()

    func start() {
        MXMetricManager.shared.add(self)
        // Payloads macOS already delivered before we subscribed this launch.
        didReceive(MXMetricManager.shared.pastDiagnosticPayloads)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        for p in payloads {
            for c in p.crashDiagnostics ?? [] {
                var parts: [String] = []
                if let t = c.exceptionType { parts.append("exception \(t)") }
                if let s = c.signal { parts.append("signal \(s)") }
                if let r = c.terminationReason { parts.append(String(r.prefix(200))) }
                send(kind: "crash", summary: parts.isEmpty ? "Crash" : parts.joined(separator: ", "),
                     stack: c.callStackTree.jsonRepresentation(), version: version, os: os)
            }
            for h in p.hangDiagnostics ?? [] {
                let secs = h.hangDuration.converted(to: .seconds).value
                send(kind: "hang", summary: String(format: "Not responding for %.1f s", secs),
                     stack: h.callStackTree.jsonRepresentation(), version: version, os: os)
            }
        }
    }

    private func send(kind: String, summary: String, stack: Data, version: String, os: String) {
        let text = String(decoding: stack.prefix(8_000), as: UTF8.self)
        Telemetry.record("crash", ["kind": .string(kind), "appVersion": .string(version), "os": .string(os),
                                   "summary": .string(String(summary.prefix(500))), "callStack": .string(text)])
        Log.event(.app, "crash_reported", ["kind": .identifier(kind)])
    }
}
