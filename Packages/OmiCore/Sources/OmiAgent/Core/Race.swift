import Foundation
import OmiFoundation
import Synchronization

/// Resolves once with the first value fired (later fires are ignored).
final class Gate<T: Sendable>: Sendable {
    private struct State {
        var value: T?
        var fired = false
        var waiter: CheckedContinuation<T, Never>?
    }

    private let state = Mutex(State())

    func fire(_ value: T) {
        let waiter: CheckedContinuation<T, Never>? = state.withLock { s in
            guard !s.fired else { return nil }
            s.fired = true
            if let w = s.waiter {
                s.waiter = nil
                return w
            }
            s.value = value
            return nil
        }
        waiter?.resume(returning: value)
    }

    func wait() async -> T {
        await withCheckedContinuation { (c: CheckedContinuation<T, Never>) in
            let ready: T? = state.withLock { s in
                if s.fired, let v = s.value { return v }
                s.waiter = c
                return nil
            }
            if let ready { c.resume(returning: ready) }
        }
    }
}

enum Race {
    /// Runs `operation` against a deadline. Returns nil on timeout or when the caller is cancelled; the operation's
    /// task is cancelled either way. Does not wait for an operation that ignores cancellation.
    static func run<T: Sendable>(
        timeout: Duration, clock: any OmiClock, _ operation: @escaping @Sendable () async -> T
    ) async -> T? {
        let gate = Gate<T?>()
        let op = Task { gate.fire(await operation()) }
        let timer = Task {
            do {
                try await clock.sleep(for: timeout)
                gate.fire(nil)
            } catch {}
        }
        let result = await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            gate.fire(nil)
        }
        op.cancel()
        timer.cancel()
        return result
    }
}
