#if os(iOS)
import AVFoundation
import SwiftUI
import WidgetKit

@main
struct ParallaxApp: App {
    @AppStorage("noway.appearance") private var appearance = "system"
    @Environment(\.scenePhase) private var scenePhase
    @UIApplicationDelegateAdaptor(NowayNotificationDelegate.self) private var notificationDelegate

    /// Experimental video renderers are available through debug launch arguments.
    private var debugEntryPoint: String? {
        #if DEBUG && NOWAY_INTERNAL_PREVIEW
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--synthetic-window") { return "synthetic" }
        if arguments.contains("--spatial-player") { return "spatial" }
        if arguments.contains("--splat-feed") { return "splat" }
        if arguments.contains("--depth-video") { return "depth" }
        if arguments.contains("--archive") { return "archive" }
        if arguments.contains("--noway-preview") { return "noway" }
        return nil
        #else
        return nil
        #endif
    }

    var body: some Scene {
        WindowGroup {
            Group {
            switch debugEntryPoint {
            case "synthetic":
                SyntheticWindowView()
            case "spatial":
                SpatialVideoLibraryView()
            case "splat":
                SplatFeedView()
            case "depth":
                DepthVideoFeedView()
            case "archive":
                ArchiveGalleryView()
            case "noway":
                NowayGallery()
            default:
                NowayWelcome()
            }
            }
            .nowayLocalized()
            .preferredColorScheme(appearance == "light" ? .light : appearance == "dark" ? .dark : nil)
            .onOpenURL { url in
                NowayNavigationRequest.shared.handle(url)
            }
            .task { setPlaybackAudioSessionPhase(.active) }
            .task {
                if NowayOnboardingStore.shared.isActive {
                    await NowayOnboardingSceneCache.shared.prepare()
                }
            }
            .task(id: NowayAppleAccount.shared.privateResultBinding?.epoch) {
                await NowayRemotePush.shared.refresh()
            }
            .onChange(of: scenePhase) { _, phase in
                setPlaybackAudioSessionPhase(phase)
                NowayMemoryNudge.shared.handle(phase)
                guard phase == .active else { return }
                WidgetCenter.shared.reloadAllTimelines()
                Task {
                    await NowayMemoryNudge.shared.requestAuthorizationIfNeeded()
                    await NowayRemotePush.shared.refresh()
                }
            }
        }
    }
}

/// Video feeds should carry their own soundtrack even when the ring switch is
/// silent. The app never configured a session, so it stayed in the default
/// (ambient) category where the hardware switch mutes every player, which made
/// all videos play without sound. `.playback` also survives the microphone /
/// camera sessions the recorder and AR tracking start.
@MainActor
private func setPlaybackAudioSessionPhase(_ phase: ScenePhase) {
    let session = AVAudioSession.sharedInstance()
    do {
        switch phase {
        case .active:
            // `.mixWithOthers` keeps other audio (music) audible, while
            // `.moviePlayback` keeps the ring switch from muting the feed.
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        default:
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    } catch {
        print("Audio session setup failed: \(error)")
    }
}
#endif
