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

/// Thin facade over `os.Logger` (Step 3.1) that also mirrors every line to the local file log.
///
/// - Use the category loggers with explicit privacy for anything dynamic:
///   `Log.asr.info("final ready in \(ms, privacy: .public) ms text=\(text, privacy: .private)")`.
///   Private values (and strings without a privacy argument) never reach the file: they become `<private>`.
/// - Use `Log.event(...)` for metadata-only events.
public enum Log {
    public static let subsystem = OmiIdentifiers.logSubsystem

    public static let app = OmiLogger(.app)
    public static let audio = OmiLogger(.audio)
    public static let wake = OmiLogger(.wake)
    public static let asr = OmiLogger(.asr)
    public static let tts = OmiLogger(.tts)
    public static let llm = OmiLogger(.llm)
    public static let agent = OmiLogger(.agent)
    public static let tools = OmiLogger(.tools)
    public static let memory = OmiLogger(.memory)
    public static let bridge = OmiLogger(.bridge)
    public static let store = OmiLogger(.store)
    public static let ui = OmiLogger(.ui)
    public static let perf = OmiLogger(.perf)

    public static func logger(_ category: LogCategory) -> OmiLogger {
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

        var osType: OSLogType {
            switch self {
            case .debug: return .debug
            case .info: return .info
            case .notice: return .default
            case .error: return .error
            case .fault: return .fault
            }
        }
    }

    private static let fileSink = Mutex<FileLogSink?>(nil)

    /// Installs (or removes) the file log. Only masked lines go there: event names, codes, numbers, durations.
    public static func installFileSink(_ sink: FileLogSink?) {
        fileSink.withLock { $0 = sink }
    }

    /// Writes one already-masked line to the file log (no-op when none is installed). Debug lines are skipped.
    static func toFile(_ level: Level, _ category: LogCategory, _ message: String) {
        guard level != .debug, let sink = fileSink.withLock({ $0 }) else { return }
        sink.write(level: level, category: category, message: message)
    }

    /// Logs a metadata-only event: a static name plus public, non-content values.
    public static func event(
        _ category: LogCategory, _ name: StaticString, _ metadata: KeyValuePairs<String, LogValue> = [:],
        level: Level = .info
    ) {
        let rendered = render(name: name.description, metadata: Array(metadata))
        logger(category).os.log(level: level.osType, "\(rendered, privacy: .public)")
        toFile(level, category, rendered)
        Telemetry.forwardLogEvent(name.description, Array(metadata))
    }

    /// Logs an `OmiError`: the code is public, the developer detail is private (redacted in release logs)
    /// and never written to the file log.
    public static func error(_ category: LogCategory, _ error: OmiError, context name: StaticString = "error") {
        let code = error.code.rawValue
        logger(category).os.error(
            "\(name.description, privacy: .public) code=\(code, privacy: .public) detail=\(error.underlying ?? "-", privacy: .private)"
        )
        toFile(.error, category, "\(name.description) code=\(code)")
        Telemetry.record("error", ["code": .string(code), "context": .string(name.description), "area": .string(category.rawValue)])
    }

    /// Replaces user content with its length, for places that must mention it without revealing it.
    public static func redacted(_ text: String) -> String { "<\(text.count) chars>" }

    static func render(name: String, metadata: [(key: String, value: LogValue)]) -> String {
        guard !metadata.isEmpty else { return name }
        return name + " " + metadata.map { "\($0.key)=\($0.value.description)" }.joined(separator: " ")
    }
}

/// Privacy of one interpolated value in an `OmiLogger` message (mirrors `OSLogPrivacy`).
public struct OmiLogPrivacy: Sendable, Equatable {
    enum Kind: Sendable { case open, hidden, auto }
    let kind: Kind
    public static let `public` = OmiLogPrivacy(kind: .open)
    public static let `private` = OmiLogPrivacy(kind: .hidden)
    /// Numbers and booleans are public; everything else is private (the `os.Logger` default).
    public static let auto = OmiLogPrivacy(kind: .auto)
}

/// A log message built by string interpolation. Keeps a masked rendering (private values → `<private>`) for the
/// file, and the full rendering for unified logging, where private values stay redacted outside debugging.
public struct OmiLogMessage: ExpressibleByStringInterpolation, Sendable {
    public struct StringInterpolation: StringInterpolationProtocol, Sendable {
        var masked = ""
        var full = ""
        var hasPrivate = false

        public init(literalCapacity: Int, interpolationCount: Int) {
            masked.reserveCapacity(literalCapacity)
        }

        public mutating func appendLiteral(_ literal: String) {
            masked += literal
            full += literal
        }

        public mutating func appendInterpolation<T>(_ value: T, privacy: OmiLogPrivacy = .auto) {
            let text = String(describing: value)
            let open: Bool
            switch privacy.kind {
            case .open: open = true
            case .hidden: open = false
            case .auto: open = value is any BinaryInteger || value is any BinaryFloatingPoint || value is Bool
            }
            full += text
            if open { masked += text } else { masked += "<private>"; hasPrivate = true }
        }
    }

