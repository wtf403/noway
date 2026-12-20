import Foundation

/// A monotonic clock that only moves when told to.
///
/// Inject it as `PlaybackInstrumentation`'s clock in tests so elapsed times are
/// exact instead of wall-clock dependent.
public final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: TimeInterval

    public init(start: TimeInterval = 0) {
        self.now = start
    }

    /// Current time in seconds.
    public var time: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return now
    }

    /// Move the clock forward by `seconds`.
    public func advance(by seconds: TimeInterval) {
        lock.lock()
        now += seconds
        lock.unlock()
    }

    /// A closure suitable for `PlaybackInstrumentation(clock:)`.
    public var read: @Sendable () -> TimeInterval {
        { [weak self] in self?.time ?? 0 }
    }
}
