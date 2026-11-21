import AppKit
import CryptoKit
import Foundation
import Network
import OmiBridge
import OmiFoundation
import OmiSecrets

// MARK: - OAuth (Step 19.3): PKCE + loopback redirect, refresh tokens in the Keychain.

public struct GoogleClientConfig: Sendable, Equatable {
    public var clientID: String
    public var clientSecret: String
    public init(clientID: String, clientSecret: String) { self.clientID = clientID; self.clientSecret = clientSecret }
    public static let scopes = [
        "openid", "email", "profile",
        "https://www.googleapis.com/auth/gmail.modify",
        "https://www.googleapis.com/auth/calendar.events",
        "https://www.googleapis.com/auth/calendar.readonly",
        "https://www.googleapis.com/auth/contacts.readonly",
        "https://www.googleapis.com/auth/contacts.other.readonly",
    ]
}

public actor GoogleAuth {
    private let config: GoogleClientConfig
    private let secrets: any SecretStore
    private var access: [String: (token: String, expires: Date)] = [:]

    public enum AuthError: Error, Equatable { case cancelled, noCode, exchangeFailed(String), needsSignIn(String) }

    public init(config: GoogleClientConfig, secrets: any SecretStore) { self.config = config; self.secrets = secrets }

    /// Interactive sign-in. Returns the account email. `loginHint` preselects the account.
    public func signIn(loginHint: String? = nil) async throws -> String {
        let verifier = Self.randomURLSafe(64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = Self.randomURLSafe(16)
        let (port, codeTask) = try await LoopbackReceiver.start(expectedState: state)
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [
            .init(name: "client_id", value: config.clientID), .init(name: "redirect_uri", value: "http://127.0.0.1:\(port)/callback"),
            .init(name: "response_type", value: "code"), .init(name: "scope", value: GoogleClientConfig.scopes.joined(separator: " ")),
            .init(name: "code_challenge", value: challenge), .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state), .init(name: "access_type", value: "offline"), .init(name: "prompt", value: "consent"),
        ] + (loginHint.map { [.init(name: "login_hint", value: $0)] } ?? [])
        guard let url = c.url else { throw AuthError.cancelled }
        await MainActor.run { _ = NSWorkspace.shared.open(url) }
        let code = try await codeTask.value
        let tokens = try await exchange(["code": code, "code_verifier": verifier, "grant_type": "authorization_code",
                                         "redirect_uri": "http://127.0.0.1:\(port)/callback"])
        guard let refresh = tokens["refresh_token"]?.stringValue, let at = tokens["access_token"]?.stringValue else {
            throw AuthError.exchangeFailed("missing tokens")
        }
        let email = try await userEmail(accessToken: at)
        try secrets.set(SecretKey.googleRefreshToken(accountID: email), refresh)
        access[email] = (at, Date().addingTimeInterval((tokens["expires_in"]?.doubleValue ?? 3600) - 300))
        return email
    }

    /// Valid access token for an account (refreshes as needed).
    public func token(for email: String) async throws -> String {
        if let a = access[email], a.expires > Date() { return a.token }
        guard let refresh = try secrets.get(SecretKey.googleRefreshToken(accountID: email)) else { throw AuthError.needsSignIn(email) }
        let t = try await exchange(["refresh_token": refresh, "grant_type": "refresh_token"])
        guard let at = t["access_token"]?.stringValue else {
            if t["error"]?.stringValue == "invalid_grant" { throw AuthError.needsSignIn(email) }
            throw AuthError.exchangeFailed(t["error"]?.stringValue ?? "unknown")
        }
        access[email] = (at, Date().addingTimeInterval((t["expires_in"]?.doubleValue ?? 3600) - 300))
        return at
    }

    private func exchange(_ params: [String: String]) async throws -> JSONValue {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var all = params
        all["client_id"] = config.clientID
        all["client_secret"] = config.clientSecret
        req.httpBody = Data(all.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")" }.joined(separator: "&").utf8)
        let (d, _) = try await URLSession.shared.data(for: req)
        return try JSONDecoder().decode(JSONValue.self, from: d)
    }

    private func userEmail(accessToken: String) async throws -> String {
        var req = URLRequest(url: URL(string: "https://openidconnect.googleapis.com/v1/userinfo")!)
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (d, _) = try await URLSession.shared.data(for: req)
        return try JSONDecoder().decode(JSONValue.self, from: d)["email"]?.stringValue ?? "unknown"
    }

    static func randomURLSafe(_ n: Int) -> String {
        var b = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
        return Data(b).base64URL
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// One-shot HTTP listener on 127.0.0.1 that captures `?code=…&state=…`.
enum LoopbackReceiver {
    static func start(expectedState: String) async throws -> (UInt16, Task<String, Error>) {
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = AsyncStream<UInt16>.makeStream()
        let codeStream = AsyncThrowingStream<String, Error>.makeStream()
        listener.stateUpdateHandler = { st in
            if case .ready = st, let p = listener.port?.rawValue { ready.continuation.yield(p); ready.continuation.finish() }
            if case .failed(let e) = st { codeStream.continuation.finish(throwing: e) }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: .global())
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let req = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                let path = req.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let items = URLComponents(string: "http://x\(path)")?.queryItems ?? []
                let code = items.first { $0.name == "code" }?.value
                let ok = code != nil && items.first { $0.name == "state" }?.value == expectedState
                let body = ok ? "Omi is connected. You can close this tab." : "Sign-in didn't complete. Try again from Omi."
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n<html><body style=\"font:16px -apple-system;padding:40px\">\(body)</body></html>"
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                if ok, let code { codeStream.continuation.yield(code); codeStream.continuation.finish() }
                else if items.contains(where: { $0.name == "error" }) { codeStream.continuation.finish(throwing: GoogleAuth.AuthError.cancelled) }
            }
        }
        listener.start(queue: .global())
        var port: UInt16 = 0
        for await p in ready.stream { port = p }
        let task = Task<String, Error> {
            defer { listener.cancel() }
            for try await code in codeStream.stream { return code }
            throw GoogleAuth.AuthError.noCode
        }
        // Give up after 5 minutes.
        Task { try? await Task.sleep(for: .seconds(300)); codeStream.continuation.finish(throwing: GoogleAuth.AuthError.cancelled) }
        return (port, task)
    }
}

