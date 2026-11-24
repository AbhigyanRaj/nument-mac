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
    private var pending: SignInRequest?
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

    /// `nument://auth?code=…&state=…` from the browser. Returns false for links that aren't sign-in callbacks.
    @discardableResult
    func handle(url: URL) -> Bool {
        guard SignInRequest.isCallback(url) else { return false }
        guard let request = pending else {
            // A stale link (another attempt, or one opened twice): ignore it unless we're already signed in.
            if !isSignedIn { onSignInPhase(.failed(SignInError.stateMismatch.userMessage)) }
            return true
        }
        let code: String
        do {
            code = try request.code(from: url)
        } catch {
            if error != .stateMismatch { pending = nil }
            onSignInPhase(.failed(error.userMessage))
            Log.event(.app, "signin_failed", ["reason": .identifier(String(describing: error))])
            return true
        }
        pending = nil
        let api = self.api
        Task { @MainActor [weak self] in
            do {
                let (token, user) = try await api.exchange(code: code, verifier: request.pkce.verifier, deviceID: request.deviceID)
                guard let self else { return }
                self.access.signedIn(token: token, user: user)
                self.onSignInPhase(.signedIn(email: user.email ?? ""))
                self.onTokenChanged()
                Log.event(.app, "signin_done")
                Task { await self.access.check() }
            } catch {
                self?.onSignInPhase(.failed(SignInError.exchangeFailed("").userMessage))
                Log.event(.app, "signin_exchange_failed")
            }
        }
        return true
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
