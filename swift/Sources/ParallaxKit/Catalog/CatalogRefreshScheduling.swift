import Foundation

/// Pure scheduling arithmetic for the background catalog refresh.
///
/// iOS owns the actual timing, but the earliest-begin date and the retry policy
/// are our decisions, so they live here where they can be tested without a
/// device or a BGTaskScheduler.
public enum CatalogRefreshScheduling {
    /// The BGTaskScheduler identifier, also listed in `BGTaskSchedulerPermittedIdentifiers`.
    public static let taskIdentifier = "com.wtf403.parallax.catalog-refresh"

    /// The normal interval between refreshes, in seconds (15 minutes).
    public static let defaultInterval: TimeInterval = 15 * 60

    /// After a failure, retry sooner than the full interval but not immediately.
    public static let retryInterval: TimeInterval = 5 * 60

    /// When the next refresh may begin.
    ///
    /// This is a floor, not a promise: iOS decides whether and when the task
    /// actually runs. A failed attempt gets a shorter backoff so a transient
    /// network error does not cost a full interval.
    public static func earliestBeginDate(
        after now: Date,
        interval: TimeInterval = defaultInterval,
        lastAttemptFailed: Bool = false
    ) -> Date {
        now.addingTimeInterval(lastAttemptFailed ? retryInterval : interval)
    }
}
