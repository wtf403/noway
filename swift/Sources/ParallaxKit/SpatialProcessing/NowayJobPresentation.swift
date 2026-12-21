import Foundation
import CryptoKit
import AVFoundation
import CoreGraphics

/// User-facing state. The old server's overall progress includes bookkeeping;
/// it is not evidence that the worker has completed that fraction of inference.
public struct NowayJobPresentation: Equatable, Sendable {
    public let label: String
    public let fraction: Double?
    public let isWaiting: Bool

    public init(status: String, phase: String?, processingProgress: Double?) {
        var fraction: Double?
        var waiting = false
        let label: String
        switch status {
        case "ready": label = "Ready"
        case "cancelled": label = "Cancelled"
        case "failed": label = "Preparation failed"
        case "downloadFailed": label = "Download interrupted"
        case "connectionLost": label = "Connection interrupted"
        case "downloading": label = "Downloading your clip"; waiting = true
        case "queued", "processing":
            waiting = true
            switch phase {
            case "allocating": label = "Starting a Colab worker"
            case "processing":
                label = "Creating parallax"
                if let p = processingProgress, p.isFinite, (0...1).contains(p) { fraction = p; waiting = false }
            case "transferring": label = "Transferring the result"
            case "queued": label = "Waiting in queue"
            default: label = status == "queued" ? "Waiting in queue" : "Preparing clip"
            }
        default: label = "Status unavailable"
        }
        self.label = label; self.fraction = fraction; self.isWaiting = waiting
    }
}

/// SSE snapshot frames; handles CRLF, comments, split packets and multi-line data.
/// Ignore unknown event types. Cap event and line sizes even before a delimiter.
public struct NowayJobEventDecoder {
    public enum Failure: Error { case oversized }
    private var line: [UInt8] = [], data: [UInt8] = []
    private var event = ""
    public init() {}

    public mutating func push(_ byte: UInt8) throws -> Data? {
        guard byte == 10 else {
            guard line.count < 131_072 else { throw Failure.oversized }
            line.append(byte); return nil
        }
        if line.last == 13 { line.removeLast() }
        defer { line.removeAll(keepingCapacity: true) }
        if line.isEmpty {
            defer { event = ""; data.removeAll(keepingCapacity: true) }
            return event == "job" && !data.isEmpty ? Data(data.dropLast()) : nil
        }
        guard let colon = line.firstIndex(of: 58) else { return nil }
        var start = colon + 1
        if start < line.count, line[start] == 32 { start += 1 }
        let value = line[start...]
        switch String(decoding: line[..<colon], as: UTF8.self) {
        case "event": event = String(decoding: value, as: UTF8.self)
        case "data":
            guard data.count + value.count < 131_072 else { throw Failure.oversized }
            data.append(contentsOf: value); data.append(10)
        default: break
        }
        return nil
    }
}

/// Prefer an early decodable frame over a black lead-in. Allow AVFoundation to
/// select the nearest keyframe; fall back to zero for a very short capture.
public enum NowayCapturePoster {
    public static func frame(from url: URL) async -> CGImage? {
        guard url.isFileURL, !Task.isCancelled else { return nil }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 320)
        for time in [CMTime(value: 1, timescale: 4), .zero] {
            guard !Task.isCancelled else { return nil }
            if let image = try? await generator.image(at: time) { return image.image }
        }
        return nil
    }
}

/// The configured backend AND actual route must be first-party. Never attach a
/// session to a third-party manifest URL, arbitrary path or redirect.
public enum NowayUploadOrigin {
    public static func acceptsSession(for url: URL) -> Bool {
        guard url.path == "/v1/jobs", url.query == nil else { return false }
        return accepts(method: "POST", endpoint: url, base: URL(string: "https://noway.video")!)
    }
    public static func accepts(method: String, endpoint url: URL, base: URL) -> Bool {
        func trusted(_ url: URL) -> URLComponents? {
            guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  c.scheme == "https", c.host?.lowercased() == "noway.video",
                  c.port == nil || c.port == 443, c.user == nil, c.password == nil, c.fragment == nil else { return nil }
            return c
        }
        guard let base = trusted(base), ["","/"].contains(base.percentEncodedPath), base.query == nil,
              let c = trusted(url) else { return false }
        let path = c.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard path.first == "", path.dropFirst().allSatisfy({ part in
            !part.isEmpty && part != "." && part != ".." && part.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45,46,95].contains($0)
            }
        }) else { return false }
        let p = Array(path.dropFirst())
        let queryOK = c.query == nil
        switch (method, p.count) {
        case ("GET", 2): return p == ["v1","jobs"] && (c.queryItems ?? []).allSatisfy { ["owner","status"].contains($0.name) }
        case ("GET", 3):
            if p == ["v1","me","scenes"] { return (c.queryItems ?? []).allSatisfy { $0.name == "owner" } }
            if p == ["v1","me","trash"] { return (c.queryItems ?? []).map(\.name) == ["owner"] }
            return queryOK && (p.starts(with: ["v1","jobs"]) || p.starts(with: ["v1","scenes"]) || p[0] == "results")
        case ("HEAD", 3): return queryOK && p[0] == "results"
        case ("GET", 4): return queryOK && p.starts(with: ["v1","jobs"]) && p[3] == "events"
        case ("POST", 2): return queryOK && (p == ["v1","jobs"] || p == ["v1","shares"])
        case ("POST", 4):
            guard p.starts(with: ["v1","jobs"]) else { return false }
            if p[3] == "cancel" { return queryOK }
            // Restoring one clip: POST /v1/jobs/<id>/restore?owner=<install id>.
            return p[3] == "restore" && (c.queryItems ?? []).map(\.name) == ["owner"]
        // Archiving one clip: DELETE /v1/jobs/<id>?owner=<install id>.
        case ("DELETE", 3): return p.starts(with: ["v1","jobs"])
            ? (c.queryItems ?? []).map(\.name) == ["owner"]
            : queryOK && p.starts(with: ["v1","shares"])
        default: return false
        }
    }
}

public enum NowayCaptureAttempt {
    /// UUID-shaped, stable across process restarts without storing secrets
    /// or relying on an iOS container path that can change after an update.
    public static func id(videoURL: URL, endpoint: URL, owner: String, accountScope: String,
                          retryOf: String?) throws -> String {
        var hash = SHA256()
        for field in [endpoint.absoluteString, owner, accountScope, videoURL.lastPathComponent, retryOf ?? "original"] {
            hash.update(data: Data(field.utf8)); hash.update(data: Data([0]))
        }
        let input = try FileHandle(forReadingFrom: videoURL)
        defer { try? input.close() }
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        var x = Array(hash.finalize().prefix(16))
        x[6] = (x[6] & 15) | 0x80; x[8] = (x[8] & 63) | 0x80
        return UUID(uuid: (x[0],x[1],x[2],x[3],x[4],x[5],x[6],x[7],x[8],x[9],x[10],x[11],x[12],x[13],x[14],x[15])).uuidString
    }
}
