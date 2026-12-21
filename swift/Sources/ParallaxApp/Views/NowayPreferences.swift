#if os(iOS)
import SwiftUI
import UIKit

@MainActor
@Observable
final class NowaySampleArchive {
    static let shared = NowaySampleArchive()
    private let storageKey = "noway.archivedSamples"
    private(set) var entries: [String: Date]

    private init() {
        entries = UserDefaults.standard.data(forKey: storageKey)
            .flatMap { try? JSONDecoder().decode([String: Date].self, from: $0) } ?? [:]
    }

    func archive(_ key: String) {
        entries[key] = entries[key] ?? .now
        persist()
    }

    func restore(_ key: String) {
        entries[key] = nil
        persist()
    }

    private func persist() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }
}

/// Stored preferences shared by the Noway settings screen.
enum NowayPreferences {
    enum Key {
        static let haptics = "noway.hapticsEnabled"
        static let muteByDefault = "noway.muteByDefault"
        static let appearance = "noway.appearance"
        // The old developer switch defaulted to true. Do not treat that value
        // as consent to open the front camera on a new feed session.
        static let headTracking = "noway.feedHeadTrackingDefault"
        static let parallaxStrength = "noway.parallaxStrength"
        static let apiBaseURL = NowayAPIConfiguration.userDefaultsKey
        static let language = NowayLanguage.preferenceKey
        static let clientID = "noway.clientID"
        static let memoryNudges = "noway.memoryNudgesEnabled"
        /// Developer setting: show the bundled sample clips in the gallery.
        static let loadMockVideos = "noway.loadMockVideos"
        /// Developer setting: ask for the explicit mock MP4 passthrough
        /// pipeline instead of the service's default capture format.
        static let mockMP4Capture = "noway.mockMP4Capture"
    }

    /// Range the parallax strength slider and playback both honour.
    static let parallaxStrengthRange: ClosedRange<Double> = 0...1.5

    enum Appearance: String, CaseIterable, Identifiable {
        case system
        case light
        case dark

        var id: String { rawValue }

        /// Segmented control order: Light, System, Dark.
        static let displayOrder: [Appearance] = [.light, .system, .dark]

        var title: String {
            switch self {
            case .system: NowayStrings.localized("System")
            case .light: NowayStrings.localized("Light")
            case .dark: NowayStrings.localized("Dark")
            }
        }

    }

    static var defaultBaseURL: URL {
        NowayAPIConfiguration.defaultBaseURL
    }

    static var baseURL: URL {
        NowayAPIConfiguration.baseURL
    }

    static func normalizedURL(_ raw: String) -> URL? {
        NowayAPIConfiguration.normalized(raw)
    }

    @discardableResult
    static func saveBaseURL(_ raw: String) -> Bool {
        guard let url = normalizedURL(raw) else { return false }
        NowayAPIConfiguration.setBaseURL(url)
        return true
    }

    static func resetBaseURL() {
        NowayAPIConfiguration.setBaseURL(nil)
    }

    static var appearance: Appearance {
        Appearance(rawValue: UserDefaults.standard.string(forKey: Key.appearance) ?? "") ?? .system
    }

    /// Whether AR playback may use the front camera for head tracking.
    static var headTrackingEnabled: Bool {
        UserDefaults.standard.bool(forKey: Key.headTracking)
    }

    /// Parallax amount for playback, clamped to `parallaxStrengthRange`.
    static var parallaxStrength: Double {
        let stored = UserDefaults.standard.object(forKey: Key.parallaxStrength) as? Double ?? 1
        return min(max(stored, parallaxStrengthRange.lowerBound), parallaxStrengthRange.upperBound)
    }

    /// A stable per-install id. It is the upload `client_id` and, by
    /// default, the feed `owner`, so the app can tell its own scenes from
    /// everyone else's without an account.
    static var clientID: String {
        if let stored = UserDefaults.standard.string(forKey: Key.clientID), !stored.isEmpty {
            return stored
        }
        let generated = UUID().uuidString
        UserDefaults.standard.set(generated, forKey: Key.clientID)
        return generated
    }

    /// Developer switch for the explicit mock MP4 capture. The server still
    /// decides whether it accepts `mp4-v1`: the app only asks for it.
    static var mockMP4Capture: Bool {
        UserDefaults.standard.bool(forKey: Key.mockMP4Capture)
    }

    @MainActor
    static func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
}

/// One-shot health probe for the local processing service.
@MainActor
@Observable
final class NowayServiceHealthProbe {
    enum State: Equatable {
        case idle
        case checking
        case online(mode: String)
        case offline(message: String)
    }

    private(set) var state: State = .idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    func check(baseURL: URL) async {
        task?.cancel()
        generation += 1
        let current = generation
        state = .checking
        var request = URLRequest(url: baseURL.appendingPathComponent("health"))
        request.timeoutInterval = 5
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let work = Task {
            await run(request: request, generation: current)
        }
        task = work
        await work.value
    }

    func reset() {
        task?.cancel()
        task = nil
        generation += 1
        state = .idle
    }

    private func run(request: URLRequest, generation current: Int) async {
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            try Task.checkCancellation()
            guard current == generation else { return }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw ProbeError.badResponse
            }
            let health = try JSONDecoder().decode(Health.self, from: data)
            guard health.status == "ok" else {
                throw ProbeError.unhealthy(health.status)
            }
            state = .online(mode: health.mode ?? "unknown")
        } catch is CancellationError {
            return
        } catch {
            guard current == generation else { return }
            state = .offline(message: error.localizedDescription)
        }
    }

    private struct Health: Decodable {
        let status: String
        let mode: String?
    }

    private enum ProbeError: LocalizedError {
        case badResponse
        case unhealthy(String)

        var errorDescription: String? {
            switch self {
            case .badResponse: "The service returned an unexpected response."
            case .unhealthy(let status): "The service reported \(status)."
            }
        }
    }
}
#endif
