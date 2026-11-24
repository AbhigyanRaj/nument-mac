import AppKit
import Foundation
import OmiAccount
import OmiFoundation
import OmiUI

/// The tester's Nument account in the app: browser sign-in (PKCE), the device token in `account.json`, access checks
/// (launch, every 5 minutes, on wake, after the AI proxy says 401/403) and the analytics uploader.
@MainActor
final class NumentAccount {
    nonisolated static let store = AccountStore(url: AccountStore.standardURL)
    nonisolated static let config = NumentConfig.current()
    static let checkInterval: TimeInterval = 5 * 60

    let api = NumentAPI(config: NumentAccount.config)
    let access: AccessController
    /// Sign-in progress for setup (and the menu's "Sign in…").
    var onSignInPhase: (OnboardingModel.SignInPhase) -> Void = { _ in }
    /// The token changed (signed in or out): AI clients are rebuilt.
    var onTokenChanged: () -> Void = {}
    /// The attempt in progress. The browser callback and a pasted code both answer it; whichever exchanges first wins.
    private var pending: SignInRequest?
    /// A code exchange is in flight (a second answer to the same attempt is ignored meanwhile).
    private var exchanging = false
    private var timer: Timer?
    private var uploader: EventUploader?

    init() {
        access = AccessController(store: Self.store, api: NumentAPI(config: Self.config))
    }

    var isSignedIn: Bool { Self.store.accessToken != nil }
    var email: String { Self.store.load().user?.email ?? "" }
    var appVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0" }

    // MARK: Sign-in

    /// Opens nument.in/login in the browser with a fresh state and PKCE challenge.
    func startSignIn() {
        let account = Self.store.load()
        let request = SignInRequest(deviceID: account.deviceID, deviceName: Host.current().localizedName ?? "Mac",
                                    appVersion: appVersion)
        pending = request
        onSignInPhase(.waiting)
        NSWorkspace.shared.open(request.loginURL(web: Self.config.web))
        Log.event(.app, "signin_started")
    }

    func cancelSignIn() {
        pending = nil
        onSignInPhase(.idle)
    }

    /// "Copy sign-in link": the exact login URL of this attempt, to open in another browser or profile.
    func copyLoginLink() {
        guard let request = pending else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(request.loginURL(web: Self.config.web).absoluteString, forType: .string)
        Log.event(.app, "signin_link_copied")
    }

    /// A code (or the whole `nument://auth?code=…&state=…` link) pasted from the sign-in page. `done` gets an error to
    /// show under the field, or nil once signed in. A wrong code keeps the attempt open, so the browser callback or
    /// another paste can still finish it.
    func submitPastedCode(_ text: String, done: @escaping @MainActor (String?) -> Void) {
        guard let request = pending else {
            // The callback got there first and is finishing; otherwise there's nothing to answer.
            done(exchanging || isSignedIn ? nil : "Sign in again to get a new code.")
            return
        }
        guard !exchanging else { done(nil); return }
        let code: String
        do {
            code = try request.code(fromPasted: text)
        } catch {
            if case .denied = error { pending = nil; onSignInPhase(.failed(error.userMessage)); done(nil); return }
            done(error.pastedMessage)
            Log.event(.app, "signin_paste_rejected", ["reason": .identifier(String(describing: error))])
            return
        }
        Log.event(.app, "signin_paste_submitted")
        exchange(code: code, request: request, pasted: true, done: done)
    }

    /// `nument://auth?code=…&state=…` from the browser. Returns false for links that aren't sign-in callbacks.
    @discardableResult
    func handle(url: URL) -> Bool {
        guard SignInRequest.isCallback(url) else { return false }
        guard let request = pending else {
            // A stale link (another attempt, or one opened twice): ignore it unless we're already signed in.
            if !isSignedIn, !exchanging { onSignInPhase(.failed(SignInError.stateMismatch.userMessage)) }
            return true
        }
        // A pasted code for this attempt is already being exchanged.
        guard !exchanging else { return true }
        let code: String
        do {
            code = try request.code(from: url)
        } catch {
            if error != .stateMismatch { pending = nil }
            onSignInPhase(.failed(error.userMessage))
            Log.event(.app, "signin_failed", ["reason": .identifier(String(describing: error))])
            return true
        }
        exchange(code: code, request: request, pasted: false)
        return true
    }

