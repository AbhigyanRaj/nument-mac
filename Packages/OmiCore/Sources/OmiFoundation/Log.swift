import Foundation
import os
import Synchronization

/// Unified-logging categories (Part D.8).
public enum LogCategory: String, CaseIterable, Sendable {
    case app, audio, wake, asr, tts, llm, agent, tools, memory, bridge, store, ui, perf
}

/// A metadata value safe to log publicly and to the file log. There is deliberately no free-text case:
/// user content (transcripts, messages, names, URLs) must go through `Logger` with `privacy: .private`.
public enum LogValue: Sendable, Equatable, CustomStringConvertible {
    case int(Int64)
    case double(Double)
    case bool(Bool)
    /// A code-like token chosen by the developer (error code, stage name, model id). Never user content.
    case token(StaticString)
    /// A dynamic identifier that is not user content (tool name, model id). Caller vouches for it.
    case identifier(String)

    public var description: String {
        switch self {
        case .int(let v): return String(v)
        case .double(let v): return String(format: "%.3f", v)
        case .bool(let v): return v ? "true" : "false"
        case .token(let v): return v.description
        case .identifier(let v): return v
        }
    }

    public static func == (lhs: LogValue, rhs: LogValue) -> Bool {
        lhs.description == rhs.description
    }
}

extension LogValue {
    /// An `Int` value (counts, sizes).
    public static func count(_ value: Int) -> LogValue { .int(Int64(value)) }
    /// A duration in whole milliseconds.
    public static func ms(_ duration: Duration) -> LogValue { .int(duration.milliseconds) }
}

extension LogValue: ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral {
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

/// Thin facade over `os.Logger` (Step 3.1).
///
/// - Use the category loggers directly with explicit privacy for anything dynamic:
///   `Log.asr.info("final ready in \(ms, privacy: .public) ms text=\(text, privacy: .private)")`.
/// - Use `Log.event(...)` for metadata-only events; those also reach the debug file log.
public enum Log {
    public static let subsystem = OmiIdentifiers.logSubsystem

    public static let app = Logger(subsystem: subsystem, category: LogCategory.app.rawValue)
    public static let audio = Logger(subsystem: subsystem, category: LogCategory.audio.rawValue)
    public static let wake = Logger(subsystem: subsystem, category: LogCategory.wake.rawValue)
    public static let asr = Logger(subsystem: subsystem, category: LogCategory.asr.rawValue)
    public static let tts = Logger(subsystem: subsystem, category: LogCategory.tts.rawValue)
    public static let llm = Logger(subsystem: subsystem, category: LogCategory.llm.rawValue)
    public static let agent = Logger(subsystem: subsystem, category: LogCategory.agent.rawValue)
    public static let tools = Logger(subsystem: subsystem, category: LogCategory.tools.rawValue)
    public static let memory = Logger(subsystem: subsystem, category: LogCategory.memory.rawValue)
    public static let bridge = Logger(subsystem: subsystem, category: LogCategory.bridge.rawValue)
    public static let store = Logger(subsystem: subsystem, category: LogCategory.store.rawValue)
    public static let ui = Logger(subsystem: subsystem, category: LogCategory.ui.rawValue)
    public static let perf = Logger(subsystem: subsystem, category: LogCategory.perf.rawValue)

    public static func logger(_ category: LogCategory) -> Logger {
        switch category {
        case .app: return app
        case .audio: return audio
        case .wake: return wake
        case .asr: return asr
        case .tts: return tts
        case .llm: return llm
        case .agent: return agent
        case .tools: return tools
        case .memory: return memory
        case .bridge: return bridge
        case .store: return store
        case .ui: return ui
        case .perf: return perf
        }
    }

    public enum Level: String, Sendable {
        case debug, info, notice, error, fault
    }

    private static let fileSink = Mutex<FileLogSink?>(nil)

    /// Installs (or removes) the debug file log. Only `event`/`error` lines go there — never free text.
    public static func installFileSink(_ sink: FileLogSink?) {
        fileSink.withLock { $0 = sink }
    }

