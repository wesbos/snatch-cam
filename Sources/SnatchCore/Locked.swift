import Foundation

/// A value guarded by a lock, so capture/writer queues can update stats while the health monitor reads them.
public final class Locked<Value>: @unchecked Sendable {
    private var v: Value
    private let lock = NSLock()
    public init(_ v: Value) { self.v = v }
    public var value: Value { lock.lock(); defer { lock.unlock() }; return v }
    @discardableResult
    public func mutate<R>(_ f: (inout Value) -> R) -> R { lock.lock(); defer { lock.unlock() }; return f(&v) }
}
