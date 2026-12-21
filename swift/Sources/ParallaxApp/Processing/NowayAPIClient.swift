#if os(iOS)
import Foundation
import os
import ParallaxKit
import UniformTypeIdentifiers

/// An immutable private-store credential cannot silently adopt the next login.
struct NowayResultBinding: Sendable, Equatable {
    let scope: String
    let bearer: String
    let epoch: UUID

    init?(scope: String?, bearer: String) {
        guard let scope, scope.utf8.count == 64, scope.utf8.allSatisfy({
            (48...57).contains($0) || (97...102).contains($0)
        }), !bearer.isEmpty else { return nil }
        self.scope = scope
        self.bearer = bearer
        self.epoch = UUID()
    }
}

/// The private library must be verified online on cold launch. No scope or
/// proof is reconstructed from preferences, cached metadata, or old files.
struct NowayOnlineLibraryGate: Sendable {
    private(set) var binding: NowayResultBinding?
    private var verifiedScope: String?
    private(set) var hasScopeConflict = false

    mutating func confirm(scope: String?, bearer: String) {
        guard !hasScopeConflict, let candidate = NowayResultBinding(scope: scope, bearer: bearer) else {
            lock()
            return
        }
        guard verifiedScope == nil || verifiedScope == candidate.scope else {
            hasScopeConflict = true
            lock()
            return
        }
        verifiedScope = candidate.scope
        if binding?.bearer != bearer || binding?.scope != candidate.scope { binding = candidate }
    }

    mutating func lock() { binding = nil }
}

enum NowayRequestIdentity: Sendable {
    case current
    case pinned(NowayResultBinding?)
    @MainActor func requireCurrentBinding() throws {
        switch self {
        case .current:
            break
        case .pinned(let binding?):
            guard NowayAppleAccount.shared.privateResultBinding?.epoch == binding.epoch else { throw CancellationError() }
        case .pinned(nil):
            // A pending/changed signed-in account is not a guest session.
            guard !NowayAppleAccount.shared.connected else { throw CancellationError() }
        }
    }
    var movieSession: String? {
        if case .pinned(let binding) = self { return binding?.bearer }
        return nil
    }
}

struct NowayHealth: Codable, Sendable {
    let status: String
    let mode: String
}

/// Thin HTTP client for the local Noway processing service.
///
/// `baseURL` is captured when the client is created so a Settings change takes
/// effect on the next request. Media URLs returned by the service are relative
/// and are resolved by the scene installer against this same base URL.
struct NowayAPIClient: Sendable {
    let baseURL: URL
    let session: URLSession

    let identity: NowayRequestIdentity

    init(baseURL: URL, session: URLSession = .noway, identity: NowayRequestIdentity = .current) {
        self.identity = identity
        self.baseURL = baseURL
        self.session = session
    }

    func health() async throws -> NowayHealth {
        try await get("health", as: NowayHealth.self)
    }

    func scenes() async throws -> [NowaySceneDTO] {
        let response = try await get("v1/scenes", as: NowayScenesResponse.self)
        return response.scenes
    }

    /// One page of the community feed: recommended scenes from everyone.
    func feed(cursor: String? = nil, limit: Int = 20) async throws -> NowayFeedResponse {
        var path = "v1/feed?limit=\(limit)"
        if let cursor, !cursor.isEmpty,
           let escaped = Self.queryEscaped(cursor) {
            path += "&cursor=\(escaped)"
        }
        return try await get(path, as: NowayFeedResponse.self)
    }

    /// Ready scenes uploaded by one owner (the device's client id).
    func myScenes(owner: String) async throws -> [NowaySceneDTO] {
        guard let escaped = Self.queryEscaped(owner) else {
            return []
        }
        let response = try await get("v1/me/scenes?owner=\(escaped)", as: NowayScenesResponse.self)
        return response.scenes
    }

    func job(id: String) async throws -> NowayJobDTO {
        try await get("v1/jobs/\(id)", as: NowayJobDTO.self)
    }

