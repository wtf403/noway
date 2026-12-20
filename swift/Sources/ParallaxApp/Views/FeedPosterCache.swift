#if os(iOS)
import AVFoundation
import UIKit

/// First-frame posters for feed pages, keyed by the underlying source video so
/// the feed's twenty passes over the same clips share one image. Posters are
/// generated ahead of the scroll position and kept in an `NSCache`, so a page
/// that scrolls in draws its image immediately instead of the black player
/// surface while the player starts and decodes its first frame.
@MainActor
final class FeedPosterCache: ObservableObject {
    private let cache = NSCache<NSString, UIImage>()
    private var tasks: [String: Task<Void, Never>] = [:]
    private var failed = Set<String>()
    private let depthSources: [String: URL]

    init() {
        cache.countLimit = 48
        cache.totalCostLimit = 48 * 1024 * 1024
        depthSources = DepthVideoAsset.load().reduce(into: [:]) { $0[$1.id] = $1.sourceURL }
    }

    func poster(for clip: FeedClip) -> UIImage? {
        cache.object(forKey: key(for: clip) as NSString)
    }

    /// Starts generating posters for pages near the scroll position. Repeated
    /// calls for the same clip are ignored.
    func prefetch(_ clips: [FeedClip]) {
        for clip in clips { ensure(clip) }
    }

    private func ensure(_ clip: FeedClip) {
        let key = key(for: clip)
        guard cache.object(forKey: key as NSString) == nil,
              tasks[key] == nil, !failed.contains(key) else { return }
        let depthSources = self.depthSources
        tasks[key] = Task { [weak self] in
            let image = await Self.firstFrame(for: clip, depthSources: depthSources)
            guard let self else { return }
            self.tasks[key] = nil
            guard let image else {
                self.failed.insert(key)
                return
            }
            self.cache.setObject(
                image, forKey: key as NSString,
                cost: Int(image.size.width * image.size.height * image.scale * image.scale * 4)
            )
            self.objectWillChange.send()
        }
    }

    private func key(for clip: FeedClip) -> String {
        if let depth = depthSources[String(clip.number)] { return depth.path }
        if let directory = clip.spatialDirectory { return directory.path }
        return clip.video.path
    }

    private static func firstFrame(for clip: FeedClip, depthSources: [String: URL]) async -> UIImage? {
        if let directory = clip.spatialDirectory, depthSources[String(clip.number)] == nil {
            let poster = directory.appendingPathComponent("poster.png")
            if let image = UIImage(contentsOfFile: poster.path) { return image }
        }
        let video = depthSources[String(clip.number)] ?? clip.video
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 540, height: 1170)
        guard let frame = try? await generator.image(at: .zero), !Task.isCancelled else { return nil }
        return UIImage(cgImage: frame.image)
    }
}
#endif
