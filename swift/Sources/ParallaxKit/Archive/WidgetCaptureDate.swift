import Foundation

/// A server-confirmed recording time, including its original calendar day.
/// WidgetKit's timeline date is exclusively a scheduling input.
public struct WidgetCaptureDate: Sendable, Equatable {
    public let instant: Date
    public let zone: TimeZone

    public func label(locale: Locale = .autoupdatingCurrent) -> String {
        var style = Date.FormatStyle.dateTime.month(.wide).day().year()
        style.locale = locale
        style.timeZone = zone
        return instant.formatted(style)
    }

    public static func sceneID(for cover: String) -> String? {
        // The sources for these two bundled covers are identical to the
        // corresponding public catalog media. Covers 3 and 5 have no match.
        switch cover {
        case "1": "sample-depth-video-v1-1"
        case "2": "sample-depth-video-v1-2"
        default: nil
        }
    }

    public static func read(_ data: Data, forCover cover: String) -> Self? {
        struct Scene: Decodable {
            let id: String
            let original_captured_at: String?
        }
        guard let expected = sceneID(for: cover),
              let scene = try? JSONDecoder().decode(Scene.self, from: data),
              scene.id == expected,
              let raw = scene.original_captured_at,
              let zone = sourceZone(raw),
              let instant = (try? Date(raw, strategy: .iso8601))
                    ?? (try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        else { return nil }
        // Legacy captured_at can be the generated demo date or the time a job
        // completed. Do not substitute it when the original date is unknown.
        return Self(instant: instant, zone: zone)
    }

    private static func sourceZone(_ timestamp: String) -> TimeZone? {
        if timestamp.hasSuffix("Z") { return .gmt }
        let offset = timestamp.suffix(6)
        guard offset.count == 6, offset.first == "+" || offset.first == "-",
              offset.dropFirst(3).first == ":",
              let hours = Int(offset.dropFirst().prefix(2)),
              let minutes = Int(offset.suffix(2)), (0...59).contains(minutes)
        else { return nil }
        let sign = offset.first == "-" ? -1 : 1
        return TimeZone(secondsFromGMT: sign * (hours * 3600 + minutes * 60))
    }
}
