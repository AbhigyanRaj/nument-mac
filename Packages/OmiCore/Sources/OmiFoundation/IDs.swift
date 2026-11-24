import Foundation

/// Identifiers and identifiers-adjacent helpers (Part D.8).
public enum OmiIdentifiers {
    public static let bundleID = "com.nument.app"
    public static let logSubsystem = "com.nument.app"
    public static let keychainService = "com.nument.app"
    public static let defaultsSuite = "com.nument.app"
    public static let nativeHostName = "com.nument.app"
    /// The product name (menus, windows, setup). The assistant inside it has its own name (`assistantName`, "Omi").
    public static let productName = "Nument"
}

/// Time-ordered unique IDs (UUID version 7, lowercase) for `TEXT PRIMARY KEY` columns.
/// Sorting the strings sorts by creation time (millisecond precision).
public enum OmiID {
    public static func make(at date: Date = Date()) -> String {
        var generator = SystemRandomNumberGenerator()
        return make(at: date, using: &generator)
    }

    public static func make<G: RandomNumberGenerator>(at date: Date, using generator: inout G) -> String {
        let ms = UInt64(max(0, date.epochMilliseconds))
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<6 {
            bytes[i] = UInt8(truncatingIfNeeded: ms >> (8 * (5 - i)))
        }
        for i in 6..<16 {
            bytes[i] = UInt8.random(in: 0...255, using: &generator)
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x70  // version 7
        bytes[8] = (bytes[8] & 0x3F) | 0x80  // RFC 4122 variant
        let hex = bytes.map { byte -> String in
            let s = String(byte, radix: 16)
            return s.count == 1 ? "0" + s : s
        }.joined()
        let chars = Array(hex)
        return [
            String(chars[0..<8]), String(chars[8..<12]), String(chars[12..<16]),
            String(chars[16..<20]), String(chars[20..<32]),
        ].joined(separator: "-")
    }
}

/// Generates IDs from an injected clock (so tests get deterministic ordering).
public struct IDGenerator: Sendable {
    private let clock: any OmiClock

    public init(clock: any OmiClock = SystemClock()) {
        self.clock = clock
    }

    public func next() -> String { OmiID.make(at: clock.now) }
}

/// Calendar-day keys (`yyyy-MM-dd`, local time) used by `metric_daily.day` and the file log name.
public enum DayKey {
    public static func string(for date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        let y = c.year ?? 1970
        let m = c.month ?? 1
        let d = c.day ?? 1
        return "\(y)-\(m < 10 ? "0" : "")\(m)-\(d < 10 ? "0" : "")\(d)"
    }
}

/// Standard on-disk locations (Part D.5). Everything hangs off `root` so tests can relocate it.
public struct AppPaths: Sendable, Equatable {
    public let root: URL
    public let logs: URL

    public init(root: URL, logs: URL) {
        self.root = root
        self.logs = logs
    }

    /// `~/Library/Application Support/Nument` and `~/Library/Logs/Nument`.
    public static var standard: AppPaths {
        let fm = FileManager.default
        let library = fm.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        return AppPaths(
            root: library.appendingPathComponent("Application Support/Nument", isDirectory: true),
            logs: library.appendingPathComponent("Logs/Nument", isDirectory: true))
    }

    public var database: URL { root.appendingPathComponent("omi.sqlite") }
    public var vectors: URL { root.appendingPathComponent("vectors", isDirectory: true) }
    public var models: URL { root.appendingPathComponent("models", isDirectory: true) }
    public var run: URL { root.appendingPathComponent("run", isDirectory: true) }
    public var bridgeSocket: URL { run.appendingPathComponent("bridge.sock") }
    public var debug: URL { root.appendingPathComponent("debug", isDirectory: true) }
    public var skills: URL { root.appendingPathComponent("skills", isDirectory: true) }
}

public extension OmiIdentifiers {
    /// The app's defaults. Inside Nument.app the standard domain *is* `com.nument.app` (a suite with the app's own
    /// bundle ID doesn't work); in tools/tests we use the named suite.
    static var defaults: UserDefaults {
        Bundle.main.bundleIdentifier == defaultsSuite ? .standard : (UserDefaults(suiteName: defaultsSuite) ?? .standard)
    }
}
