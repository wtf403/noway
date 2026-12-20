#if os(iOS)
import SwiftUI
import UIKit
import AVFoundation
import MapKit
import ParallaxKit

struct FeedClip: Identifiable, Equatable {
    /// Unique per page. The same source clip can appear on many pages.
    let id: String
    let number: Int
    let video: URL
    let spatialDirectory: URL?

    static func bundled() -> [Self] {
        guard let root = Bundle.main.resourceURL else { return [] }
        var clips: [Self] = []
        var seen = Set<URL>()
        for number in 1...5 {
            let name = String(number)
            let directory = root.appendingPathComponent("SplatVideos/" + name)
            let spatial = FileManager.default.fileExists(atPath: directory.appendingPathComponent("sequence.json").path)
            let video = spatial ? directory.appendingPathComponent("source.mp4") : root.appendingPathComponent("FeedVideos/" + name + ".mp4")
            guard FileManager.default.fileExists(atPath: video.path) else { continue }
            seen.insert(video.standardizedFileURL)
            clips.append(Self(id: name, number: number, video: video, spatialDirectory: spatial ? directory : nil))
        }

        // Every other MP4 in FeedVideos, including subfolders such as Travel.
        let feedRoot = root.appendingPathComponent("FeedVideos")
        if let enumerator = FileManager.default.enumerator(
            at: feedRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) {
            var videos: [URL] = []
            for case let url as URL in enumerator where url.pathExtension.lowercased() == "mp4" {
                videos.append(url)
            }
            videos.sort { relativePath(of: $0, in: feedRoot) < relativePath(of: $1, in: feedRoot) }
            var numbers = Set(clips.map(\.number))
            for video in videos where seen.insert(video.standardizedFileURL).inserted {
                let id = relativePath(of: video, in: feedRoot).dropSuffix(".mp4")
                var number = stableNumber(for: id)
                while numbers.contains(number) { number += 1 }
                numbers.insert(number)
                clips.append(Self(id: id, number: number, video: video, spatialDirectory: nil))
            }
        }
        return clips
    }

    private static func relativePath(of url: URL, in root: URL) -> String {
        let rootComponents = root.standardizedFileURL.pathComponents
        let components = url.standardizedFileURL.pathComponents
        guard components.starts(with: rootComponents) else { return url.lastPathComponent }
        return components.dropFirst(rootComponents.count).joined(separator: "/")
    }

    /// Stable clip number outside the 1...5 sample range, so saved places and
    /// depth-track lookups never collide with the bundled samples.
    private static func stableNumber(for id: String) -> Int {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in id.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return 900_000_000 + Int(hash % 100_000_000)
    }
}

private extension String {
    /// Removes a case-insensitive suffix, for example `.mp4`.
    func dropSuffix(_ suffix: String) -> String {
        guard lowercased().hasSuffix(suffix.lowercased()) else { return self }
        return String(dropLast(suffix.count))
    }
}

struct SplatFeedView: View {
    private static let feedClips: [FeedClip] = {
        let bundled = FeedClip.bundled()
        // Put the launch clip at the initial scroll offset. A selection pointing
        // into an unrealized lazy page can start audio without mounting its video.
        let start = bundled.firstIndex(where: { $0.number == 2 }) ?? bundled.startIndex
        let base = Array(bundled[start...] + bundled[..<start])
        return (0..<20).flatMap { pass in
            base.map {
                FeedClip(id: "\(pass)-\($0.id)", number: $0.number,
                         video: $0.video, spatialDirectory: $0.spatialDirectory)
            }
        }
    }()

    @State private var clips = SplatFeedView.feedClips
    @State private var selection: String? = SplatFeedView.feedClips.first?.id
    @State private var appliedDebugLaunchOptions = false
    @State private var autoScrollEnabled = false
    @State private var showsSettingsSheet = false
    @AppStorage("feed.places") private var placesData = Data()
    @State private var controlsVisible = false
    @State private var controlsHideTask: Task<Void, Never>?
    @StateObject private var player = SplatVideoPlayer()
    @StateObject private var posters = FeedPosterCache()
    @Environment(\.scenePhase) private var phase

