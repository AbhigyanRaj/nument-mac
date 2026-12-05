import os

// macOS 14 stand-ins for Swift's Synchronization `Mutex` and `Atomic` (macOS 15+), same call shapes,
// backed by an unfair lock. Critical sections are tiny (counters, small state), so this is fine on audio threads.

@usableFromInline final class UnfairLock: @unchecked Sendable {
    @usableFromInline let p: UnsafeMutablePointer<os_unfair_lock>
    init() { p = .allocate(capacity: 1); p.initialize(to: os_unfair_lock()) }
    deinit { p.deinitialize(count: 1); p.deallocate() }
    @inlinable func lock() { os_unfair_lock_lock(p) }
    @inlinable func unlock() { os_unfair_lock_unlock(p) }
}

public final class Mutex<Value>: @unchecked Sendable {
    @usableFromInline let lock = UnfairLock()
    @usableFromInline var value: Value
    public init(_ value: Value) { self.value = value }
    @inlinable public func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock(); defer { lock.unlock() }
        return try body(&value)
    }
}

public struct AtomicLoadOrdering: Sendable { public static let relaxed = Self(), acquiring = Self(), sequentiallyConsistent = Self() }
public struct AtomicStoreOrdering: Sendable { public static let relaxed = Self(), releasing = Self(), sequentiallyConsistent = Self() }
public struct AtomicUpdateOrdering: Sendable {
    public static let relaxed = Self(), acquiring = Self(), releasing = Self(), acquiringAndReleasing = Self(), sequentiallyConsistent = Self()
}

public final class Atomic<Value>: @unchecked Sendable {
    @usableFromInline let lock = UnfairLock()
    @usableFromInline var value: Value
    public init(_ value: Value) { self.value = value }
    @inlinable public func load(ordering: AtomicLoadOrdering) -> Value { lock.lock(); defer { lock.unlock() }; return value }
    @inlinable public func store(_ v: Value, ordering: AtomicStoreOrdering) { lock.lock(); value = v; lock.unlock() }
    @discardableResult @inlinable
    public func exchange(_ v: Value, ordering: AtomicUpdateOrdering) -> Value { lock.lock(); defer { lock.unlock() }; let o = value; value = v; return o }
}

extension Atomic where Value: FixedWidthInteger {
    @discardableResult @inlinable
    public func add(_ d: Value, ordering: AtomicUpdateOrdering) -> (oldValue: Value, newValue: Value) {
        lock.lock(); defer { lock.unlock() }
        let o = value; value = o &+ d; return (o, value)
    }
    @discardableResult @inlinable
    public func subtract(_ d: Value, ordering: AtomicUpdateOrdering) -> (oldValue: Value, newValue: Value) {
        lock.lock(); defer { lock.unlock() }
        let o = value; value = o &- d; return (o, value)
    }
}

/// Ordering for the lock-based `Atomic` comes from its lock; a real fence keeps plain-memory writes ordered too.
@inlinable public func atomicMemoryFence(ordering: AtomicUpdateOrdering) { OSMemoryBarrier() }
