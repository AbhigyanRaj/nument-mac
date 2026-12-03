import Foundation
import OmiFoundation

/// What the heartbeat reports about this Mac.
public struct DeviceInfo: Sendable, Equatable, Codable {
    public var appVersion: String
    public var build: String
    public var os: String
    public var model: String
    public var locale: String

    public init(appVersion: String, build: String, os: String, model: String, locale: String) {
        self.appVersion = appVersion; self.build = build; self.os = os; self.model = model; self.locale = locale
    }

    /// This Mac and this app.
    public static func current(bundle: Bundle = .main) -> DeviceInfo {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        let model = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return DeviceInfo(
            appVersion: bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0",
            build: bundle.infoDictionary?["CFBundleVersion"] as? String ?? "0",
            os: "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)",
            model: model.isEmpty ? "Mac" : model,
            locale: Locale.current.identifier)
    }
}

public enum NumentAPIError: Error, Equatable, Sendable {
    /// 401: the device token is missing, expired or unknown.
    case unauthorized
    /// 403: this tester's access was revoked.
    case revoked
    case notFound
    case http(Int, code: String?)
    /// No answer at all (offline, DNS, timeout, TLS).
    case unreachable
    case decoding

    /// Access is over (show "Access ended").
    public var endsAccess: Bool { self == .unauthorized || self == .revoked }
}

/// The heartbeat / `me` reply.
public struct HeartbeatReply: Sendable, Equatable {
    public var user: NumentUser?
    public var limits: UsageLimits?
    public var entitlements: Entitlements?
    public init(user: NumentUser? = nil, limits: UsageLimits? = nil, entitlements: Entitlements? = nil) {
        self.user = user; self.limits = limits; self.entitlements = entitlements
    }
}

/// The Nument backend: sign-in code exchange, heartbeat, analytics. Never logs tokens or bodies.
public struct NumentAPI: Sendable {
    public let config: NumentConfig
    let session: URLSession

    public init(config: NumentConfig, session: URLSession = NumentAPI.makeSession()) {
        self.config = config
        self.session = session
    }