    private var currentClip: FeedClip? {
        clips.first(where: { $0.id == selection })
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(clips) { clip in
                        FeedPage(clip: clip,
                                 isCurrent: selection == clip.id,
                                 player: player,
                                 poster: posters.poster(for: clip))
                        .containerRelativeFrame([.horizontal, .vertical])
                        .clipped()
                        .id(clip.id)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            // Tapping the video while the controls are up
                            // dismisses them immediately. Otherwise a tap
                            // pauses a playing video (or just reveals the
                            // controls on a paused one).
                            if controlsVisible {
                                hideControls()
                            } else if player.isPlaying {
                                player.toggle()
                                showControls()
                            } else {
                                showControls(autoHide: false)
                            }
                        }
                        .accessibilityLabel("Video \(clip.number) of \(clips.count)")
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $selection)
            .scrollIndicators(.hidden)
            .scrollDisabled(clips.count < 2 || player.cameraDebugEnabled)
            .ignoresSafeArea()

            VStack {
                Spacer()
                if let error = player.error {
                    Text(error).font(.callout).padding()
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
                } else if !player.ready {
                    ProgressView().padding(18).glassEffect(.regular, in: Circle())
                        .accessibilityLabel("Opening video")
                }
                Spacer()
            }
            if clips.isEmpty {
                ContentUnavailableView("No videos available", systemImage: "video.slash",
                                       description: Text("Add video 2 to the app bundle."))
            }
        }
        .overlay(alignment: .center) {
            if !player.cameraDebugEnabled {
                // Tapping the video toggles pause and reveals the controls.
                // Mute sits above the play/pause button so it stays reachable
                // both while paused and while playing unmuted.
                ZStack(alignment: .center) {
                    if controlsVisible {
                        Button {
                            player.toggle()
                            // Keep the controls for a second after a
                            // play/pause tap, then let them fade away.
                            showControls()
                        } label: {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 18, weight: .medium))
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .accessibilityLabel(player.isPlaying ? "Pause video" : "Play video")

                        Button {
                            player.toggleSound()
                            if !player.isPlaying { showControls(autoHide: false) }
                        } label: {
                            Image(systemName: player.isMuted ? "speaker.slash" : "speaker.wave.2")
                                .font(.system(size: 7, weight: .medium))
                                .frame(width: 18, height: 18)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .controlSize(.small)
                        .offset(y: -54)
                        .accessibilityLabel(player.isMuted ? "Unmute video" : "Mute video")
                    }
                }
            }
        }
        .overlay(alignment: .bottomLeading) {
            if !player.cameraDebugEnabled && player.isMuted {
                Button {
                    player.toggleSound()
                } label: {
                    Image(systemName: "speaker.slash")
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Unmute video")
                .padding(.leading, 20)
                .padding(.bottom, 20)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !player.cameraDebugEnabled {
                Button {
                    showsSettingsSheet = true
                } label: {
                    Image(systemName: "square.and.pencil").frame(width: 28, height: 28)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .accessibilityLabel("Edit memory")
                .padding(.trailing, 20)
                .padding(.bottom, 20)
            }
        }
        .overlay {
            if player.gazeDebugEnabled && !player.cameraDebugEnabled {
                CameraLookPoint(snapshot: player.debugSnapshot)
                    .ignoresSafeArea()
            }
        }
        .overlay {
            if player.cameraDebugEnabled {
                CameraDebugView(cameraImage: player.debugCameraImage, snapshot: player.debugSnapshot,
                                onRecentre: { player.centre() }, onClose: { player.cameraDebugEnabled = false })
                    .overlay {
 CameraDebugLasers(snapshot: player.debugSnapshot, mirrored: true)
                    }
                    .transition(.opacity)
            }
        }
        .task(id: selection) {
            guard let clip = clips.first(where: { $0.id == selection }) else { return }
            hideControls()
            await player.load(clip)
            if phase == .active { await player.start() }
        }
        .task {
            applyDebugLaunchOptionsIfNeeded()
            posters.prefetch(Array(clips.prefix(3)))
        }
        .onChange(of: selection) { _, id in
            guard let index = clips.firstIndex(where: { $0.id == id }) else { return }
            let lower = max(0, index - 3)
            let upper = min(clips.count - 1, index + 3)
            posters.prefetch(Array(clips[lower...upper]))
        }
        .task(id: autoScrollEnabled) {
            guard autoScrollEnabled else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard phase == .active, player.ready, player.isPlaying,
                      let media = player.mediaPlayer else { continue }
                let position = media.currentTime().seconds
                let duration = media.currentItem?.duration.seconds ?? 0
                guard duration.isFinite, duration > 0, position >= duration - 0.4 else { continue }
                if let index = clips.firstIndex(where: { $0.id == selection }),
                   index + 1 < clips.count {
                    selection = clips[index + 1].id
                }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
        .onChange(of: phase) { _, value in
            if value == .active { Task { await player.start() } } else { player.stop() }
        }
        .sheet(isPresented: $showsSettingsSheet) {
            FeedMemorySheet(clip: currentClip,
                            savedPlace: currentClip.flatMap { places[String($0.number)] },
                            onSave: { place in
                                guard let clip = currentClip else { return }
                                savePlace(place, for: clip)
                            },
                            autoScrollEnabled: $autoScrollEnabled,
                            onCameraDebug: {
                                showsSettingsSheet = false
                                player.cameraDebugEnabled = true
                            },
                            gazeDebugEnabled: Binding(get: { player.gazeDebugEnabled }, set: { player.gazeDebugEnabled = $0 }))
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(.thinMaterial)
                .preferredColorScheme(.dark)
        }
        .onDisappear { player.stop() }
    }

    private var places: [String: FeedPlace] {
        (try? JSONDecoder().decode([String: FeedPlace].self, from: placesData)) ?? [:]
    }

    private func savePlace(_ place: FeedPlace, for clip: FeedClip) {
        var updated = places
        updated[String(clip.number)] = place
        if let data = try? JSONEncoder().encode(updated) { placesData = data }
    }

    /// Reveals the playback controls. By default they hide again after a
    /// second, so a paused video does not keep them on screen; pass
    /// `autoHide: false` to keep them until the user dismisses them.
    private func showControls(autoHide: Bool = true) {
        controlsHideTask?.cancel()
        controlsHideTask = nil
        controlsVisible = true
        guard autoHide else { return }
        controlsHideTask = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            controlsVisible = false
        }
    }

    private func hideControls() {
        controlsHideTask?.cancel()
        controlsHideTask = nil
        controlsVisible = false
    }

    /// Launch arguments are a one-time test hook. Applying them from the paging
    /// task re-opened the camera overlay after every scroll, even after closing it.
    private func applyDebugLaunchOptionsIfNeeded() {
#if DEBUG
        guard !appliedDebugLaunchOptions else { return }
        appliedDebugLaunchOptions = true
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--camera-debug") {
            player.cameraDebugEnabled = true
        }
        if arguments.contains("--gaze-debug") {
            player.gazeDebugEnabled = true
        }
        captureDebugScreenshotForTesting()
#endif
    }

#if DEBUG
    private func captureDebugScreenshotForTesting() {
        guard ProcessInfo.processInfo.arguments.contains("--capture-camera-debug") else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak player] in
            guard let player, player.cameraDebugEnabled,
                  let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
                  let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first else { return }
            let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
            let image = renderer.image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            guard let data = image.pngData(),
                  let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
            try? data.write(to: directory.appendingPathComponent("camera-debug.png"), options: .atomic)

        }
    }
