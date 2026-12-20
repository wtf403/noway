import Foundation

/// A stable, client-assigned identifier for one spatial processing job.
///
/// The identifier travels in `SpatialJobRequest.id`, so a transport can make
/// submission idempotent: re-submitting the same request after a transient
/// failure addresses the same job instead of creating a duplicate.
public struct SpatialJobID: Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// Everything a spatial backend needs to start one job.
///
/// `sourceURL` is a file already on the device. Nothing here is an endpoint,
/// credential or upload target: a transport decides how (and whether) to send it.
public struct SpatialJobRequest: Codable, Equatable, Sendable {
    public var id: SpatialJobID
    public var title: String
    public var capturedAt: Date
    public var sourceURL: URL
    /// Optional cap for a short preview job; nil processes the whole clip.
    public var frameLimit: Int?

    public init(
        id: SpatialJobID,
        title: String,
        capturedAt: Date,
        sourceURL: URL,
        frameLimit: Int? = nil
    ) {
        self.id = id
        self.title = title
        self.capturedAt = capturedAt
        self.sourceURL = sourceURL
        self.frameLimit = frameLimit
    }
}

/// Why a backend could not finish a job.
///
/// The kind is the only thing the retry policy looks at: a transient failure is
/// worth another attempt, a permanent one (bad input, unsupported codec) is not.
public struct SpatialJobFailure: Error, Equatable, Sendable, Codable {
    public enum Kind: String, Codable, Sendable {
        case transient
        case permanent
    }

    public var kind: Kind
    public var message: String

    public init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }
}

/// The finished, device-local artifact of one job.
///
/// Every URL is file-based and points inside the app container. The value is
/// `Codable`, so the app can persist it as an archive sidecar without the
/// library, and it deliberately carries no remote identifier, account or
/// upload target: the archive stays local-first.
public struct SpatialProcessingResult: Codable, Equatable, Sendable {
    public var jobID: SpatialJobID
    public var title: String
    public var capturedAt: Date
    public var createdAt: Date
    /// A `.scpak`-style clip bundle directory.
    public var clipURL: URL
    /// The authored depth track, when the backend produced one.
    public var depthTrackURL: URL?
    public var frameCount: Int
    public var duration: TimeInterval
    public var nearDepth: Float
    public var farDepth: Float
    /// True for results produced by `SyntheticSpatialBackend`, so the app never
    /// presents mock output as a real capture.
    public var isSynthetic: Bool

    public init(
        jobID: SpatialJobID,
        title: String,
        capturedAt: Date,
        createdAt: Date,
        clipURL: URL,
        depthTrackURL: URL? = nil,
        frameCount: Int,
        duration: TimeInterval,
        nearDepth: Float,
        farDepth: Float,
        isSynthetic: Bool
    ) {
        self.jobID = jobID
        self.title = title
        self.capturedAt = capturedAt
        self.createdAt = createdAt
        self.clipURL = clipURL
        self.depthTrackURL = depthTrackURL
        self.frameCount = frameCount
        self.duration = duration
        self.nearDepth = nearDepth
        self.farDepth = farDepth
        self.isSynthetic = isSynthetic
    }

    /// Stable key for an archive entry. Derived, so it can never drift from the job.
    public var archiveID: String { jobID.rawValue }
}

/// The local lifecycle of one job.
public enum SpatialJobState: Equatable, Sendable {
    case queued
    case processing(progress: Double)
    case ready(SpatialProcessingResult)
    case failed(SpatialJobFailure)
    case cancelled

    /// True once no further backend response can change the state.
    public var isTerminal: Bool {
        switch self {
        case .ready, .failed, .cancelled: true
        case .queued, .processing: false
        }
    }

    public var progress: Double? {
        switch self {
        case .processing(let progress): progress
        default: nil
        }
    }

    public var result: SpatialProcessingResult? {
        switch self {
        case .ready(let result): result
        default: nil
        }
    }

    public var failure: SpatialJobFailure? {
        switch self {
        case .failed(let failure): failure
        default: nil
        }
    }
}

/// How often, and how patiently, a transient failure is retried.
///
/// `delays` is a schedule rather than a formula so tests and the app can agree
/// on exact waits; the last delay repeats if more attempts are allowed.
public struct SpatialJobRetryPolicy: Equatable, Sendable {
    /// Total submissions allowed, including the first. 1 means no retry.
    public var maxAttempts: Int
    public var delays: [Duration]

    public init(
        maxAttempts: Int = 3,
        delays: [Duration] = [.seconds(2), .seconds(8), .seconds(30)]
    ) {
        self.maxAttempts = max(1, maxAttempts)
        self.delays = delays.map { $0 < .zero ? .zero : $0 }
    }

    public static let noRetries = SpatialJobRetryPolicy(maxAttempts: 1, delays: [])

    public func delay(afterAttempt attempt: Int) -> Duration {
        guard !delays.isEmpty else { return .zero }
        return delays[min(max(attempt, 1) - 1, delays.count - 1)]
    }

    public func shouldRetry(_ failure: SpatialJobFailure, attemptsMade: Int) -> Bool {
        failure.kind == .transient && attemptsMade < maxAttempts
    }
}
