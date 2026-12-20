import Foundation

/// A scripted, in-memory backend for tests and previews.
///
/// It is deterministic: job ids come from the request, status calls replay the
/// script in order (repeating the last step), and results are built from fixed
/// fixture values. It never opens a socket, reads a credential or touches the
/// GPU.
public actor SyntheticSpatialBackend: SpatialJobTransport {
    /// One scripted answer for a status call.
    public enum Step: Equatable, Sendable {
        case queued
        case processing(Double)
        case ready
        case failed(SpatialJobFailure)
        case cancelled
        /// Throws `SpatialJobError.unavailable` instead of answering.
        case unavailable
    }

    private let steps: [Step]
    private var stepIndex = 0
    private var jobs: Set<SpatialJobID> = []
    private var cancelled: Set<SpatialJobID> = []
    private let baseDirectory: URL
    private let now: Date

    public private(set) var submittedRequests: [SpatialJobRequest] = []
    public private(set) var cancelledJobs: [SpatialJobID] = []
    public private(set) var statusCallCount = 0

    public init(
        steps: [Step],
        baseDirectory: URL = SpatialProcessingFixture.defaultBaseDirectory,
        now: Date = SpatialProcessingFixture.createdAt
    ) {
        self.steps = steps
        self.baseDirectory = baseDirectory
        self.now = now
    }

    public func submit(_ request: SpatialJobRequest) async throws {
        submittedRequests.append(request)
        jobs.insert(request.id)
    }

    public func status(of id: SpatialJobID) async throws -> SpatialJobBackendState {
        guard jobs.contains(id) else { throw SpatialJobError.unknownJob(id) }
        statusCallCount += 1

        if cancelled.contains(id) { return .cancelled }

        switch nextStep() {
        case .queued:
            return .queued
        case .processing(let progress):
            return .processing(progress: progress)
        case .ready:
            return .ready(
                SpatialProcessingFixture.result(jobID: id, baseDirectory: baseDirectory, createdAt: now)
            )
        case .failed(let failure):
            return .failed(failure)
        case .cancelled:
            cancelled.insert(id)
            return .cancelled
        case .unavailable:
            throw SpatialJobError.unavailable("The synthetic backend is unavailable.")
        }
    }

    public func cancel(_ id: SpatialJobID) async throws {
        guard jobs.contains(id) else { throw SpatialJobError.unknownJob(id) }
        cancelled.insert(id)
        cancelledJobs.append(id)
    }

    private func nextStep() -> Step {
        guard !steps.isEmpty else { return .queued }
        let step = steps[min(stepIndex, steps.count - 1)]
        if stepIndex < steps.count - 1 { stepIndex += 1 }
        return step
    }
}

/// Fixed values shared by the synthetic backend and tests.
public enum SpatialProcessingFixture {
    /// Placeholder for the app container; nothing here reads or writes it.
    public static let defaultBaseDirectory = URL(
        fileURLWithPath: "/var/mobile/Library/Application Support/Parallax/SpatialJobs",
        isDirectory: true
    )

    /// 2026-01-01T00:00:00Z, so every synthetic result compares reliably.
    public static let createdAt = Date(timeIntervalSince1970: 1_767_225_600)
    public static let capturedAt = createdAt.addingTimeInterval(-86_400)

    public static func request(
        id: SpatialJobID = SpatialJobID("synthetic-job-1"),
        title: String = "Synthetic spatial clip",
        capturedAt: Date = capturedAt,
        sourceURL: URL? = nil,
        frameLimit: Int? = nil
    ) -> SpatialJobRequest {
        SpatialJobRequest(
            id: id,
            title: title,
            capturedAt: capturedAt,
            sourceURL: sourceURL ?? defaultBaseDirectory.appendingPathComponent("\(id.rawValue)-source.mov"),
            frameLimit: frameLimit
        )
    }

    public static func result(
        jobID: SpatialJobID,
        baseDirectory: URL = defaultBaseDirectory,
        createdAt: Date = createdAt
    ) -> SpatialProcessingResult {
        let directory = baseDirectory.appendingPathComponent(jobID.rawValue, isDirectory: true)
        return SpatialProcessingResult(
            jobID: jobID,
            title: "Synthetic spatial clip",
            capturedAt: capturedAt,
            createdAt: createdAt,
            clipURL: directory.appendingPathComponent("clip.scpak", isDirectory: true),
            depthTrackURL: directory.appendingPathComponent("depth.mp4"),
            frameCount: 150,
            duration: 5,
            nearDepth: 0.25,
            farDepth: 8,
            isSynthetic: true
        )
    }
}
