#if os(iOS)
import CryptoKit
import Foundation
import ParallaxKit

/// Disk-backed media downloads with optional byte-count and SHA-256 checks.
///
/// `URLSession.download` streams to a temporary file, so large depth movies
/// never sit in memory. Checksums are also computed incrementally.
struct NowayMediaDownloader: Sendable {
    let session: URLSession

    let identity: NowayRequestIdentity

    init(session: URLSession = .noway, identity: NowayRequestIdentity = .current) {
        self.identity = identity
        self.session = session
    }

    func download(
        from url: URL,
        to destination: URL,
        trustedBase: URL? = nil,
        expectedByteCount: Int? = nil,
        expectedSHA256: String? = nil,
        privateSession: String? = nil
    ) async throws {
        try await identity.requireCurrentBinding()
        var request = URLRequest(url: url)
        if let privateSession {
            guard let trustedBase, NowayUploadOrigin.accepts(method: "GET", endpoint: url, base: trustedBase),
                  url.path.hasPrefix("/results/") else { throw NowayAPIError.invalidResponse }
            request.setValue("Bearer " + privateSession, forHTTPHeaderField: "Authorization")
        } else if let trustedBase {
            request = try await NowayAPIClient.scoped(request, base: trustedBase, identity: identity)
        }
        let (temporary, response) = try await session.download(for: request, delegate:
            request.value(forHTTPHeaderField: "Authorization") == nil ? nil : NowayNoUploadRedirects())
        defer { try? FileManager.default.removeItem(at: temporary) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NowayAPIError.http(status: http.statusCode, message: nil)
        }

        let size = (try? temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if let expectedByteCount, size != expectedByteCount {
            throw NowayAPIError.byteCountMismatch(
                file: destination.lastPathComponent,
                expected: expectedByteCount,
                actual: size
            )
        }
        guard size > 0 else {
            throw NowayAPIError.emptyFile(destination.lastPathComponent)
        }
        if let expectedSHA256 {
            let actual = try Self.sha256(of: temporary)
            guard actual.caseInsensitiveCompare(expectedSHA256) == .orderedSame else {
                throw NowayAPIError.checksumMismatch(destination.lastPathComponent)
            }
        }

        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    /// Incremental SHA-256 so a multi-hundred-megabyte movie is never loaded whole.
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
#endif
