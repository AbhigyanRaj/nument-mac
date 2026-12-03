import Foundation
import OmiFoundation
import Synchronization
import Testing
@testable import OmiAccount

// MARK: - URLProtocol stub (one handler per fake host, so tests can run in parallel)

final class StubProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, Data)
    static let handlers = Mutex<[String: Handler]>([:])
    static let seen = Mutex<[String: [URLRequest]]>([:])

    /// A fake API host whose requests go to `handler`.
    static func host(_ handler: @escaping Handler) -> (NumentConfig, URLSession, String) {
        let host = "t\(UUID().uuidString.prefix(8).lowercased()).test"
        handlers.withLock { $0[host] = handler }
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [StubProtocol.self]
        let cfg = NumentConfig(api: URL(string: "https://\(host)")!, web: URL(string: "https://web.\(host)")!)
        return (cfg, URLSession(configuration: c), host)
    }

    static func requests(_ host: String) -> [URLRequest] { seen.withLock { $0[host] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var req = request
        if req.httpBody == nil, let stream = req.httpBodyStream {
            stream.open()
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buf, maxLength: buf.count); if n <= 0 { break }; data.append(buf, count: n) }
            stream.close()
            req.httpBody = data
        }
        let host = req.url?.host ?? ""
        Self.seen.withLock { $0[host, default: []].append(req) }
        guard let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (status, body) = handler(req)
        if status == 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let resp = HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

func tempDir() -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent("omi-account-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d
}

let info = DeviceInfo(appVersion: "1.0.0", build: "7", os: "macOS 26.1.0", model: "Mac14,2", locale: "en_IN")

// MARK: - PKCE + sign-in URL handling

@Suite struct SignInTests {
    @Test func pkceMatchesRFC7636Vector() {
        let p = PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        #expect(p.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(PKCE.method == "S256")
    }

    @Test func generatedVerifiersAreURLSafeAndUnique() {
        let a = PKCE.generate(), b = PKCE.generate()
        #expect(a.verifier != b.verifier)
        #expect(a.verifier.count == 43)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        #expect(a.verifier.unicodeScalars.allSatisfy(allowed.contains))
        #expect(a.challenge.unicodeScalars.allSatisfy(allowed.contains))
    }

    @Test func loginURLCarriesEveryParameter() throws {
        let r = SignInRequest(deviceID: "dev-1", deviceName: "Abhi's MacBook Air", appVersion: "1.0.0", state: "st+ate", pkce: PKCE(verifier: "v"))
        let url = r.loginURL(web: URL(string: "https://nument.in/")!)
        #expect(url.absoluteString.hasPrefix("https://nument.in/login?"))
        let items = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(items["state"] == "st+ate")
        #expect(items["challenge"] == PKCE.challenge(for: "v"))
        #expect(items["device"] == "dev-1")
        #expect(items["name"] == "Abhi's MacBook Air")
        #expect(items["v"] == "1.0.0")
        #expect(items["redirect"] == "nument://auth")
        #expect(!url.absoluteString.contains("verifier"))
        #expect(url.absoluteString.contains("st%2Bate"))
    }

    @Test func callbackValidation() throws {
        let r = SignInRequest(deviceID: "d", deviceName: "n", appVersion: "1", state: "abc")
        #expect(try r.code(from: URL(string: "nument://auth?code=xyz&state=abc")!) == "xyz")
        #expect(throws: SignInError.stateMismatch) { try r.code(from: URL(string: "nument://auth?code=xyz&state=evil")!) }
        #expect(throws: SignInError.stateMismatch) { try r.code(from: URL(string: "nument://auth?code=xyz")!) }
        #expect(throws: SignInError.missingCode) { try r.code(from: URL(string: "nument://auth?state=abc")!) }
        #expect(throws: SignInError.denied("not_invited")) { try r.code(from: URL(string: "nument://auth?error=not_invited&state=abc")!) }
        #expect(throws: SignInError.notAuthCallback) { try r.code(from: URL(string: "omi://auth?code=x&state=abc")!) }
        #expect(throws: SignInError.notAuthCallback) { try r.code(from: URL(string: "nument://other?code=x&state=abc")!) }
        #expect(SignInRequest.isCallback(URL(string: "nument://auth?code=1")!))
    }

