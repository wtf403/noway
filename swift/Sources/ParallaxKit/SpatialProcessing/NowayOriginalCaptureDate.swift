import Foundation
import Darwin

/// Provenance for an original recorded by our own camera. Travels with its
/// file (including saved drafts), not with a filename or an upload attempt.
public enum NowayOriginalCaptureDate {
    private static let attribute = "video.noway.original-captured-at"

    public static func timestamp(at instant: Date, in zone: TimeZone) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        iso.timeZone = zone
        return iso.string(from: instant)
    }

    /// A missing/unwritable attribute means unknown, never the upload date.
    @discardableResult
    public static func mark(_ file: URL, timestamp: String) -> Bool {
        guard isValid(timestamp) else { return false }
        return file.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return timestamp.utf8CString.withUnsafeBufferPointer { bytes in
                setxattr(path, attribute, bytes.baseAddress, bytes.count - 1, 0, XATTR_NOFOLLOW) == 0
            }
        }
    }

    public static func read(_ file: URL) -> String? {
        file.withUnsafeFileSystemRepresentation { path in
            guard let path else { return nil }
            var buffer = [UInt8](repeating: 0, count: 40)
            let count = buffer.withUnsafeMutableBytes {
                getxattr(path, attribute, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            }
            guard count > 0, count <= buffer.count,
                  let value = String(bytes: buffer.prefix(count), encoding: .utf8),
                  isValid(value) else { return nil }
            return value
        }
    }

    private static func isValid(_ value: String) -> Bool {
        // Accept only the exact, bounded format emitted at camera start.
        guard value.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}(Z|[+-]\d{2}:\d{2})$"#,
                          options: .regularExpression) != nil else { return false }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: value) != nil
    }
}
