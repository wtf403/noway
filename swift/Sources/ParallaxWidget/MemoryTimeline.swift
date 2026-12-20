import Foundation
import ParallaxKit
import WidgetKit

struct MemoryEntry: TimelineEntry, Sendable {
    /// WidgetKit schedule, never the date shown to the user.
    let date: Date
    let sample: MemorySample
    let capturedAt: WidgetCaptureDate?
}

struct MemoryTimelineProvider: TimelineProvider {
    static let rotationInterval: TimeInterval = 10
    static let entriesPerTimeline = 720

    func placeholder(in context: Context) -> MemoryEntry {
        entry(for: Date(), captures: [:])
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (MemoryEntry) -> Void) {
        let now = Date()
        if context.isPreview {
            completion(entry(for: now, captures: [:]))
            return
        }
        Task {
            let sample = MemorySample.rotating(at: now)
            let covers = sample.bundledCoverURL == nil ? [] : [sample.imageName]
            let captures = await Self.captureDates(for: covers)
            completion(entry(for: now, captures: captures))
        }
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<MemoryEntry>) -> Void) {
        let covers = MemorySample.all.filter { $0.bundledCoverURL != nil }.map(\.imageName)
        guard !covers.isEmpty else {
            completion(Timeline(entries: [entry(for: .now, captures: [:])], policy: .never))
            return
        }
        Task {
            // Resolve each eligible public clip once for the whole timeline,
            // not once per ten-second rotation. No account tokens or private clips.
            let captures = await Self.captureDates(for: covers)
            let now = Date()
            let entries = (0..<Self.entriesPerTimeline).map { step in
                entry(for: now.addingTimeInterval(Double(step) * Self.rotationInterval), captures: captures)
            }
            completion(Timeline(entries: entries, policy: .atEnd))
        }
    }

    private func entry(for date: Date, captures: [String: WidgetCaptureDate]) -> MemoryEntry {
        let sample = MemorySample.rotating(at: date)
        return MemoryEntry(date: date, sample: sample, capturedAt: captures[sample.imageName])
    }

    private static func captureDates(for covers: [String]) async -> [String: WidgetCaptureDate] {
        await withTaskGroup(of: (String, WidgetCaptureDate?).self) { group in
            for cover in Set(covers) {
                guard let id = WidgetCaptureDate.sceneID(for: cover),
                      let url = URL(string: "https://noway.video/v1/scenes/\(id)") else { continue }
                group.addTask {
                    var request = URLRequest(url: url, timeoutInterval: 4)
                    request.setValue("2", forHTTPHeaderField: "X-Noway-Contract-Version")
                    request.setValue("application/json", forHTTPHeaderField: "Accept")
                    guard let (body, response) = try? await session.data(for: request),
                          let http = response as? HTTPURLResponse, http.statusCode == 200,
                          http.url == url
                    else { return (cover, nil) }
                    return (cover, WidgetCaptureDate.read(body, forCover: cover))
                }
            }
            var dates: [String: WidgetCaptureDate] = [:]
            for await (cover, date) in group {
                dates[cover] = date
            }
            return dates
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 5
        return URLSession(configuration: config)
    }()
}