    /// `POST /v1/auth/exchange` with the attempt's PKCE verifier: the one path for the callback and a pasted code.
    private func exchange(code: String, request: SignInRequest, pasted: Bool, done: @escaping @MainActor (String?) -> Void = { _ in }) {
        // The callback is single-shot (its attempt ends here); a pasted code stays retryable until it works.
        if !pasted { pending = nil }
        exchanging = true
        let api = self.api
        Task { @MainActor [weak self] in
            do {
                let (token, user) = try await api.exchange(code: code, verifier: request.pkce.verifier, deviceID: request.deviceID)
                guard let self else { return }
                self.exchanging = false
                if self.pending == request { self.pending = nil }
                self.access.signedIn(token: token, user: user)
                self.onSignInPhase(.signedIn(email: user.email ?? ""))
                self.onTokenChanged()
                done(nil)
                Log.event(.app, "signin_done", ["via": .identifier(pasted ? "paste" : "callback")])
                Task { await self.access.check() }
            } catch {
                self?.exchanging = false
                let e = SignInError.exchange(error)
                if pasted {
                    done(e.pastedMessage)
                } else {
                    self?.onSignInPhase(.failed(e.userMessage))
                }
                Log.event(.app, "signin_exchange_failed", ["reason": .identifier(e == .badCode ? "bad_code" : "network")])
            }
        }
    }

    func signOut() {
        stopAnalytics()
        access.signOut()
        onTokenChanged()
    }

    // MARK: Access checks

    /// First check now, then every 5 minutes (wake: `checkSoon()`).
    func startChecks() {
        Task { await access.check() }
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkSoon() }
        }
    }

    func checkSoon() {
        guard isSignedIn else { return }
        Task { await access.check() }
    }

    // MARK: Analytics

    /// Starts recording and uploading analytics (signed in and agreed in setup). Safe to call again.
    func startAnalytics() {
        guard uploader == nil, isSignedIn else { return }
        let queue = EventQueue(file: EventQueue.standardFile)
        let up = EventUploader(queue: queue, send: Self.makeSender(api: api, store: Self.store))
        uploader = up
        Telemetry.install(Self.makeSink(up))
        Task { await up.start() }
        // The launch happened before analytics could start: record it now (once per run).
        if !launchRecorded {
            launchRecorded = true
            let info = DeviceInfo.current()
            Telemetry.record("app_launch", ["appVersion": .string(info.appVersion), "build": .string(info.build),
                                            "os": .string(info.os), "model": .string(info.model), "locale": .string(info.locale)])
        }
    }
    private var launchRecorded = false

    func stopAnalytics() {
        Telemetry.install(nil)
        if let up = uploader { Task { await up.stop() } }
        uploader = nil
    }

    /// Quit: one last upload, waiting at most `timeout`.
    func flushOnQuit(timeout: TimeInterval = 2) {
        guard let up = uploader else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await up.flush(force: true)
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }

    /// Built outside the main actor: URLSession and the uploader call these from their own threads.
    nonisolated static func makeSender(api: NumentAPI, store: AccountStore) -> EventUploader.Send {
        { events in
            let account = store.load()
            guard let token = account.accessToken, !token.isEmpty else { throw NumentAPIError.unauthorized }
            try await api.postEvents(events, token: token, deviceID: account.deviceID, info: DeviceInfo.current())
        }
    }

    nonisolated static func makeSink(_ uploader: EventUploader) -> Telemetry.Sink {
        { event in Task { await uploader.record(event) } }
    }
}
