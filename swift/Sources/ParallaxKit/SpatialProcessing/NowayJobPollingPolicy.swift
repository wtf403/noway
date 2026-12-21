import Foundation

/// How the app decides that a job's status is no longer trustworthy.
///
/// The backend is authoritative but not always timely: a job can answer 200
/// forever while nothing advances it (no worker claimed it, a worker died
/// without failing the job, or a lease expired silently). Pending is not
/// progress, so the client stops treating a frozen job as active and shows a
/// retry state instead of an endless spinner.
public struct NowayJobPollingPolicy: Equatable, Sendable {
    /// Consecutive transport failures before the job is marked unresponsive.
    public var maxConsecutiveFailures: Int
    /// Backoff between GET polls, indexed by consecutive successes.
    public var pollDelays: [Duration]
    /// How long a job may show no observable change before it is stalled.
    public var stallTimeout: Duration
    /// How long the server may take to answer one request at all.
    public var requestTimeout: Duration
    /// How long a retry waits before asking the server again.
    public var retryDelay: Duration

    public init(maxConsecutiveFailures: Int = 4,
                pollDelays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(3)],
                stallTimeout: Duration = .seconds(180),
                requestTimeout: Duration = .seconds(15),
                retryDelay: Duration = .seconds(3)) {
        self.maxConsecutiveFailures = max(1, maxConsecutiveFailures)
        self.pollDelays = pollDelays.isEmpty ? [.seconds(1)] : pollDelays
        self.stallTimeout = stallTimeout
        self.requestTimeout = requestTimeout
        self.retryDelay = retryDelay
    }

    public static let `default` = NowayJobPollingPolicy()

    /// Backoff for the given consecutive success count, capped at the last step.
    public func pollDelay(afterSuccesses successes: Int) -> Duration {
        pollDelays[min(max(0, successes), pollDelays.count - 1)]
    }

    /// Whether `failures` consecutive transport errors have used up the budget.
    public func exhausted(afterFailures failures: Int) -> Bool {
        failures >= maxConsecutiveFailures
    }

    /// Whether the job has looked the same for longer than `stallTimeout`.
    /// A server that keeps answering with an unchanged snapshot is not making
    /// progress, even though every request succeeded.
    public func isStalled(unchangedFor idle: Duration) -> Bool {
        idle >= stallTimeout
    }

    /// Stable digest of the fields that show a job moving, so a repeated
    /// snapshot is recognised as "no change" rather than new progress.
    public static func signature(status: String, phase: String?, progress: Double,
                                 processingProgress: Double?, sceneID: String?,
                                 error: String?) -> String {
        [status, phase ?? "", String(progress),
         processingProgress.map { String($0) } ?? "", sceneID ?? "",
         error ?? ""].joined(separator: "|")
    }
}