// MARK: - Gmail (Step 19.4)

public struct GmailClient: Sendable {
    let auth: GoogleAuth
    let account: String
    public init(auth: GoogleAuth, account: String) { self.auth = auth; self.account = account }

    public struct Message: Sendable, Equatable {
        public var id, threadID, from, subject, snippet, date: String; public var unread: Bool
        public init(id: String, threadID: String, from: String, subject: String, snippet: String, date: String, unread: Bool) {
            self.id = id; self.threadID = threadID; self.from = from; self.subject = subject; self.snippet = snippet
            self.date = date; self.unread = unread
        }
    }

    func get(_ path: String, query: [URLQueryItem] = []) async throws -> JSONValue {
        var c = URLComponents(string: "https://gmail.googleapis.com/gmail/v1/users/me/\(path)")!
        if !query.isEmpty { c.queryItems = query }
        var req = URLRequest(url: c.url!)
        req.setValue("Bearer \(try await auth.token(for: account))", forHTTPHeaderField: "Authorization")
        let (d, _) = try await URLSession.shared.data(for: req)
        return try JSONDecoder().decode(JSONValue.self, from: d)
    }

    func post(_ path: String, body: JSONValue) async throws -> JSONValue {
        var req = URLRequest(url: URL(string: "https://gmail.googleapis.com/gmail/v1/users/me/\(path)")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(try await auth.token(for: account))", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        let (d, _) = try await URLSession.shared.data(for: req)
        return try JSONDecoder().decode(JSONValue.self, from: d)
    }

    /// Unread inbox (no promotions/social) with metadata only.
    public func inbox(query: String = "in:inbox is:unread newer_than:2d -category:promotions -category:social", max: Int = 15) async throws -> [Message] {
        let list = try await get("messages", query: [.init(name: "q", value: query), .init(name: "maxResults", value: String(max))])
        var out: [Message] = []
        for m in list["messages"]?.arrayValue ?? [] {
            guard let id = m["id"]?.stringValue else { continue }
            let full = try await get("messages/\(id)", query: [.init(name: "format", value: "metadata"),
                                                               .init(name: "metadataHeaders", value: "From"), .init(name: "metadataHeaders", value: "Subject"),
                                                               .init(name: "metadataHeaders", value: "Date")])
            let headers = full["payload"]?["headers"]?.arrayValue ?? []
            func h(_ n: String) -> String { headers.first { $0["name"]?.stringValue == n }?["value"]?.stringValue ?? "" }
            let labels = full["labelIds"]?.arrayValue?.compactMap(\.stringValue) ?? []
            out.append(Message(id: id, threadID: full["threadId"]?.stringValue ?? "", from: h("From"), subject: h("Subject"),
                               snippet: Self.decodeEntities(full["snippet"]?.stringValue ?? ""), date: h("Date"), unread: labels.contains("UNREAD")))
        }
        return out
    }

    /// Sends a plain-text message (reply when threadID + inReplyTo are given). Verify via SENT label.
    public func send(to: String, subject: String, body: String, threadID: String? = nil, inReplyTo: String? = nil) async throws -> String {
        let raw = MIME.plain(to: to, subject: subject, body: body, inReplyTo: inReplyTo)
        var payload: [String: JSONValue] = ["raw": .string(Data(raw.utf8).base64URL)]
        if let threadID { payload["threadId"] = .string(threadID) }
        let r = try await post("messages/send", body: .object(payload))
        guard let id = r["id"]?.stringValue else { throw ToolError.failed(r["error"]?["message"]?.stringValue ?? "send failed") }
        return id
    }

    static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
    }
}