    @Test func pastedBareCode() throws {
        let r = SignInRequest(deviceID: "d", deviceName: "n", appVersion: "1", state: "abc")
        #expect(try r.code(fromPasted: "Xy-12_ab.Z~") == "Xy-12_ab.Z~")   // no state to check on a bare code
        #expect(throws: SignInError.badCode) { try r.code(fromPasted: "two words") }
        #expect(throws: SignInError.badCode) { try r.code(fromPasted: "code=xyz&state=abc") }
        #expect(throws: SignInError.missingCode) { try r.code(fromPasted: "") }
        #expect(throws: SignInError.missingCode) { try r.code(fromPasted: " \n\t ") }
    }

    @Test func pastedFullLinkChecksState() throws {
        let r = SignInRequest(deviceID: "d", deviceName: "n", appVersion: "1", state: "abc")
        #expect(try r.code(fromPasted: "nument://auth?code=xyz&state=abc") == "xyz")
        #expect(try r.code(fromPasted: "NUMENT://auth?state=abc&code=xyz") == "xyz")
        #expect(throws: SignInError.stateMismatch) { try r.code(fromPasted: "nument://auth?code=xyz&state=old") }
        #expect(throws: SignInError.stateMismatch) { try r.code(fromPasted: "nument://auth?code=xyz") }
        #expect(throws: SignInError.missingCode) { try r.code(fromPasted: "nument://auth?state=abc") }
        #expect(throws: SignInError.notAuthCallback) { try r.code(fromPasted: "https://nument.in/login?code=xyz&state=abc") }
        #expect(throws: SignInError.denied("access_denied")) { try r.code(fromPasted: "nument://auth?error=access_denied&state=abc") }
    }

    @Test func pastedTextIsTrimmed() throws {
        let r = SignInRequest(deviceID: "d", deviceName: "n", appVersion: "1", state: "abc")
        #expect(try r.code(fromPasted: "  xyz123\n") == "xyz123")
        #expect(try r.code(fromPasted: "\t\"xyz123\" ") == "xyz123")
        #expect(try r.code(fromPasted: "\n nument://auth?code=xyz&state=abc \n") == "xyz")
        #expect(try r.code(fromPasted: "<nument://auth?code=xyz&state=abc>") == "xyz")
    }

    @Test func pasteMessagesAreInPlainWords() {
        #expect(SignInError.badCode.pastedMessage == "That code didn't work. Get a new one by signing in again.")
        #expect(SignInError.notAuthCallback.pastedMessage == SignInError.badCode.pastedMessage)
        #expect(SignInError.missingCode.pastedMessage.hasPrefix("Paste the code"))
        #expect(SignInError.exchangeFailed("x").pastedMessage.contains("internet"))
    }

    @Test func exchangeErrorsMapToBadCodeOrNetwork() {
        #expect(SignInError.exchange(NumentAPIError.http(400, code: "invalid_grant")) == .badCode)
        #expect(SignInError.exchange(NumentAPIError.http(410, code: nil)) == .badCode)
        #expect(SignInError.exchange(NumentAPIError.unauthorized) == .badCode)
        #expect(SignInError.exchange(NumentAPIError.unreachable) == .exchangeFailed("unreachable"))
        if case .exchangeFailed = SignInError.exchange(NumentAPIError.http(502, code: nil)) {} else { Issue.record("5xx is a network failure") }
    }