    public static func makeSession() -> URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 20
        c.timeoutIntervalForResource = 60
        c.waitsForConnectivity = false
        c.urlCache = nil
        c.httpCookieStorage = nil
        return URLSession(configuration: c)
    }

    // MARK: Sign-in

    /// `POST /v1/auth/exchange {code, verifier, device}` → `{accessToken, user}`.
    public func exchange(code: String, verifier: String, deviceID: String) async throws -> (token: String, user: NumentUser) {
        var req = URLRequest(url: config.endpoint("/v1/auth/exchange"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: ["code": code, "verifier": verifier, "device": deviceID])
        let data = try await send(req)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = (obj["accessToken"] ?? obj["access_token"]) as? String, !token.isEmpty else {
            throw NumentAPIError.decoding
        }
        return (token, Self.user(obj["user"]))
    }

    // MARK: Access

    /// `GET /v1/heartbeat` with the device info as query items; falls back to `GET /v1/me` when the server has no
    /// heartbeat route (404/405).
    public func check(token: String, info: DeviceInfo) async throws -> HeartbeatReply {
        do {
            return try await heartbeat(token: token, info: info)
        } catch NumentAPIError.notFound {
            return try await me(token: token)
        } catch NumentAPIError.http(405, _) {
            return try await me(token: token)
        }
    }

    public func heartbeat(token: String, info: DeviceInfo) async throws -> HeartbeatReply {
        var c = URLComponents(url: config.endpoint("/v1/heartbeat"), resolvingAgainstBaseURL: false)
        c?.queryItems = [
            URLQueryItem(name: "appVersion", value: info.appVersion), URLQueryItem(name: "build", value: info.build),
            URLQueryItem(name: "os", value: info.os), URLQueryItem(name: "model", value: info.model),
            URLQueryItem(name: "locale", value: info.locale),
        ]
        var req = URLRequest(url: c?.url ?? config.endpoint("/v1/heartbeat"))
        authorize(&req, token)
        req.setValue(info.appVersion, forHTTPHeaderField: "x-nument-app-version")
        return Self.reply(try await send(req))
    }

    public func me(token: String) async throws -> HeartbeatReply {
        var req = URLRequest(url: config.endpoint("/v1/me"))
        authorize(&req, token)
        return Self.reply(try await send(req))
    }

    // MARK: Web search

    public struct SearchResult: Sendable, Equatable {
        public var source: String
        public var answer: String?
        public var results: [(title: String, snippet: String, url: String)]
        public static func == (a: SearchResult, b: SearchResult) -> Bool {
            a.source == b.source && a.answer == b.answer && a.results.map(\.url) == b.results.map(\.url)
        }
    }

    /// `POST /v1/search {q, kind?}` → top results (free sources first, then Google via Serper; cached server-side).
    public func search(token: String, query: String, kind: String? = nil) async throws -> SearchResult {
        var req = URLRequest(url: config.endpoint("/v1/search"))
        req.httpMethod = "POST"
        authorize(&req, token)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["q": String(query.prefix(300)), "locale": "en-IN"]
        if let kind { body["kind"] = kind }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await send(req)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw NumentAPIError.decoding }
        let rows = (obj["results"] as? [[String: Any]] ?? []).prefix(5).map {
            (title: $0["title"] as? String ?? "", snippet: $0["snippet"] as? String ?? "", url: $0["url"] as? String ?? "")
        }
        return SearchResult(source: obj["source"] as? String ?? "", answer: obj["answer"] as? String, results: Array(rows))
    }

    // MARK: Plans

    /// `POST /v1/premium/request {feature}` → the updated plan (an existing pending request is returned, not duplicated).
    public func requestPremium(token: String, feature: String) async throws -> Entitlements? {
        try await postAccess("/v1/premium/request", token: token, body: ["feature": feature])
    }

    /// `POST /v1/interest {feature}`: "I want this" on a coming-soon feature.
    public func want(token: String, feature: String) async throws -> Entitlements? {
        try await postAccess("/v1/interest", token: token, body: ["feature": feature])
    }

    private func postAccess(_ path: String, token: String, body: [String: Any]) async throws -> Entitlements? {
        var req = URLRequest(url: config.endpoint(path))
        req.httpMethod = "POST"
        authorize(&req, token)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await send(req)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let access = (obj["access"] as? [String: Any]) ?? obj
        return (try? JSONSerialization.data(withJSONObject: access)).flatMap(Entitlements.decode)
    }

    // MARK: Analytics

    /// `POST /v1/events {device, appVersion, os, events: [...]}` (at most 200 events).
    public func postEvents(_ events: [TelemetryEvent], token: String, deviceID: String, info: DeviceInfo) async throws {
        struct Body: Encodable {
            let device: String, appVersion: String, build: String, os: String, events: [TelemetryEvent]
        }
        var req = URLRequest(url: config.endpoint("/v1/events"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authorize(&req, token)
        req.httpBody = try JSONEncoder().encode(Body(device: deviceID, appVersion: info.appVersion, build: info.build,
                                                     os: info.os, events: Array(events.prefix(200))))
        _ = try await send(req)
    }

    // MARK: Plumbing

    private func authorize(_ req: inout URLRequest, _ token: String) {
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
    }

    private func send(_ req: URLRequest) async throws -> Data {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            throw NumentAPIError.unreachable
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300: return data
        case 401: throw NumentAPIError.unauthorized
        case 403: throw NumentAPIError.revoked
        case 404: throw NumentAPIError.notFound
        default: throw NumentAPIError.http(status, code: Self.errorCode(data))
        }
    }

    static func errorCode(_ data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let e = obj["error"] as? String { return e }
        return (obj["error"] as? [String: Any])?["code"] as? String ?? obj["code"] as? String
    }

    static func user(_ any: Any?) -> NumentUser {
        guard let u = any as? [String: Any] else { return NumentUser() }
        let id = (u["id"] as? String) ?? (u["id"] as? Int).map(String.init)
        return NumentUser(id: id, email: u["email"] as? String, name: u["name"] as? String)
    }

    /// Tolerant reply parsing: `{user, limits: {usedTodayInr+dailyCapInr | usedFraction | percentUsed | used+limit, resetsAt}}` (limits may also
    /// sit at the top level).
    static func reply(_ data: Data) -> HeartbeatReply {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return HeartbeatReply() }
        let user = obj["user"].map { Self.user($0) }
        let l = (obj["limits"] as? [String: Any]) ?? (obj["usage"] as? [String: Any]) ?? obj
        func num(_ k: String) -> Double? { (l[k] as? NSNumber)?.doubleValue }
        var fraction: Double?
        let usedInr = num("usedTodayInr"), capInr = num("dailyCapInr")
        if let usedInr, let capInr, capInr > 0 { fraction = usedInr / capInr }
        else if let f = num("usedFraction") ?? num("fraction") { fraction = f }
        else if let p = num("percentUsed") ?? num("percent") ?? num("usedPercent") { fraction = p / 100 }
        else if let used = num("used") ?? num("usedToday"), let limit = num("limit") ?? num("dailyLimit") ?? num("allowance"), limit > 0 {
            fraction = used / limit
        }
        func date(_ any: Any?) -> Date? {
            guard let s = any as? String else { return nil }
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f.date(from: s) ?? ISO8601DateFormatter().date(from: s)
        }
        let resets = date(l["resetsAt"] ?? l["resetAt"] ?? l["resets_at"])
        // Admin: no daily cap (null) but spending still shows.
        if fraction == nil, usedInr != nil, l["dailyCapInr"] is NSNull { fraction = 0 }
        var limits = fraction.map {
            UsageLimits(usedFraction: $0, resetsAt: resets, usedInr: usedInr, capInr: capInr.flatMap { $0 > 0 ? $0 : nil })
        }
        limits?.monthUsedInr = num("usedMonthInr")
        limits?.monthCapInr = num("monthlyCapInr").flatMap { $0 > 0 ? $0 : nil }
        limits?.monthResetsAt = date(l["monthResetsAt"])
        let access = (obj["access"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            .flatMap(Entitlements.decode)
        return HeartbeatReply(user: user, limits: limits, entitlements: access)
    }
}