    public let masked: String
    let full: String
    let hasPrivate: Bool

    public init(stringLiteral value: String) {
        masked = value
        full = value
        hasPrivate = false
    }

    public init(stringInterpolation: StringInterpolation) {
        masked = stringInterpolation.masked
        full = stringInterpolation.full
        hasPrivate = stringInterpolation.hasPrivate
    }
}

/// `os.Logger` with the same call shape (`Log.app.info("…")`) that also writes the masked line to the file log.
public struct OmiLogger: Sendable {
    public let category: LogCategory
    /// The underlying unified-logging logger.
    public let os: Logger

    public init(_ category: LogCategory) {
        self.category = category
        os = Logger(subsystem: Log.subsystem, category: category.rawValue)
    }

    public func debug(_ message: OmiLogMessage) { emit(.debug, message) }
    public func trace(_ message: OmiLogMessage) { emit(.debug, message) }
    public func info(_ message: OmiLogMessage) { emit(.info, message) }
    public func notice(_ message: OmiLogMessage) { emit(.notice, message) }
    public func log(_ message: OmiLogMessage) { emit(.notice, message) }
    public func warning(_ message: OmiLogMessage) { emit(.error, message) }
    public func error(_ message: OmiLogMessage) { emit(.error, message) }
    public func critical(_ message: OmiLogMessage) { emit(.fault, message) }
    public func fault(_ message: OmiLogMessage) { emit(.fault, message) }

    func emit(_ level: Log.Level, _ message: OmiLogMessage) {
        if message.hasPrivate {
            os.log(level: level.osType, "\(message.masked, privacy: .public) | \(message.full, privacy: .private)")
        } else {
            os.log(level: level.osType, "\(message.masked, privacy: .public)")
        }
        Log.toFile(level, category, message.masked)
    }
}

/// Local file log at `~/Library/Logs/Nument/omi.log` (unified logging drops info lines quickly). Masked lines only.
/// Rotates by size: when the file passes `maxBytes` it becomes `omi.log.1` (older copies dropped), so at most
/// `keep` files of `maxBytes` exist. Files are created with mode 0600.
public final class FileLogSink: Sendable {
    private struct State {
        var handle: FileHandle?
        var size = 0
    }

    public let directory: URL
    public let fileName: String
    public let maxBytes: Int
    public let keep: Int
    private let clock: any OmiClock
    private let state = Mutex(State())

    public init(
        directory: URL, fileName: String = "omi.log", maxBytes: Int = 5 * 1_024 * 1_024, keep: Int = 2,
        clock: any OmiClock = SystemClock()
    ) {
        self.directory = directory
        self.fileName = fileName
        self.maxBytes = max(1_024, maxBytes)
        self.keep = max(1, keep)
        self.clock = clock
    }

    deinit {
        state.withLock { s in try? s.handle?.close() }
    }

    /// The live file.
    public var fileURL: URL { directory.appendingPathComponent(fileName) }

    /// `omi.log.1`, `omi.log.2`, … (n ≥ 1).
    public func rotatedURL(_ n: Int) -> URL { directory.appendingPathComponent("\(fileName).\(n)") }

    public func write(level: Log.Level, category: LogCategory, message: String) {
        let stamp = ISO8601DateFormatter.string(
            from: clock.now, timeZone: .current, formatOptions: [.withInternetDateTime, .withFractionalSeconds])
        let flat = message.replacingOccurrences(of: "\n", with: " ")
        guard let data = "\(stamp) \(level.rawValue) [\(category.rawValue)] \(flat)\n".data(using: .utf8) else { return }
        state.withLock { s in
            if s.handle == nil { open(&s) }
            if s.size > 0, s.size + data.count > maxBytes {
                rotate(&s)
            }
            guard let handle = s.handle else { return }
            do {
                try handle.write(contentsOf: data)
                s.size += data.count
            } catch {
                try? handle.close()
                s.handle = nil
            }
        }
    }

    private func open(_ s: inout State) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let handle = try? FileHandle(forWritingTo: fileURL) else { return }
        s.size = Int((try? handle.seekToEnd()) ?? 0)
        s.handle = handle
    }

    private func rotate(_ s: inout State) {
        let fm = FileManager.default
        try? s.handle?.close()
        s.handle = nil
        if keep > 1 {
            try? fm.removeItem(at: rotatedURL(keep - 1))
            if keep > 2 {
                for n in stride(from: keep - 2, through: 1, by: -1) where fm.fileExists(atPath: rotatedURL(n).path) {
                    try? fm.moveItem(at: rotatedURL(n), to: rotatedURL(n + 1))
                }
            }
            try? fm.moveItem(at: fileURL, to: rotatedURL(1))
        } else {
            try? fm.removeItem(at: fileURL)
        }
        open(&s)
    }
}
