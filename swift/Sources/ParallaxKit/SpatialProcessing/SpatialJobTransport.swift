import Foundation

/// What a backend reports for one job.
///
/// This mirrors `SpatialJobState` without the local-only decisions (retry and
/// cancellation intent), which belong to `SpatialJobClient`.
public enum SpatialJobBackendState: Equatable, Sendable {
    case queued
    case processing(progress: Double)
    case ready(SpatialProcessingResult)
    case failed(SpatialJobFailure)
    case cancelled
}

/// The one seam the job workflow needs from a backend.
///
/// Implementations own transport, authentication and compute; this library only
/// owns the state machine. Tests and previews use `SyntheticSpatialBackend`,
/// which never touches the network.
public protocol SpatialJobTransport: Sendable {
    /// Starts a job. Must be idempotent for a given `request.id`, so a retry
    /// after a transient failure resumes the same job rather than duplicating it.
    func submit(_ request: SpatialJobRequest) async throws

    /// Reads the current backend state. Must be a pure observation.
    func status(of id: SpatialJobID) async throws -> SpatialJobBackendState

    /// Best-effort remote cancellation. Idempotent for an already finished job.
    func cancel(_ id: SpatialJobID) async throws
}

/// Errors shared by transports and the job client.
public enum SpatialJobError: Error, Equatable, Sendable, LocalizedError {
    case unknownJob(SpatialJobID)
    case rejected(String)
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .unknownJob(let id):
            "No spatial job is tracked for \(id.rawValue)."
        case .rejected(let reason):
            "The spatial backend rejected the job: \(reason)"
        case .unavailable(let reason):
            "The spatial backend is unavailable: \(reason)"
        }
    }
}
