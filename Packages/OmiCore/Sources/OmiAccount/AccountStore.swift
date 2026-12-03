import Foundation
import OmiFoundation
import Synchronization

public struct NumentUser: Codable, Sendable, Equatable {
    public var id: String?
    public var email: String?
    public var name: String?
    public init(id: String? = nil, email: String? = nil, name: String? = nil) {
        self.id = id; self.email = email; self.name = name
    }
}

/// Today's use of the daily allowance, from the heartbeat.
public struct UsageLimits: Codable, Sendable, Equatable {
    /// 0…1 of today's allowance used.
    public var usedFraction: Double
    public var resetsAt: Date?
    /// Rupees spent today and the daily cap, when the server sends them (`usedTodayInr`, `dailyCapInr`).
    public var usedInr: Double?
    public var capInr: Double?
    /// This month (Asia/Kolkata calendar month): rupees used, the cap (nil = no monthly cap) and when it resets.
    public var monthUsedInr: Double?
    public var monthCapInr: Double?
    public var monthResetsAt: Date?

    public init(usedFraction: Double, resetsAt: Date? = nil, usedInr: Double? = nil, capInr: Double? = nil) {
        self.usedFraction = min(max(usedFraction, 0), 1)
        self.resetsAt = resetsAt
        self.usedInr = usedInr
        self.capInr = capInr
    }

    /// "Today: ₹0.42 of ₹15 · resets 12:00 AM" (or "Today: 40% of your daily allowance · resets 12:00 AM").
    public func summary(timeZone: TimeZone = .current, locale: Locale = Locale(identifier: "en_US_POSIX")) -> String {
        var reset = "12:00 AM"
        if let resetsAt {
            let f = DateFormatter()
            f.locale = locale
            f.timeZone = timeZone
            f.dateFormat = "h:mm a"
            reset = f.string(from: resetsAt)
        }
        // Percent only: owners see how much of today's allowance is used, never rupees.
        var fraction = usedFraction
        if let usedInr, let capInr, capInr > 0 { fraction = min(max(usedInr / capInr, 0), 1) }
        return "Today: \(Int((fraction * 100).rounded()))% of your daily allowance used · resets \(reset)"
    }

    /// ₹0, ₹0.004 → "under ₹0.01", ₹0.42, ₹15.
    static func rupees(_ v: Double) -> String {
        if v <= 0 { return "₹0" }
        if v < 0.01 { return "under ₹0.01" }
        if v == v.rounded() { return "₹\(Int(v))" }
        return "₹" + String(format: "%.2f", v)
    }
}

/// `account.json` (mode 0600) in Application Support/Nument: the device id (kept across sign-outs), the device
/// access token and the last successful access check. Not the Keychain: self-signed tester builds would prompt.
public struct AccountFile: Codable, Sendable, Equatable, CustomStringConvertible {
    public var deviceID: String
    public var accessToken: String?
    public var user: NumentUser?
    public var signedInAt: Date?
    /// Last time the server confirmed access (heartbeat). Drives the 72 h offline grace.
    public var lastSuccessfulCheck: Date?
    /// The server said this tester's access ended. Cleared by the next successful check.
    public var revoked: Bool
    public var limits: UsageLimits?
    /// The plan and what it includes, from the last heartbeat (nil before the first one: treated as Free).
    public var entitlements: Entitlements?

    public init(deviceID: String = UUID().uuidString.lowercased()) {
        self.deviceID = deviceID
        self.revoked = false
    }

    public var isSignedIn: Bool { !(accessToken ?? "").isEmpty }

    /// Never prints the token.
    public var description: String {
        "AccountFile(device: \(deviceID), signedIn: \(isSignedIn), revoked: \(revoked))"
    }
}

public final class AccountStore: Sendable {
    public let url: URL
    private let cache = Mutex<AccountFile?>(nil)

    public init(url: URL) { self.url = url }

    public static var standardURL: URL { AppPaths.standard.root.appendingPathComponent("account.json") }

    /// The stored account; a new device id is created (and saved) the first time.
    public func load() -> AccountFile {
        if let cached = cache.withLock({ $0 }) { return cached }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: url), let file = try? decoder.decode(AccountFile.self, from: data) {
            cache.withLock { $0 = file }
            return file
        }
        let fresh = AccountFile()
        try? save(fresh)
        return fresh
    }

    public func save(_ file: AccountFile) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(file)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Write to a private temp file, then move it into place, so the token is never readable by others.
        let tmp = dir.appendingPathComponent(".account.\(UUID().uuidString).tmp")
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: url)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        cache.withLock { $0 = file }
    }

    /// Read-modify-write.
    @discardableResult
    public func update(_ change: (inout AccountFile) -> Void) -> AccountFile {
        var file = load()
        change(&file)
        try? save(file)
        return file
    }

    /// The device token (for the AI proxy and the API), nil when signed out.
    public var accessToken: String? {
        let t = load().accessToken
        return (t ?? "").isEmpty ? nil : t
    }
}
