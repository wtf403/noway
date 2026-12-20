import Foundation

/// Suspends for a retry delay. Injected so tests never wait in real time.
public typealias SpatialJobSleeper = @Sendable (Duration) async throws -> Void

/// Owns the local view of one or more spatial jobs.
///
/// The client is the only place that decides when a failure is retried or when a
/// cancellation wins over an in-flight response. A transport is injected, so the
/// same workflow runs against the deterministic synthetic backend in tests and a
/// real backend later without changing this file.
public actor SpatialJobClient {
    private let transport: any SpatialJobTransport
    private let retryPolicy: SpatialJobRetryPolicy
    private let sleep: SpatialJobSleeper

    private var requests: [SpatialJobID: SpatialJobRequest] = [:]
    private var states: [SpatialJobID: SpatialJobState] = [:]
    private var attemptCounts: [SpatialJobID: Int] = [:]

    public init(
        transport: any SpatialJobTransport,
        retryPolicy: SpatialJobRetryPolicy = SpatialJobRetryPolicy(),
        sleep: @escaping SpatialJobSleeper = { duration in
            try await Task.sleep(for: duration)
        }
    ) {
        self.transport = transport
        self.retryPolicy = retryPolicy
        self.sleep = sleep
    }

    /// Submits a request and tracks it as `queued`.
    ///
    /// A transport that cannot accept the job throws; nothing is tracked then.
    @discardableResult
    public func submit(_ request: SpatialJobRequest) async throws -> SpatialJobID {
        try await transport.submit(request)
        requests[request.id] = request
        states[request.id] = .queued
        attemptCounts[request.id] = 1
        return request.id
    }

    /// The last known state, or nil if the job was never submitted here.
    public func state(of id: SpatialJobID) -> SpatialJobState? {
        states[id]
    }

    /// Submissions made so far, including the first one.
    public func attempts(for id: SpatialJobID) -> Int {
        attemptCounts[id] ?? 0
    }

    /// Polls the backend once and applies the result.
    ///
    /// A transient failure is retried inside this call when the policy allows
    /// it, so the returned state may be `queued` again rather than `failed`.
    /// Terminal states are returned without touching the backend.
    @discardableResult
    public func refresh(_ id: SpatialJobID) async throws -> SpatialJobState {
        guard let current = states[id] else { throw SpatialJobError.unknownJob(id) }
        guard !current.isTerminal else { return current }

        let backend = try await transport.status(of: id)

        // The transport call suspends the actor; a cancellation may have
        // landed meanwhile. Never let a late response overwrite it.
        guard states[id] == current, !(states[id]?.isTerminal ?? true) else {
            return states[id] ?? current
        }

        return try await apply(backend, to: id)
    }

    /// Cancels a job locally and asks the backend to stop it.
    ///
    /// Local intent wins: the state becomes `cancelled` even if the backend is
    /// unreachable, because a job the viewer stopped must not keep polling. The
    /// remote call is best effort and the backend expires anything left behind.
    /// Cancelling an already finished job returns its terminal state unchanged.
    @discardableResult
    public func cancel(_ id: SpatialJobID) async throws -> SpatialJobState {
        guard let current = states[id] else { throw SpatialJobError.unknownJob(id) }
        guard !current.isTerminal else { return current }

        states[id] = .cancelled
        try? await transport.cancel(id)
        return .cancelled
    }

    private func apply(_ backend: SpatialJobBackendState, to id: SpatialJobID) async throws -> SpatialJobState {
        switch backend {
        case .queued:
            states[id] = .queued

        case .processing(let progress):
            states[id] = .processing(progress: Self.clamped(progress))

        case .ready(let result):
            states[id] = .ready(result)

        case .cancelled:
            states[id] = .cancelled

        case .failed(let failure):
            let attempts = attemptCounts[id] ?? 1
            guard retryPolicy.shouldRetry(failure, attemptsMade: attempts),
                  let request = requests[id] else {
                states[id] = .failed(failure)
                return .failed(failure)
            }

            // A retry is pending, so the job is not terminal: it is back in the
            // queue. Keeping `failed` here would let a cancellation during the
            // wait be mistaken for a no-op on a finished job.
            states[id] = .queued
            try await sleep(retryPolicy.delay(afterAttempt: attempts))

            // Cancellation during the backoff must prevent the resubmission.
            guard states[id] == .queued else {
                return states[id] ?? .cancelled
            }

            try await transport.submit(request)

            // And cancellation during the resubmission must still win.
            guard states[id] == .queued else {
                return states[id] ?? .cancelled
            }

            attemptCounts[id] = attempts + 1
            states[id] = .queued
        }

        return states[id] ?? .cancelled
    }

    private static func clamped(_ progress: Double) -> Double {
        guard progress.isFinite else { return 0 }
        return min(max(progress, 0), 1)
    }
}
