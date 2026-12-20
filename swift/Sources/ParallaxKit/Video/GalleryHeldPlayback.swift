import AVFoundation

/// Only the visible context-menu preview owns audible playback. Menu hosts can
/// temporarily overlap during dismissal; a late update from an outgoing host
/// must not steal ownership back.
@MainActor
public final class GalleryHeldPlayback {
    public let player = AVQueuePlayer()
    private static weak var audible: GalleryHeldPlayback?
    private var looper: AVPlayerLooper?
    private var requestedURL: URL?

    public init() {
        player.isMuted = true
    }

    public func present(_ url: URL) {
        guard requestedURL != url else { return }
        Self.audible?.stopTransport()
        requestedURL = url
        Self.audible = self
        player.actionAtItemEnd = .advance
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        // This is an explicit hold, not automatic feed audio. Don't wait on
        // splash sounds or fade through silence for the first seconds.
        player.volume = 1
        player.isMuted = false
        player.play()
    }

    public func dismiss() {
        guard requestedURL != nil else { return }
        requestedURL = nil
        if Self.audible === self {
            stopTransport()
            Self.audible = nil
        }
    }

    private func stopTransport() {
        player.isMuted = true
        player.pause()
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
    }
}