    @Test func exchangeRejectsExpiredCode() async throws {
        let (cfg, session, _) = StubProtocol.host { _ in (400, Data(#"{"error":"invalid_code"}"#.utf8)) }
        let api = NumentAPI(config: cfg, session: session)
        do {
            _ = try await api.exchange(code: "old", verifier: "v", deviceID: "d")
            Issue.record("expected the exchange to fail")
        } catch {
            #expect(SignInError.exchange(error) == .badCode)
        }
    }

    @Test func exchangePostsCodeVerifierAndDevice() async throws {
        let (cfg, session, host) = StubProtocol.host { req in
            #expect(req.url?.path == "/v1/auth/exchange")
            #expect(req.httpMethod == "POST")
            let body = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data())) as? [String: String]
            #expect(body == ["code": "c1", "verifier": "v1", "device": "d1"])
            return (200, Data(#"{"accessToken":"tok-123","user":{"id":"u1","email":"a@b.c"}}"#.utf8))
        }
        let api = NumentAPI(config: cfg, session: session)
        let (token, user) = try await api.exchange(code: "c1", verifier: "v1", deviceID: "d1")
        #expect(token == "tok-123")
        #expect(user.email == "a@b.c")
        #expect(StubProtocol.requests(host).count == 1)
    }

    @Test func configReadsEnvironmentOverrides() {
        let c = NumentConfig.current(environment: ["NUMENT_API": "http://localhost:8787", "NUMENT_WEB": "https://staging.nument.in"], defaults: nil)
        #expect(c.api.absoluteString == "http://localhost:8787")
        #expect(c.openAIBase.absoluteString == "http://localhost:8787/v1/ai/openai")
        #expect(c.geminiBase.absoluteString == "http://localhost:8787/v1/ai/gemini")
        let d = NumentConfig.current(environment: ["NUMENT_API": "http://evil.example"], defaults: nil)
        #expect(d.api == NumentConfig.defaultAPI)   // plain http only for localhost
        #expect(d.appcast.absoluteString == "https://api.nument.in/v1/updates/appcast.xml")
    }
}

// MARK: - Account file

@Suite struct AccountStoreTests {
    @Test func savesPrivatelyAndKeepsDeviceID() throws {
        let url = tempDir().appendingPathComponent("account.json")
        let store = AccountStore(url: url)
        let first = store.load()
        #expect(!first.deviceID.isEmpty)
        store.update { $0.accessToken = "secret-token" }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        let reread = AccountStore(url: url).load()
        #expect(reread.deviceID == first.deviceID)
        #expect(reread.accessToken == "secret-token")
        #expect(!reread.description.contains("secret-token"))
    }

    @Test func usageSummary() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        let midnight = cal.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 0))!
        let l = UsageLimits(usedFraction: 0.4, resetsAt: midnight)
        #expect(l.summary(timeZone: TimeZone(identifier: "Asia/Kolkata")!) == "Today: 40% of your daily allowance used · resets 12:00 AM")
        let r = UsageLimits(usedFraction: 0.028, resetsAt: midnight, usedInr: 0.42, capInr: 15)
        #expect(r.summary(timeZone: TimeZone(identifier: "Asia/Kolkata")!) == "Today: 3% of your daily allowance used · resets 12:00 AM")
        #expect(UsageLimits.rupees(0.004) == "under ₹0.01")
        #expect(UsageLimits.rupees(0) == "₹0")
        #expect(UsageLimits(usedFraction: 1.7).usedFraction == 1)
    }