    /// Logs a metadata-only event: a static name plus public, non-content values.
    public static func event(
        _ category: LogCategory, _ name: StaticString, _ metadata: KeyValuePairs<String, LogValue> = [:],
        level: Level = .info
    ) {
        let rendered = render(name: name.description, metadata: Array(metadata))
        let logger = logger(category)
        switch level {
        case .debug: logger.debug("\(rendered, privacy: .public)")
        case .info: logger.info("\(rendered, privacy: .public)")
        case .notice: logger.notice("\(rendered, privacy: .public)")
        case .error: logger.error("\(rendered, privacy: .public)")
        case .fault: logger.fault("\(rendered, privacy: .public)")
        }
        let sink = fileSink.withLock { $0 }
        sink?.write(level: level, category: category, message: rendered)
    }

    /// Logs an `OmiError`: the code is public, the developer detail is private (redacted in release logs)
    /// and never written to the file log.
    public static func error(_ category: LogCategory, _ error: OmiError, context name: StaticString = "error") {
        let code = error.code.rawValue
        logger(category).error(
            "\(name.description, privacy: .public) code=\(code, privacy: .public) detail=\(error.underlying ?? "-", privacy: .private)"
        )
        let sink = fileSink.withLock { $0 }
        sink?.write(level: .error, category: category, message: "\(name.description) code=\(code)")
    }

    /// Replaces user content with its length, for places that must mention it without revealing it.
    public static func redacted(_ text: String) -> String { "<\(text.count) chars>" }

    static func render(name: String, metadata: [(key: String, value: LogValue)]) -> String {
        guard !metadata.isEmpty else { return name }
        return name + " " + metadata.map { "\($0.key)=\($0.value.description)" }.joined(separator: " ")
    }
}

/// Debug file log at `~/Library/Logs/Omi/omi-YYYY-MM-DD.log`: one file per day, 14 days kept,
/// metadata only (event names, durations, error codes).
public final class FileLogSink: Sendable {
    private struct State {
        var day: String?
        var handle: FileHandle?
    }

    public let directory: URL
    public let retentionDays: Int
    private let clock: any OmiClock
    private let state = Mutex(State())

    public init(directory: URL, retentionDays: Int = 14, clock: any OmiClock = SystemClock()) {
        self.directory = directory
        self.retentionDays = retentionDays
        self.clock = clock
    }

    deinit {
        state.withLock { s in try? s.handle?.close() }
    }

    public func fileURL(for day: String) -> URL {
        directory.appendingPathComponent("omi-\(day).log")
    }

    public func write(level: Log.Level, category: LogCategory, message: String) {
        let now = clock.now
        let day = DayKey.string(for: now)
        let stamp = ISO8601DateFormatter.string(
            from: now, timeZone: .current, formatOptions: [.withInternetDateTime, .withFractionalSeconds])
        let line = "\(stamp) \(level.rawValue) [\(category.rawValue)] \(message)\n"
        var rotated = false
        state.withLock { s in
            if s.day != day || s.handle == nil {
                try? s.handle?.close()
                s.handle = openHandle(for: day)
                s.day = day
                rotated = true
            }
            if let handle = s.handle, let data = line.data(using: .utf8) {
                try? handle.write(contentsOf: data)
            }
        }
        if rotated { prune() }
    }

    /// Deletes log files older than `retentionDays`.
    public func prune() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: directory.path) else { return }
        let cutoff = DayKey.string(for: clock.now.addingTimeInterval(-Double(retentionDays) * 86_400))
        for file in files where file.hasPrefix("omi-") && file.hasSuffix(".log") {
            let day = String(file.dropFirst(4).dropLast(4))
            if day < cutoff {
                try? fm.removeItem(at: directory.appendingPathComponent(file))
            }
        }
    }

    private func openHandle(for day: String) -> FileHandle? {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = fileURL(for: day)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
        _ = try? handle.seekToEnd()
        return handle
    }
}