#endif
}

/// One feed page. The video surface only appears once its own clip is mounted;
/// until that clip has produced a frame the cached poster stays on top, so
/// paging never shows the black player surface.
private struct FeedPage: View {
    let clip: FeedClip
    let isCurrent: Bool
    @ObservedObject var player: SplatVideoPlayer
    let poster: UIImage?

    private var showsVideo: Bool { isCurrent && player.loadedClipID == clip.id }

    var body: some View {
        ZStack {
            Color.black
            if showsVideo {
                videoSurface
            }
            if !(showsVideo && player.ready), let poster {
                Image(uiImage: poster).resizable().scaledToFill()
            }
        }
    }

    @ViewBuilder private var videoSurface: some View {
        if player.usesDepthVideo {
            DepthVideoCanvas(model: player.depthPlayback)
        } else if clip.spatialDirectory != nil {
            SplatCanvas(player: player)
        } else {
            FeedMovieCanvas(player: player.mediaPlayer)
        }
    }
}

private final class MovieSurface: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private struct FeedMovieCanvas: UIViewRepresentable {
    let player: AVQueuePlayer?
    func makeUIView(context: Context) -> MovieSurface {
        let view = MovieSurface()
        view.isUserInteractionEnabled = false
        view.playerLayer.videoGravity = .resizeAspectFill
        view.playerLayer.player = player
        return view
    }
    func updateUIView(_ view: MovieSurface, context: Context) { view.playerLayer.player = player }
    static func dismantleUIView(_ view: MovieSurface, coordinator: ()) { view.playerLayer.player = nil }
}

