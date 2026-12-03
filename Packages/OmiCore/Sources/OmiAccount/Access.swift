import Foundation
import OmiFoundation

/// Whether this tester may use Nument right now.
public enum AccessState: Equatable, Sendable {
    /// No device token: setup's sign-in step.
    case signedOut
    /// The server confirmed access (recently).
    case active
    /// The server can't be reached, but the last successful check is under 72 h old: keep working.
    case offline(lastSuccess: Date)
    /// The server said access ended (403 revoked, or 401 for a token it no longer knows).
    case revoked
    /// Unreachable for more than 72 h since the last successful check: paused until a check succeeds.
    case unreachable

    /// Listening, dictation, the panel and the agent may run.
    public var allowsFeatures: Bool {
        switch self {
        case .active, .offline: return true
        case .signedOut, .revoked, .unreachable: return false
        }
    }
}

/// The result of one access check.
public enum CheckOutcome: Equatable, Sendable {
    case ok
    /// 401 / 403.
    case denied
    /// Network failure or a server error (5xx): not proof either way.
    case unreachable
}

/// The access state machine (pure, so it can be tested without a server or a clock).
public enum AccessPolicy {
    /// How long Nument keeps working without reaching the server.
    public static let offlineGrace: TimeInterval = 72 * 3600

    /// - Parameters:
    ///   - outcome: this check's result; nil at launch before any check ran.
    ///   - wasRevoked: the stored account says access ended earlier.
    public static func next(hasToken: Bool, outcome: CheckOutcome?, lastSuccess: Date?, wasRevoked: Bool, now: Date) -> AccessState {
        guard hasToken else { return .signedOut }
        switch outcome {
        case .ok: return .active
        case .denied: return .revoked
        case .unreachable, nil:
            // Access that ended stays ended until the server says otherwise.
            if wasRevoked { return .revoked }
            guard let lastSuccess, now.timeIntervalSince(lastSuccess) <= offlineGrace else { return .unreachable }
            return outcome == nil ? .active : .offline(lastSuccess: lastSuccess)
        }
    }
}

/// Runs access checks (launch, every 5 minutes, on wake, after a 401/403 from the AI proxy) and keeps the result
/// in `account.json`. The app reacts to `onChange` (stop listening, show "Access ended").
@MainActor
public final class AccessController {
    public private(set) var state: AccessState
    public var onChange: (_ new: AccessState, _ old: AccessState) -> Void = { _, _ in }
    /// Fresh usage numbers arrived (Settings → General).
    public var onLimits: (UsageLimits?) -> Void = { _ in }
    /// The plan changed (or arrived): re-apply tool locks and settings.
    public var onEntitlements: (Entitlements) -> Void = { _ in }

    public let store: AccountStore
    private let api: NumentAPI
    private let info: @Sendable () -> DeviceInfo
    private let now: @Sendable () -> Date
    private var inFlight: Task<AccessState, Never>?

    public init(store: AccountStore, api: NumentAPI, info: @escaping @Sendable () -> DeviceInfo = { DeviceInfo.current() },
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.api = api
        self.info = info
        self.now = now
        let a = store.load()
        state = AccessPolicy.next(hasToken: a.isSignedIn, outcome: nil, lastSuccess: a.lastSuccessfulCheck, wasRevoked: a.revoked, now: now())
    }

    public var account: AccountFile { store.load() }
    public var limits: UsageLimits? { store.load().limits }
    /// The signed-in plan (Free until the server says otherwise).
    public var entitlements: Entitlements { store.load().entitlements ?? .free }

    /// Ask for Premium for `feature`; the admin gets an email. Then check every 30 s for 10 minutes so an approval
    /// shows up quickly.
    public func requestPremium(feature: String) async -> Entitlements? {
        guard let token = store.accessToken else { return nil }
        let updated = try? await api.requestPremium(token: token, feature: feature)
        if let updated { apply(updated) }
        watchForApproval()
        return updated
    }

    /// "I want this" on a coming-soon feature.
    public func want(feature: String) async -> Entitlements? {
        guard let token = store.accessToken else { return nil }
        let updated = try? await api.want(token: token, feature: feature)
        if let updated { apply(updated) }
        return updated
    }

    private var approvalWatch: Task<Void, Never>?
    private func watchForApproval() {
        approvalWatch?.cancel()
        approvalWatch = Task { @MainActor [weak self] in
            for _ in 0..<20 {
                try? await Task.sleep(for: .seconds(30))
                guard let self, !Task.isCancelled else { return }
                await self.check()
                if self.entitlements.isPaidPlan { return }
            }
        }
    }

    private func apply(_ e: Entitlements) {
        let changed = store.load().entitlements != e
        store.update { $0.entitlements = e }
        if changed { onEntitlements(e) }
    }

    /// One check against the server (concurrent calls share it).
    @discardableResult
    public func check() async -> AccessState {
        if let inFlight { return await inFlight.value }
        let task = Task { @MainActor [weak self] () -> AccessState in
            guard let self else { return .signedOut }
            return await self.runCheck()
        }
        inFlight = task
        let result = await task.value
        inFlight = nil
        return result
    }

    private func runCheck() async -> AccessState {
        guard let token = store.accessToken else {
            set(.signedOut)
            return state
        }
        let outcome: CheckOutcome
        do {
            let reply = try await api.check(token: token, info: info())
            let at = now()
            store.update {
                $0.lastSuccessfulCheck = at
                $0.revoked = false
                if let l = reply.limits { $0.limits = l }
                if let u = reply.user, u.email != nil || u.id != nil { $0.user = u }
            }
            onLimits(store.load().limits)
            if let e = reply.entitlements { apply(e) }
            outcome = .ok
        } catch let e as NumentAPIError where e.endsAccess {
            store.update { $0.revoked = true }
            outcome = .denied
        } catch {
            outcome = .unreachable
        }
        let a = store.load()
        set(AccessPolicy.next(hasToken: a.isSignedIn, outcome: outcome, lastSuccess: a.lastSuccessfulCheck, wasRevoked: a.revoked, now: now()))
        return state
    }

    /// The browser sign-in finished.
    public func signedIn(token: String, user: NumentUser) {
        let at = now()
        store.update {
            $0.accessToken = token
            $0.user = user
            $0.signedInAt = at
            $0.lastSuccessfulCheck = at
            $0.revoked = false
        }
        set(.active)
    }

    private var usageRefresh: Task<Void, Never>?

    /// Something just spent money (an AI call): re-check in 10 s so Settings shows fresh spend. Calls in the window share one check.
    public func refreshUsageSoon(after delay: Duration = .seconds(10)) {
        guard usageRefresh == nil, store.accessToken != nil else { return }
        usageRefresh = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self else { return }
            self.usageRefresh = nil
            await self.check()
        }
    }

    public func signOut() {
        store.update {
            $0.accessToken = nil
            $0.user = nil
            $0.limits = nil
            $0.entitlements = nil
            $0.revoked = false
        }
        set(.signedOut)
    }

    private func set(_ new: AccessState) {
        let old = state
        state = new
        if new != old { onChange(new, old) }
    }
}