public enum MIME {
    /// RFC 2822 plain-text message with RFC 2047 encoded subject (Hindi/emoji safe).
    public static func plain(to: String, subject: String, body: String, inReplyTo: String? = nil) -> String {
        let subj = subject.allSatisfy(\.isASCII) ? subject : "=?UTF-8?B?\(Data(subject.utf8).base64EncodedString())?="
        var lines = ["To: \(to)", "Subject: \(subj)", "MIME-Version: 1.0", "Content-Type: text/plain; charset=UTF-8", "Content-Transfer-Encoding: base64"]
        if let r = inReplyTo { lines += ["In-Reply-To: \(r)", "References: \(r)"] }
        return lines.joined(separator: "\r\n") + "\r\n\r\n" + Data(body.utf8).base64EncodedString(options: .lineLength76Characters)
    }
}

// MARK: - Calendar (Step 19.5)

public struct CalendarClient: Sendable {
    let auth: GoogleAuth
    let account: String
    public init(auth: GoogleAuth, account: String) { self.auth = auth; self.account = account }

    public struct Event: Sendable, Equatable {
        public var id, title: String; public var start, end: Date?; public var allDay: Bool; public var meetLink: String?
        /// Other people invited (display name or email; the owner left out).
        public var attendees: [String]
        /// The owner declined it, or it was cancelled.
        public var declined: Bool
        public init(id: String, title: String, start: Date?, end: Date?, allDay: Bool = false, meetLink: String? = nil,
                    attendees: [String] = [], declined: Bool = false) {
            self.id = id; self.title = title; self.start = start; self.end = end; self.allDay = allDay; self.meetLink = meetLink
            self.attendees = attendees; self.declined = declined
        }
    }