/// A city picked on the map for one feed clip.
private struct FeedPlace: Codable, Equatable {
    var city: String
    var latitude: Double
    var longitude: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// Bottom sheet opened from the edit button: pick the story's city on a map.
private struct FeedMemorySheet: View {
    let clip: FeedClip?
    let savedPlace: FeedPlace?
    let onSave: (FeedPlace) -> Void
    @Binding var autoScrollEnabled: Bool
    let onCameraDebug: () -> Void
    @Binding var gazeDebugEnabled: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var position: MapCameraPosition = .automatic
    @State private var pin: CLLocationCoordinate2D?
    @State private var cityName: String?
    @State private var resolving = false
    @State private var lookupFailed = false

    private var canSave: Bool {
        pin != nil && cityName != nil && !resolving
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(clip.map { "Memory \($0.number)" } ?? "Memory")
                    .font(.headline)
                Spacer()
                Text(cityName ?? savedPlace?.city ?? "Tap the map")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            map

            HStack(spacing: 10) {
                Button("Save city") {
                    guard let pin, let cityName else { return }
                    onSave(FeedPlace(city: cityName, latitude: pin.latitude, longitude: pin.longitude))
                    dismiss()
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
                .disabled(!canSave)

                Spacer()

                debugButtons
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 28)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear(perform: prepare)
    }

    private var map: some View {
        MapReader { proxy in
            Map(position: $position) {
                if let pin {
                    Marker(cityName ?? "Selected", coordinate: pin)
                } else if let savedPlace {
                    Marker(savedPlace.city, coordinate: savedPlace.coordinate)
                }
            }
            .mapStyle(.standard(elevation: .flat))
            .frame(height: 300)
            .clipShape(RoundedRectangle(cornerRadius: 22))
            .onTapGesture { (point: CGPoint) in
                guard let coordinate = proxy.convert(point, from: .local) else { return }
                pin = coordinate
                Task { await resolveCity(at: coordinate) }
            }
            .overlay(alignment: .bottom) {
                Group {
                    if resolving {
                        ProgressView().padding(10).glassEffect(.regular, in: Circle())
                    } else if lookupFailed {
                        Text("Couldn't find a city here. Try another spot.")
                            .font(.caption).padding(10)
                            .glassEffect(.regular, in: Capsule())
                    }
                }
                .padding(.bottom, 10)
            }
        }
    }

    private var debugButtons: some View {
        HStack(spacing: 10) {
            Button(action: onCameraDebug) {
                Image(systemName: "camera.viewfinder").frame(width: 24, height: 24)
            }
            .accessibilityLabel("Camera debug")

            Button { gazeDebugEnabled.toggle() } label: {
                Image(systemName: "eye").frame(width: 24, height: 24)
            }
            .accessibilityLabel("Look point")

            Button { autoScrollEnabled.toggle() } label: {
                Image(systemName: "arrow.down.circle").frame(width: 24, height: 24)
            }
            .accessibilityLabel("Autoscroll")
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
    }

    private func prepare() {
        guard let savedPlace else { return }
        pin = savedPlace.coordinate
        cityName = savedPlace.city
        position = .region(MKCoordinateRegion(center: savedPlace.coordinate,
                                              span: MKCoordinateSpan(latitudeDelta: 0.12, longitudeDelta: 0.12)))
    }

    private func resolveCity(at coordinate: CLLocationCoordinate2D) async {
        resolving = true
        lookupFailed = false
        cityName = nil
        defer { resolving = false }
        do {
            let request = MKReverseGeocodingRequest(location: CLLocation(latitude: coordinate.latitude,
                                                                    longitude: coordinate.longitude))
            let mapItems = try await request?.mapItems
            if let representations = mapItems?.first?.addressRepresentations {
                cityName = representations.cityName ?? representations.cityWithContext ?? representations.regionName
            }
            lookupFailed = cityName == nil
        } catch {
            lookupFailed = true
        }
    }
}

#endif
