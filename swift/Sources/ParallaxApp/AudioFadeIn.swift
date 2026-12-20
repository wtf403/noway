#if os(iOS)
import AVFoundation

/// Whether the launch splash still covers the feed. Playback under the splash
/// is already running, so the fade waits for the splash to leave before it
/// begins counting its silent beat.
@MainActor
final class NowaySplashGate {
    static let shared = NowaySplashGate()
    var isShowing = false
}

/// Eases a player's own volume in when playback starts: a short silent beat,
/// then a gradual rise to the full level. The app's level tops out at 1, so
/// the user's device volume stays in charge of how loud that is.
@MainActor
final class AudioFadeIn {
    static let delay: TimeInterval = 2
    static let duration: TimeInterval = 2
    private static let steps = 40
    /// The fade runs once per app launch, for the first video that starts
    /// playing. Every later video begins at full level.
    private static var hasFadedThisLaunch = false

    private var task: Task<Void, Never>?

    /// Restarts the ramp for `players`, beginning from silence.
    func start(on players: [AVPlayer]) {
        cancel()
        guard !players.isEmpty else { return }
        guard !Self.hasFadedThisLaunch else {
            players.forEach { $0.volume = 1 }
            return
        }
        Self.hasFadedThisLaunch = true
        players.forEach { $0.volume = 0 }
        task = Task {
            while NowaySplashGate.shared.isShowing {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled else { return }
            }
            try? await Task.sleep(nanoseconds: UInt64(Self.delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            for step in 1...Self.steps {
                try? await Task.sleep(
                    nanoseconds: UInt64(Self.duration / Double(Self.steps) * 1_000_000_000)
                )
                guard !Task.isCancelled else { return }
                let level = Float(step) / Float(Self.steps)
                players.forEach { $0.volume = level }
            }
            players.forEach { $0.volume = 1 }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}
#endif