    /// Consumes full job snapshots rather than assuming that a reconnect saw every
    /// intermediate update. A legacy server or proxy can fall back to regular GET.
    func jobEvents(id: String, onJob: @Sendable (NowayJobDTO) async throws -> Void) async throws {
        var request = try makeRequest(path: "v1/jobs/\(id)/events", method: "GET")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request = try await Self.scoped(request, base: baseURL, identity: identity)
        let (bytes, response) = try await session.bytes(for: request, delegate: NowayNoUploadRedirects())
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200, http.mimeType == "text/event-stream" else {
            throw NowayAPIError.invalidResponse
        }
        var decoder = NowayJobEventDecoder()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard let frame = try decoder.push(byte) else { continue }
            let job = try JSONDecoder.noway().decode(NowayJobDTO.self, from: frame)
            guard job.id == id else { throw NowayAPIError.invalidResponse }
            try await onJob(job)
            if job.isTerminal { return }
        }
        throw NowayAPIError.invalidResponse
    }

    /// Stops a queued or processing job on the server. Idempotent: an already
    /// cancelled job returns its final state instead of an error.
    func cancelJob(id: String) async throws -> NowayJobDTO {
        let request = try await Self.scoped(try makeRequest(path: "v1/jobs/\(id)/cancel", method: "POST"), base: baseURL, identity: identity)
        let (data, response) = try await session.data(for: request, delegate: request.value(forHTTPHeaderField: "Authorization") == nil ? nil : NowayNoUploadRedirects())
        return try Self.decode(NowayJobDTO.self, data: data, response: response)
    }

    /// Puts a failed clip back in the queue as the same job, with the upload
    /// the server already holds. Retry resumes; it never sends a second copy.
    func retryJob(id: String) async throws -> NowayJobDTO {
        let request = try await Self.scoped(try makeRequest(path: "v1/jobs/\(id)/retry", method: "POST"), base: baseURL, identity: identity)
        let (data, response) = try await session.data(for: request, delegate: request.value(forHTTPHeaderField: "Authorization") == nil ? nil : NowayNoUploadRedirects())
        return try Self.decode(NowayJobDTO.self, data: data, response: response)
    }

    /// Jobs one owner uploaded, newest first. Empty `statuses` lists every
    /// job; the active ones are what the gallery shows as preparing.
    func jobs(owner: String, statuses: [String] = []) async throws -> [NowayJobDTO] {
        guard let escaped = Self.queryEscaped(owner) else {
            return []
        }
        var path = "v1/jobs?owner=\(escaped)"
        if !statuses.isEmpty {
            let values = statuses.joined(separator: ",")
            if let filtered = Self.queryEscaped(values) {
                path += "&status=\(filtered)"
            }
        }
        return try await get(path, as: NowayJobsResponse.self).jobs
    }

    /// Archives one of this owner's clips. It is hidden everywhere at once and
    /// stays restorable from the settings until the account is deleted.
    func removeJob(id: String, owner: String) async throws {
        guard let escaped = Self.queryEscaped(owner) else {
            throw NowayAPIError.invalidBaseURL(owner)
        }
        var request = try makeRequest(path: "v1/jobs/\(id)?owner=\(escaped)", method: "DELETE")
        request = try await Self.scoped(request, base: baseURL, identity: identity)
        let (data, response) = try await session.data(for: request)
        try Self.validate(response: response, data: data)
    }

    /// Brings a removed clip back.
    func restoreJob(id: String, owner: String) async throws -> NowayJobDTO {
        guard let escaped = Self.queryEscaped(owner) else {
            throw NowayAPIError.invalidBaseURL(owner)
        }
        var request = try makeRequest(path: "v1/jobs/\(id)/restore?owner=\(escaped)", method: "POST")
        request = try await Self.scoped(request, base: baseURL, identity: identity)
        let (data, response) = try await session.data(for: request)
        return try Self.decode(NowayJobDTO.self, data: data, response: response)
    }

    /// This owner's removed clips, newest first, with their restore deadlines.
    func trash(owner: String) async throws -> [NowayTrashEntryDTO] {
        guard let escaped = Self.queryEscaped(owner) else {
            return []
        }
        return try await get("v1/me/trash?owner=\(escaped)", as: NowayTrashResponse.self).entries
    }

    /// Percent-encodes a query value. `.urlQueryAllowed` keeps `&`, `=` and
    /// `+`, so an owner id such as `a&b` or a cursor containing those would
    /// split the query; the server's opaque cursors may contain any character.
    static func queryEscaped(_ value: String) -> String? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    func submit(
        videoURL: URL,
        city: String?,
        capturedAt: Date,
        clientID: String,
        format: String,
        owner: String? = nil,
        onBodyProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> NowayJobDTO {
        if format == "mp4-v1" {
            guard identity.movieSession != nil, NowayUploadOrigin.acceptsSession(for: baseURL.appendingPathComponent("v1/jobs"))
            else { throw NowayAPIError.invalidData("Sign in to this service before submitting a private movie.") }
        }
        var fields: [(String, String)] = [
            ("captured_at", NowayISO8601.string(from: capturedAt)),
            ("client_id", clientID),
            ("format", format),
        ]
        // captured_at is a legacy ordering field and may be the upload time.
        // Only our camera's explicit recording-start marker proves provenance.
        if let original = NowayOriginalCaptureDate.read(videoURL) {
            fields.append(("original_captured_at", original))
        }
        if let city, !city.isEmpty {
            fields.append(("city", city))
        }
        if let owner, !owner.isEmpty {
            fields.append(("owner", owner))
        }

        let boundary = "NowayBoundary-\(UUID().uuidString)"
        let bodyURL = try Self.writeMultipartBody(
            videoURL: videoURL,
            fields: fields,
            boundary: boundary
        )
        defer { try? FileManager.default.removeItem(at: bodyURL) }

        var request = try makeRequest(path: "v1/jobs", method: "POST")
        request.setValue(
            "multipart/form-data; boundary=\(boundary)",
            forHTTPHeaderField: "Content-Type"
        )
        request = try await Self.scoped(request, base: baseURL, identity: identity)
        // Never replay the original private media or its session to another URL.
        let (data, response) = try await session.upload(for: request, fromFile: bodyURL,
                                                       delegate: NowayNoUploadRedirects(onBodyProgress: onBodyProgress))
        return try Self.decode(NowayJobDTO.self, data: data, response: response)
    }

    private func get<T: Decodable>(_ path: String, as type: T.Type) async throws -> T {
        var request = try makeRequest(path: path, method: "GET")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request = try await Self.scoped(request, base: baseURL, identity: identity)
        let (data, response) = try await session.data(for: request, delegate: request.value(forHTTPHeaderField: "Authorization") == nil ? nil : NowayNoUploadRedirects())
        return try Self.decode(type, data: data, response: response)
    }

    static func scoped(_ request: URLRequest, base: URL, identity: NowayRequestIdentity = .current) async throws -> URLRequest {
        try await identity.requireCurrentBinding()
        var request = request
        guard let url = request.url else { return request }
        let method = request.httpMethod ?? "GET"
        guard NowayUploadOrigin.accepts(method: method, endpoint: url, base: base) else { return request }
        let token: String?
        switch identity {
        case .current: token = await NowayAppleAccount.shared.processingSession(method: method, endpoint: url, base: base)
        case .pinned(let binding): token = binding?.bearer
        }
        if let token {
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// The product runtime advertises the format it implements. Old or manual
    /// backends retain their historical upload contract. A connection failure
    /// must not quietly send the clip to a different processing pipeline.
    func captureFormat() async throws -> String {
        struct Capabilities: Decodable { let capture_format: String?; let capture_pipeline: String? }
        guard NowayUploadOrigin.accepts(method: "POST", endpoint: baseURL.appendingPathComponent("v1/jobs"), base: baseURL)
        else { return "splat-video-v1" }
        do {
            let meta = try await get("v1/meta", as: Capabilities.self)
            if let format = meta.capture_format {
                guard (format == "depth-video-v1" && meta.capture_pipeline == "vda-depth-v1")
                    || (format == "mp4-v1" && meta.capture_pipeline == "mp4-passthrough-v1") else {
                    throw NowayAPIError.invalidData("Unsupported advertised capture pipeline.")
                }
                return format
            }
        } catch NowayAPIError.http(status: 404, message: _) { }
        return "splat-video-v1"
    }

    /// Whether this service explicitly advertises the mock MP4 passthrough
    /// capture. The developer switch may only ask for `mp4-v1` when both the
    /// format and its pipeline are advertised; a silent fallback to a spatial
    /// pipeline would mislabel an ordinary movie, so an unclear answer is no.
    func advertisesMockMP4Capture() async -> Bool {
        struct Capabilities: Decodable { let capture_format: String?; let capture_pipeline: String? }
        guard NowayUploadOrigin.accepts(method: "POST", endpoint: baseURL.appendingPathComponent("v1/jobs"), base: baseURL)
        else { return false }
        guard let meta = try? await get("v1/meta", as: Capabilities.self) else { return false }
        return meta.capture_format == "mp4-v1" && meta.capture_pipeline == "mp4-passthrough-v1"
    }

    private func makeRequest(path: String, method: String) throws -> URLRequest {
        guard let url = NowayAPIConfiguration.resolve(path, against: baseURL),
              url.scheme == "http" || url.scheme == "https" else {
            throw NowayAPIError.invalidBaseURL(baseURL.absoluteString)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 60
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(
            String(NowayAPIConfiguration.contractVersion),
            forHTTPHeaderField: NowayAPIConfiguration.contractHeader
        )
        return request
    }

    static func decode<T: Decodable>(
        _ type: T.Type,
        data: Data,
        response: URLResponse
    ) throws -> T {
        try validate(response: response, data: data)
        do {
            return try JSONDecoder.noway().decode(type, from: data)
        } catch {
            throw NowayAPIError.invalidData(error.localizedDescription)
        }
    }

    static func validate(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw NowayAPIError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw NowayAPIError.http(status: http.statusCode, message: errorMessage(from: data))
        }
    }

    private static func errorMessage(from data: Data) -> String? {
        struct Body: Decodable {
            let detail: String?
            let error: String?
            let message: String?
        }
        if let body = try? JSONDecoder().decode(Body.self, from: data) {
            if let detail = body.detail, !detail.isEmpty { return detail }
            if let error = body.error, !error.isEmpty { return error }
            if let message = body.message, !message.isEmpty { return message }
        }
        guard !data.isEmpty, let text = String(data: data.prefix(400), encoding: .utf8) else {
            return nil
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Multipart upload

    /// Streams the movie into a temporary multipart file instead of holding the
    /// whole clip in memory.
    private static func writeMultipartBody(
        videoURL: URL,
        fields: [(String, String)],
        boundary: String
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("NowayUploads", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bodyURL = directory.appendingPathComponent("\(UUID().uuidString).multipart")
        guard FileManager.default.createFile(atPath: bodyURL.path, contents: nil) else {
            throw NowayAPIError.downloadIncomplete(bodyURL.lastPathComponent)
        }

        let output = try FileHandle(forWritingTo: bodyURL)
        do {
            for (name, value) in fields {
                let safeValue = value
                    .replacingOccurrences(of: "\r", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                try output.write(contentsOf: Data(
                    "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(safeValue)\r\n".utf8
                ))
            }

            let filename = videoURL.lastPathComponent
                .replacingOccurrences(of: "\"", with: "")
            let mime = UTType(filenameExtension: videoURL.pathExtension)?.preferredMIMEType
                ?? "application/octet-stream"
            try output.write(contentsOf: Data(
                "--\(boundary)\r\nContent-Disposition: form-data; name=\"video\"; filename=\"\(filename)\"\r\nContent-Type: \(mime)\r\n\r\n".utf8
            ))

            let input = try FileHandle(forReadingFrom: videoURL)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }

            try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
            try output.close()
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: bodyURL)
            throw error
        }
        return bodyURL
    }
}

final class NowayNoUploadRedirects: NSObject, URLSessionTaskDelegate {
    private let onBodyProgress: (@Sendable (Double) -> Void)?
    private let lastBucket = OSAllocatedUnfairLock(initialState: -1)

    init(onBodyProgress: (@Sendable (Double) -> Void)? = nil) {
        self.onBodyProgress = onBodyProgress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard let onBodyProgress, totalBytesExpectedToSend > 0, totalBytesSent >= 0 else { return }
        let fraction = Double(min(totalBytesSent, totalBytesExpectedToSend)) / Double(totalBytesExpectedToSend)
        // At most one main-actor notification per whole percent. This measures
        // request-body transmission only, not acceptance or server processing.
        let bucket = Int(fraction * 100)
        let advanced = lastBucket.withLock { last in
            guard bucket > last else { return false }
            last = bucket
            return true
        }
        if advanced { onBodyProgress(fraction) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension URLSession {
    static let noway: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 900
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()
}
#endif
