#if os(iOS)
import AVFoundation
import Foundation
import Observation

/// A public tutorial asset has its own lifetime and never enters a private library.
@MainActor @Observable
final class NowayOnboardingSceneCache {
    enum State: Equatable {
        case idle
        case downloading
        case ready
        case failed(String)
    }

    static let shared = NowayOnboardingSceneCache()
    private(set) var state: State = .idle
    private(set) var videoURL: URL?
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private let root: URL
    @ObservationIgnored private let session: URLSession

    // St. Peter's Seminary 360° flight by Weathered and Wild:
    // https://deovr.com/ikuce5. The authorized 8K source is bundled so the
    // onboarding remains available offline and does not depend on signed CDN URLs.
    private static let resourceName = "deovr-ikuce5-first-60s"
    private static let expectedSHA256 = "3c7c878faef1cfba6154ce3437dea0c4dbfe84e842e7d48af387c43ae10189ee"
    private static let expectedSize = 286_362_719

    init(root: URL? = nil, session: URLSession? = nil) {
        self.root = root ?? URL.applicationSupportDirectory
            .appendingPathComponent("Noway/Onboarding/panorama-deovr-ikuce5-v1", isDirectory: true)
        // No cookie jar, account credential, or shared authenticated session.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 240
        self.session = session ?? URLSession(configuration: configuration)
    }

    /// Concurrent callers join one download. The owner explicitly cancels it when
    /// the tutorial is skipped; a disappearing intro view does not restart it.
    func prepare() async {
        if state == .ready { return }
        if let preparation { await preparation.value; return }
        let token = UUID()
        generation = token
        state = .downloading
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.loadOrDownload()
                try Task.checkCancellation()
                guard self.generation == token else { return }
                self.videoURL = result
                self.state = .ready
            } catch {
                guard self.generation == token else { return }
                self.videoURL = nil
                self.state = Task.isCancelled || error is CancellationError
                    ? .idle : .failed(error.localizedDescription)
            }
            if self.generation == token { self.preparation = nil }
        }
        preparation = task
        await task.value
    }

    func cancel() {
        generation = UUID()
        preparation?.cancel()
        preparation = nil
        if state != .ready { state = .idle }
    }

    func retry() async {
        cancel()
        videoURL = nil
        state = .idle
        await prepare()
    }

    private func loadOrDownload() async throws -> URL {
        let movieURL = root.appendingPathComponent("panorama.mp4")
        // Earlier revisions used a different panorama under the same file name.
        // A digest mismatch discards that cache rather than showing the wrong scene.
        if FileManager.default.fileExists(atPath: movieURL.path) {
            do { try await validate(movieURL); return movieURL }
            catch is CancellationError { throw CancellationError() }
            catch { try FileManager.default.removeItem(at: root) }
        }
        let staging = root.deletingLastPathComponent()
            .appendingPathComponent("staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let stagedMovie = staging.appendingPathComponent("panorama.mp4")
        try Task.checkCancellation()
        guard let bundled = Bundle.main.url(forResource: Self.resourceName, withExtension: "mp4",
                                           subdirectory: "Onboarding") else {
            throw NowayAPIError.invalidData("The onboarding video is missing.")
        }
        try FileManager.default.copyItem(at: bundled, to: stagedMovie)
        try await validate(stagedMovie)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: staging, to: root)
        var resource = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? resource.setResourceValues(values)
        return movieURL
    }

    private func validate(_ url: URL) async throws {
        try Task.checkCancellation()
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, info.fileSize == Self.expectedSize,
              try NowayMediaDownloader.sha256(of: url) == Self.expectedSHA256 else {
            throw NowayAPIError.invalidData("The tutorial video is incomplete or has changed.")
        }
        let movie = AVURLAsset(url: url)
        guard try await movie.load(.isPlayable),
              let track = try await movie.loadTracks(withMediaType: .video).first else {
            throw NowayAPIError.invalidData("The tutorial video cannot be played.")
        }
        let size = try await track.load(.naturalSize)
        let duration = try await movie.load(.duration).seconds
        guard size.width > 0, size.height > 0,
              abs(abs(size.width / size.height) - 2) < 0.05,
              duration.isFinite, duration > 0 else {
            throw NowayAPIError.invalidData("The tutorial needs an equirectangular 360° video.")
        }
    }
}
#endif