    @Test func heartbeatReplyParsingIsTolerant() {
        let a = NumentAPI.reply(Data(#"{"limits":{"used":40,"limit":100,"resetsAt":"2026-11-24T18:30:00Z"}}"#.utf8))
        #expect(a.limits?.usedFraction == 0.4)
        #expect(a.limits?.resetsAt != nil)
        #expect(NumentAPI.reply(Data(#"{"limits":{"percentUsed":25}}"#.utf8)).limits?.usedFraction == 0.25)
        #expect(NumentAPI.reply(Data(#"{"usedFraction":0.5}"#.utf8)).limits?.usedFraction == 0.5)
        #expect(NumentAPI.reply(Data(#"{"ok":true}"#.utf8)).limits == nil)
        // The live server's shape.
        let live = NumentAPI.reply(Data(#"{"user":{"id":"u1"},"status":"active","limits":{"dailyCapInr":15,"usedTodayInr":0.3,"resetsAt":"2026-11-28T18:30:00.000Z"}}"#.utf8))
        #expect(live.limits?.usedInr == 0.3)
        #expect(live.limits?.capInr == 15)
        #expect(abs((live.limits?.usedFraction ?? 0) - 0.02) < 0.0001)
        #expect(live.limits?.resetsAt != nil)
    }
}

// MARK: - Access state machine

@Suite struct AccessPolicyTests {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func signedOutWithoutToken() {
        #expect(AccessPolicy.next(hasToken: false, outcome: .ok, lastSuccess: t0, wasRevoked: false, now: t0) == .signedOut)
    }

    @Test func okIsActiveAndDeniedIsRevoked() {
        #expect(AccessPolicy.next(hasToken: true, outcome: .ok, lastSuccess: nil, wasRevoked: true, now: t0) == .active)
        #expect(AccessPolicy.next(hasToken: true, outcome: .denied, lastSuccess: t0, wasRevoked: false, now: t0) == .revoked)
        #expect(!AccessState.revoked.allowsFeatures)
    }

    @Test func offlineGraceIs72Hours() {
        let within = t0.addingTimeInterval(71 * 3600), after = t0.addingTimeInterval(73 * 3600)
        let s = AccessPolicy.next(hasToken: true, outcome: .unreachable, lastSuccess: t0, wasRevoked: false, now: within)
        #expect(s == .offline(lastSuccess: t0))
        #expect(s.allowsFeatures)
        let late = AccessPolicy.next(hasToken: true, outcome: .unreachable, lastSuccess: t0, wasRevoked: false, now: after)
        #expect(late == .unreachable)
        #expect(!late.allowsFeatures)
        // Launch (no check yet) inside the grace window works; outside it waits for a check.
        #expect(AccessPolicy.next(hasToken: true, outcome: nil, lastSuccess: t0, wasRevoked: false, now: within) == .active)
        #expect(AccessPolicy.next(hasToken: true, outcome: nil, lastSuccess: t0, wasRevoked: false, now: after) == .unreachable)
    }

    @Test func revokedStaysRevokedWhileOffline() {
        #expect(AccessPolicy.next(hasToken: true, outcome: .unreachable, lastSuccess: t0, wasRevoked: true, now: t0) == .revoked)
        #expect(AccessPolicy.next(hasToken: true, outcome: nil, lastSuccess: t0, wasRevoked: true, now: t0) == .revoked)
    }
}

final class Box<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T
    init(_ v: T) { _value = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return _value }
        set { lock.lock(); _value = newValue; lock.unlock() }
    }
}

@MainActor @Suite struct AccessControllerTests {
    @Test func activeThenRevokedThenRestored() async {
        let reply = Box<(Int, String)>((200, #"{"limits":{"percentUsed":40}}"#))
        let (cfg, session, host) = StubProtocol.host { req in
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer tok")
            let r = reply.value
            return (r.0, Data(r.1.utf8))
        }
        let store = AccountStore(url: tempDir().appendingPathComponent("account.json"))
        let access = AccessController(store: store, api: NumentAPI(config: cfg, session: session), info: { info })
        #expect(access.state == .signedOut)
        var changes: [AccessState] = []
        access.onChange = { new, _ in changes.append(new) }
        access.signedIn(token: "tok", user: NumentUser(email: "t@x.in"))
        #expect(access.state == .active)
        #expect(await access.check() == .active)
        #expect(access.limits?.usedFraction == 0.4)
        let hb = StubProtocol.requests(host).first
        #expect(hb?.url?.path == "/v1/heartbeat")
        let q = URLComponents(url: hb!.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        #expect(q.contains(URLQueryItem(name: "appVersion", value: "1.0.0")))
        #expect(q.contains(URLQueryItem(name: "locale", value: "en_IN")))

        reply.value = (403, #"{"error":"revoked"}"#)
        #expect(await access.check() == .revoked)
        #expect(store.load().revoked)
        reply.value = (200, "{}")
        #expect(await access.check() == .active)
        #expect(changes == [.active, .revoked, .active])
    }

    @Test func unauthorizedEndsAccessAndHeartbeat404FallsBackToMe() async {
        let (cfg, session, host) = StubProtocol.host { req in
            req.url?.path == "/v1/heartbeat" ? (404, Data()) : (401, Data())
        }
        let store = AccountStore(url: tempDir().appendingPathComponent("account.json"))
        let access = AccessController(store: store, api: NumentAPI(config: cfg, session: session), info: { info })
        access.signedIn(token: "tok", user: NumentUser())
        #expect(await access.check() == .revoked)
        #expect(StubProtocol.requests(host).map { $0.url?.path ?? "" } == ["/v1/heartbeat", "/v1/me"])
    }

    @Test func offlineGraceThenPaused() async {
        let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
        let (cfg, session, _) = StubProtocol.host { _ in (0, Data()) }   // network down
        let store = AccountStore(url: tempDir().appendingPathComponent("account.json"))
        let access = AccessController(store: store, api: NumentAPI(config: cfg, session: session), info: { info }, now: { clock.value })
        access.signedIn(token: "tok", user: NumentUser())
        let start = clock.value
        clock.value = start.addingTimeInterval(24 * 3600)
        #expect(await access.check() == .offline(lastSuccess: start))
        clock.value = start.addingTimeInterval(80 * 3600)
        #expect(await access.check() == .unreachable)
    }
}

// MARK: - Analytics queue

@Suite struct EventUploaderTests {
    func event(_ name: String, at date: Date = Date()) -> TelemetryEvent { TelemetryEvent(name: name, at: date) }

    @Test func batchesOf200AndRemovesSent() async {
        let queue = EventQueue(file: nil)
        let sent = Box<[[String]]>([])
        let up = EventUploader(queue: queue) { batch in sent.value.append(batch.map(\.id)) }
        for i in 0..<450 { queue.append(event("e\(i)")) }
        #expect(await up.flush())
        #expect(sent.value.map(\.count) == [200, 200, 50])
        #expect(queue.count == 0)
        #expect(Set(sent.value.flatMap { $0 }).count == 450)   // unique client ids
    }

    @Test func fiftyEventsTriggerAnUpload() async throws {
        let queue = EventQueue(file: nil)
        let sent = Box(0)
        let up = EventUploader(queue: queue) { batch in sent.value += batch.count }
        for i in 0..<49 { await up.record(event("e\(i)")) }
        try await Task.sleep(for: .milliseconds(100))
        #expect(sent.value == 0)
        await up.record(event("e49"))
        for _ in 0..<50 where sent.value == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(sent.value == 50)
    }

    @Test func failureKeepsEventsAndBacksOff() async {
        let queue = EventQueue(file: nil)
        let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
        let fail = Box(true)
        let up = EventUploader(queue: queue, now: { clock.value }) { _ in if fail.value { throw URLError(.notConnectedToInternet) } }
        queue.append(event("a", at: clock.value))
        #expect(await up.flush() == false)
        #expect(queue.count == 1)
        #expect(await up.backoffRemaining == 60)
        #expect(await up.flush() == false)          // still backing off: not tried
        #expect(await up.failureCount == 1)
        clock.value = clock.value.addingTimeInterval(61)
        #expect(await up.flush() == false)
        #expect(await up.backoffRemaining == 120)   // doubled
        fail.value = false
        #expect(await up.flush(force: true))        // quit: try regardless
        #expect(queue.count == 0)
    }

    @Test func dropsEventsOlderThanSevenDays() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let queue = EventQueue(file: nil)
        queue.append(event("old", at: now.addingTimeInterval(-8 * 24 * 3600)))
        queue.append(event("new", at: now.addingTimeInterval(-3600)))
        let sent = Box<[String]>([])
        let up = EventUploader(queue: queue, now: { now }) { batch in sent.value += batch.map(\.name) }
        #expect(await up.flush())
        #expect(sent.value == ["new"])
    }

    @Test func queueSurvivesRelaunch() throws {
        let file = tempDir().appendingPathComponent("events.jsonl")
        let q = EventQueue(file: file)
        q.append(TelemetryEvent(name: "turn", props: ["route": "chat", "ms": 812, "ok": true]))
        q.append(TelemetryEvent(name: "app_launch"))
        let again = EventQueue(file: file)
        #expect(again.all.map(\.name) == ["turn", "app_launch"])
        #expect(again.all.first?.props["ms"] == .int(812))
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    }

    @Test func postsEventsWithEnvelope() async throws {
        let (cfg, session, host) = StubProtocol.host { _ in (202, Data()) }
        let api = NumentAPI(config: cfg, session: session)
        try await api.postEvents([TelemetryEvent(name: "dictation", props: ["words": 12])], token: "tok", deviceID: "dev", info: info)
        let req = try #require(StubProtocol.requests(host).first)
        #expect(req.url?.path == "/v1/events")
        let body = try #require(try JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any])
        #expect(body["device"] as? String == "dev")
        #expect((body["events"] as? [[String: Any]])?.first?["name"] as? String == "dictation")
    }

    @Test func managedKeyStoreServesTokenForProviderKeysOnly() throws {
        let store = ManagedKeyStore { "tok" }
        #expect(try store.get("provider.openai.apiKey") == "tok")
        #expect(try store.get("provider.gemini.apiKey") == "tok")
        #expect(try store.get("backup.key") == nil)
    }
}
