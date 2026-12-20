import Foundation
import os

/// Stable names for the playback phases that are measured.
///
/// The raw values are the signpost names, so an Instruments trace can be
/// filtered by phase without knowing which call site emitted it.
public enum PlaybackPhase: String, CaseIterable, Sendable {
    /// Opening a clip: resolving the asset, its tracks and its duration.
    case openClip = "Open Clip"
    /// Preparing the media: readers, players, outputs and layer streams.
    case prepareMedia = "Prepare Media"
    /// The first frame is on screen.
    case firstFrame = "First Frame"
}

/// One open measurement of a playback phase.
public struct PlaybackInterval: Sendable {
    public let phase: PlaybackPhase
    public let id: UInt64
    /// Monotonic start time in seconds, taken from the instrumentation clock.
    public let startedAt: TimeInterval
}

/// Emits playback phase signposts and measures them on a monotonic clock.
///
/// Every interval is keyed by a caller-chosen `id` (a playback generation
/// counter fits well), so concurrent or cancelled opens never pair the end of
/// one clip with the start of another. Ending an interval that was never
/// started, or ending it twice, is ignored.
///
/// The timing side is plain arithmetic, so it is fully testable with a
/// deterministic clock; the signposts are the only platform side effect.
public final class PlaybackInstrumentation: @unchecked Sendable {
    /// Signpost subsystem, shared with the rest of the app's diagnostics.
    public static let subsystem = "com.wtf403.parallax"
    /// Signpost category for playback measurements.
    public static let category = "Playback"

    /// Disabled instrumentation: still records timings but emits no signposts.
    public static var disabled: PlaybackInstrumentation { PlaybackInstrumentation(enabled: false) }

    private let signposter: OSSignposter
    private let clock: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var open: [UInt64: (interval: PlaybackInterval, state: OSSignpostIntervalState?)] = [:]

    /// - Parameters:
    ///   - enabled: When false, no signpost is emitted. Timings are still
    ///     recorded, which keeps tests and the disabled singleton cheap.
    ///   - clock: Monotonic time source in seconds. Defaults to the system
    ///     uptime, which matches `CACurrentMediaTime`'s monotonic semantics.
    public init(
        enabled: Bool = true,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.signposter = enabled ? OSSignposter(subsystem: Self.subsystem, category: Self.category) : .disabled
        self.clock = clock
    }

    /// Start measuring `phase` for the playback identified by `id`.
    @discardableResult
    public func begin(_ phase: PlaybackPhase, id: UInt64 = 0) -> PlaybackInterval {
        let interval = PlaybackInterval(phase: phase, id: id, startedAt: clock())
        let signpostID = signposter.makeSignpostID()
        let state = signposter.isEnabled
            ? signposter.beginInterval(phase.signpostName, id: signpostID)
            : nil

        lock.lock()
        let stale = open[id]
        open[id] = (interval, state)
        lock.unlock()

        if let stale, let staleState = stale.state {
            signposter.endInterval(stale.interval.phase.signpostName, staleState)
        }
        return interval
    }

    /// Finish the open measurement for `phase` and `id`.
    ///
    /// - Returns: The elapsed seconds, or nil when no matching interval is open.
    @discardableResult
    public func end(_ phase: PlaybackPhase, id: UInt64 = 0) -> TimeInterval? {
        lock.lock()
        guard let entry = open[id], entry.interval.phase == phase else {
            lock.unlock()
            return nil
        }
        open[id] = nil
        lock.unlock()

        if let state = entry.state {
            signposter.endInterval(phase.signpostName, state)
        }
        return clock() - entry.interval.startedAt
    }

    /// Whether `phase` is currently being measured for `id`.
    public func isOpen(_ phase: PlaybackPhase, id: UInt64 = 0) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return open[id]?.interval.phase == phase
    }
}

extension PlaybackPhase {
    /// Signpost name as a `StaticString`, required by `OSSignposter`.
    var signpostName: StaticString {
        switch self {
        case .openClip: "Open Clip"
        case .prepareMedia: "Prepare Media"
        case .firstFrame: "First Frame"
        }
    }
}
