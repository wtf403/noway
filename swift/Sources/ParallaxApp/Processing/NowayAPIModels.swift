#if os(iOS)
import Foundation

/// One processed scene as returned by `GET /v1/scenes` or a ready job.
struct NowaySceneDTO: Codable, Sendable, Identifiable {
    let id: String
    let city: String
    let caption: String
    let capturedAt: Date
    /// The server's verified original timestamp, not its legacy sort key.
    var originalCapturedAt: Date? = nil
    let isMock: Bool
    let format: String
    let manifestURL: String
    let sourceURL: String
    let coverURL: String?
    /// Who made the memory; empty for the demo catalog and older servers.
    let owner: String?

    enum CodingKeys: String, CodingKey {
        case id, city, caption, format, owner
        case capturedAt = "captured_at"
        case originalCapturedAt = "original_captured_at"
        case isMock = "is_mock"
        case manifestURL = "manifest_url"
        case sourceURL = "source_url"
        case coverURL = "cover_url"
    }
}

struct NowayScenesResponse: Codable, Sendable {
    let scenes: [NowaySceneDTO]
}

/// One page of the community feed: recommended scenes plus the cursor for
/// the next page (nil at the end).
struct NowayFeedResponse: Codable, Sendable {
    let scenes: [NowaySceneDTO]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case scenes
        case nextCursor = "next_cursor"
    }
}

/// One processing job. `scene` is present only once the job is ready.
struct NowayJobDTO: Codable, Sendable, Identifiable {
    let id: String
    let status: String
    let progress: Double
    let scene: NowaySceneDTO?
    let error: String?

    var phase: String? = nil
    var processingProgress: Double? = nil

    enum CodingKeys: String, CodingKey {
        case id, status, progress, scene, error, phase
        case processingProgress = "processing_progress"
    }

    /// Statuses after which the server will not change the job again, so the
    /// client must stop polling. `cancelled` is what this app writes locally
    /// and what a future server-side cancel returns; unknown values count as
    /// terminal so a newer server cannot trap an older app in a poll loop.
    static let terminalStatuses: Set<String> = ["ready", "failed", "cancelled"]

    var isTerminal: Bool {
        Self.terminalStatuses.contains(status) || !["queued", "processing"].contains(status)
    }

    /// A ready job whose scene is missing cannot be installed: the server has
    /// nothing to download (for example a demo-finished job with no worker
    /// result). Treat it like a failure instead of polling forever.
    var isReadyWithoutScene: Bool {
        status == "ready" && scene == nil
    }
}

/// The server's answer to `GET /v1/jobs?owner=`: every job one owner uploaded.
struct NowayJobsResponse: Codable, Sendable {
    let jobs: [NowayJobDTO]
}

/// One archived clip from `GET /v1/me/trash?owner=`. The job keeps the scene it
/// had. An archive does not expire: it is removed only with its account, so
/// `restoreDeadline`/`daysLeft` are legacy fields and are not shown.
struct NowayTrashEntryDTO: Codable, Sendable, Identifiable {
    let job: NowayJobDTO
    /// When it was archived (the field keeps the old trash name).
    let deletedAt: Date
    /// Legacy: an archive reports a far-future moment.
    let restoreDeadline: Date
    /// Legacy: whole days until `restoreDeadline`.
    let daysLeft: Int

    var id: String { job.id }
    var scene: NowaySceneDTO? { job.scene }

    enum CodingKeys: String, CodingKey {
        case job
        case deletedAt = "deleted_at"
        case restoreDeadline = "restore_deadline"
        case daysLeft = "days_left"
    }
}

struct NowayTrashResponse: Codable, Sendable {
    let entries: [NowayTrashEntryDTO]
}

enum NowayAPIError: Error, Equatable, Sendable {
    case invalidBaseURL(String)
    case invalidResponse
    case http(status: Int, message: String?)
    case invalidData(String)
    case missingFile(String)
    case unsafeFilename(String)
    case checksumMismatch(String)
    case byteCountMismatch(file: String, expected: Int, actual: Int)
    case emptyFile(String)
    case downloadIncomplete(String)
}

extension NowayAPIError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .invalidBaseURL(let value):
            "The Noway service address \(value) is not a valid HTTP URL."
        case .invalidResponse:
            "The Noway service returned an unreadable response."
        case .http(let status, let message):
            if let message, !message.isEmpty {
                "The Noway service returned HTTP \(status): \(message)"
            } else {
                "The Noway service returned HTTP \(status)."
            }
        case .invalidData(let detail):
            "The Noway service returned invalid data: \(detail)"
        case .missingFile(let name):
            "The downloaded scene is missing \(name)."
        case .unsafeFilename(let name):
            "The scene manifest references an unsafe file name: \(name)"
        case .checksumMismatch(let name):
            "The downloaded file \(name) failed its SHA-256 check."
        case .byteCountMismatch(let file, let expected, let actual):
            "The downloaded file \(file) has \(actual) bytes; the manifest declares \(expected)."
        case .emptyFile(let name):
            "The downloaded file \(name) is empty."
        case .downloadIncomplete(let name):
            "The download of \(name) could not be completed."
        }
    }
}

enum NowayISO8601 {
    static func date(from value: String) -> Date? {
        if let date = try? Date(value, strategy: .iso8601) {
            return date
        }
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return try? Date(value, strategy: fractional)
    }

    static func string(from date: Date) -> String {
        date.formatted(.iso8601)
    }
}

extension JSONDecoder {
    static func noway() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            guard let date = NowayISO8601.date(from: value) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Expected an ISO-8601 date, got \(value)."
                )
            }
            return date
        }
        return decoder
    }
}

extension JSONEncoder {
    static func noway() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}
#endif