    public func agenda(from: Date, to: Date, calendar: String = "primary") async throws -> [Event] {
        let iso = ISO8601DateFormatter()
        var c = URLComponents(string: "https://www.googleapis.com/calendar/v3/calendars/\(calendar)/events")!
        c.queryItems = [.init(name: "timeMin", value: iso.string(from: from)), .init(name: "timeMax", value: iso.string(from: to)),
                        .init(name: "singleEvents", value: "true"), .init(name: "orderBy", value: "startTime"), .init(name: "maxResults", value: "50")]
        var req = URLRequest(url: c.url!)
        req.setValue("Bearer \(try await auth.token(for: account))", forHTTPHeaderField: "Authorization")
        let (d, _) = try await URLSession.shared.data(for: req)
        let json = try JSONDecoder().decode(JSONValue.self, from: d)
        return (json["items"]?.arrayValue ?? []).map { e in
            let s = e["start"]?["dateTime"]?.stringValue ?? e["start"]?["date"]?.stringValue
            let en = e["end"]?["dateTime"]?.stringValue ?? e["end"]?["date"]?.stringValue
            let people = e["attendees"]?.arrayValue ?? []
            let me = people.first { $0["self"]?.boolValue == true }
            let others = people.filter { $0["self"]?.boolValue != true && $0["resource"]?.boolValue != true }
                .compactMap { $0["displayName"]?.stringValue ?? $0["email"]?.stringValue }
            let text = [e["location"]?.stringValue, e["description"]?.stringValue].compactMap { $0 }.joined(separator: " ")
            return Event(id: e["id"]?.stringValue ?? "", title: e["summary"]?.stringValue ?? "(no title)",
                         start: s.flatMap(Self.parse), end: en.flatMap(Self.parse), allDay: e["start"]?["date"] != nil,
                         meetLink: e["hangoutLink"]?.stringValue ?? MeetingLinks.first(in: text), attendees: others,
                         declined: me?["responseStatus"]?.stringValue == "declined" || e["status"]?.stringValue == "cancelled")
        }
    }

    /// Creates an event (attendees → invites are sent; caller must have confirmed). Returns the event id.
    public func create(title: String, start: Date, end: Date, attendees: [String] = [], addMeet: Bool = false,
                       reminderMinutes: Int? = nil, calendar: String = "primary") async throws -> String {
        let iso = ISO8601DateFormatter()
        var body: [String: JSONValue] = [
            "summary": .string(title),
            "start": ["dateTime": .string(iso.string(from: start)), "timeZone": "Asia/Kolkata"],
            "end": ["dateTime": .string(iso.string(from: end)), "timeZone": "Asia/Kolkata"],
        ]
        if !attendees.isEmpty { body["attendees"] = .array(attendees.map { ["email": .string($0)] }) }
        if addMeet { body["conferenceData"] = ["createRequest": ["requestId": .string(UUID().uuidString)]] }
        if let m = reminderMinutes { body["reminders"] = ["useDefault": false, "overrides": [["method": "popup", "minutes": .number(Double(m))]]] }
        var c = URLComponents(string: "https://www.googleapis.com/calendar/v3/calendars/\(calendar)/events")!
        c.queryItems = [.init(name: "sendUpdates", value: attendees.isEmpty ? "none" : "all")] + (addMeet ? [.init(name: "conferenceDataVersion", value: "1")] : [])
        var req = URLRequest(url: c.url!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(try await auth.token(for: account))", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(JSONValue.object(body))
        let (d, _) = try await URLSession.shared.data(for: req)
        let json = try JSONDecoder().decode(JSONValue.self, from: d)
        guard let id = json["id"]?.stringValue else { throw ToolError.failed(json["error"]?["message"]?.stringValue ?? "create failed") }
        return id
    }

    public func delete(_ id: String, calendar: String = "primary") async throws {
        var req = URLRequest(url: URL(string: "https://www.googleapis.com/calendar/v3/calendars/\(calendar)/events/\(id)")!)
        req.httpMethod = "DELETE"
        req.setValue("Bearer \(try await auth.token(for: account))", forHTTPHeaderField: "Authorization")
        _ = try await URLSession.shared.data(for: req)
    }

    static func parse(_ s: String) -> Date? {
        if s.count == 10 {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.timeZone = TimeZone(identifier: "Asia/Kolkata")
            return f.date(from: s)
        }
        let f = ISO8601DateFormatter()
        return f.date(from: s) ?? { f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f.date(from: s) }()
    }
}
