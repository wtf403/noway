#if os(iOS)
import SwiftUI
import MetalKit
import AVFoundation
import ARKit
import Observation
import ParallaxKit
import QuartzCore
import CoreMotion
import simd

/// Playback-side view of the stored preferences.
///
/// The Settings screen owns the keys and their defaults in `NowayPreferences`.
/// Values are read when a scene opens so a change applies to the next opened
/// scene, and the strength is re-clamped here so playback never trusts a stale
/// stored value.
enum ParallaxPreferences {
    /// Front-camera head tracking. Off falls back to gyro tilt where available.
    static func headTrackingEnabled() -> Bool {
        NowayPreferences.headTrackingEnabled
    }

    /// Viewpoint offset multiplier, 0...1.5. 0 disables the offset, 1 is the
    /// authored amount.
    static func parallaxStrength() -> Float {
        Float(min(max(NowayPreferences.parallaxStrength, 0), 1.5))
    }

    /// Whether playback starts muted. Defaults to unmuted when unset.
    static func muteByDefault() -> Bool {
        UserDefaults.standard.bool(forKey: NowayPreferences.Key.muteByDefault)
    }
}

/// One authored depth track and its untouched source movie.
struct DepthVideoAsset: Identifiable {
    let id: String
    let title: String
    let directory: URL
    let sourceURL: URL
    let manifest: DepthTrackManifest

    var width: Int { manifest.width }
    var height: Int { manifest.height }

    /// Media named by a manifest must be a plain file name inside this asset's
    /// directory. A downloaded manifest is untrusted input: an absolute path or
    /// `..` component would otherwise let it point at anything on the device.
    static func mediaURL(_ name: String, in directory: URL) -> URL? {
        guard !name.isEmpty, name != ".", name != "..",
              !name.hasPrefix("/"), !name.hasPrefix("~"),
              !name.contains("/"), !name.contains("\\"), !name.contains("\0")
        else { return nil }
        let url = directory.appendingPathComponent(name).standardizedFileURL
        let root = directory.standardizedFileURL.path
        guard url.path == root || url.path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else {
            return nil
        }
        return url
    }

    static func load() -> [DepthVideoAsset] {
        guard let root = Bundle.main.resourceURL?.appendingPathComponent("DepthTracks"),
              let directories = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil
              ) else { return [] }
        return directories.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { directory in
            let manifestURL = directory.appendingPathComponent("manifest.json")
            guard let manifest = try? DepthTrackManifest.load(from: manifestURL),
                  (try? manifest.validate()) != nil,
                  let depthURL = mediaURL(manifest.depth, in: directory),
                  FileManager.default.fileExists(atPath: depthURL.path)
            else { return nil }
            if manifest.hasBackgroundLayers {
                let layers = [manifest.foregroundAlpha, manifest.background,
                              manifest.backgroundDepth].compactMap { $0 }
                guard layers.count == 3, layers.allSatisfy({
                    guard let url = mediaURL($0, in: directory) else { return false }
                    return FileManager.default.fileExists(atPath: url.path)
                }) else { return nil }
            }

            let packaged = mediaURL(manifest.source, in: directory)
            let fallback = Bundle.main.resourceURL?.appendingPathComponent(
                "FeedVideos/\(directory.lastPathComponent).mp4"
            )
            let source: URL?
            if let packaged, FileManager.default.fileExists(atPath: packaged.path) {
                source = packaged
            } else if let fallback, FileManager.default.fileExists(atPath: fallback.path) {
                source = fallback
            } else {
                source = nil
            }
            guard let source else { return nil }

            return DepthVideoAsset(
                id: directory.lastPathComponent, title: manifest.title,
                directory: directory, sourceURL: source, manifest: manifest
            )
        }
    }
}

/// Frame-locked playback of an ordinary movie and its HEVC Main10 depth track.
///
/// AVFoundation decodes on its own queues. This model samples completed pixel
/// buffers at the display cadence, pairs them by presentation time, and hands the
/// pair to the Metal renderer. A colour frame is never shown against a depth frame
/// from a visibly different moment.
@MainActor
@Observable
final class DepthVideoPlaybackModel {
    var status = "Choose a depth video"
    var hasPresentedFrame = false
    var isPlaying = false
    var progress = 0.0
    var duration = 0.0
    var trackingText = "Camera off"
    var error: String?
    var isTracking = false

    @ObservationIgnored let renderer: ParallaxRenderer?
    @ObservationIgnored private let tracker = ARKitHeadTracker(mode: .faceTracking, usesEyeMidpoint: true)
    @ObservationIgnored private let motion = CMMotionManager()
    @ObservationIgnored private var eyePose: HeadPose?
    @ObservationIgnored private var adaptiveOrigin = GallerySpatialOrigin()
    @ObservationIgnored private var grip = SettledPhoneTilt()
    @ObservationIgnored private var motionAtEye: simd_quatf?
    @ObservationIgnored private var referenceDistance: Float = 0.4
    @ObservationIgnored private weak var view: MTKView?
    @ObservationIgnored private let fadeIn = AudioFadeIn()
    @ObservationIgnored private let displayLinkProxy = DisplayLinkProxy()
    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var streams: [DecodedVideo] = []
    @ObservationIgnored private var colourStream: DecodedVideo?
    @ObservationIgnored private var depthStream: DecodedVideo?
    @ObservationIgnored private var backgroundStream: DecodedVideo?
    @ObservationIgnored private var backgroundDepthStream: DecodedVideo?
    @ObservationIgnored private var alphaStream: DecodedVideo?
    @ObservationIgnored private var lastEnqueuedTime: TimeInterval?
    @ObservationIgnored private var lastStreamSync: CFTimeInterval = 0
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    /// Videos loop by default; set to false to stop at the end.
    var loops = true
    /// The user's mute preference. Kept here so it survives re-opening a video
    /// and applies to the colour stream even when it is created later.
    private(set) var isMuted = false
    /// True once the user changed the mute state; the default preference then
    /// never overrides their choice.
    @ObservationIgnored private var userSetMuted = false
    private(set) var headTrackingEnabled = false
    @ObservationIgnored private var trackingEpoch = 0
    @ObservationIgnored private var cameraRunning = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var active = false
    @ObservationIgnored private var ownsDisplayLink = false
    /// Remembers that playback was running when the app went to the background,
    /// so returning resumes it while an explicit user pause is respected. `nil`
    /// means no suspend has happened (first appearance keeps `start()` defaults).
    @ObservationIgnored private var resumeOnActivate: Bool?
    @ObservationIgnored private var frameInterval: TimeInterval = 1.0 / 30.0
    @ObservationIgnored private var maxOffset: Float = 0.02

    init() {
        let projection = OffAxisProjection(
            screen: ScreenMetrics.current().screen(for: .portrait),
            nearPlane: 0.01,
            farPlane: 10
        )
        do {
            let renderer = try ParallaxRenderer(projection: projection)
            renderer.renderPath = .rayMarch
            renderer.depthPixelFormat = .r16Unorm
            renderer.raymarchSteps = 40
            renderer.raymarchRefinements = 7
            renderer.parallaxClamp = 0.25
            self.renderer = renderer
        } catch {
            renderer = nil
            self.error = "Could not create the depth renderer: \(error.localizedDescription)"
        }
        displayLinkProxy.onTick = { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func open(_ asset: DepthVideoAsset, cameraAllowed: Bool? = nil) async {
        generation += 1
        let token = generation
        hasPresentedFrame = false
        renderer?.onNextFramePresented { [weak self] in
            Task { @MainActor in
                guard let self, self.generation == token else { return }
                self.hasPresentedFrame = true
            }
        }
        stopPlayers()
        if !userSetMuted { isMuted = ParallaxPreferences.muteByDefault() }
        error = nil
        status = "Opening \(asset.title)…"
        clearDecodedFrames()
        lastEnqueuedTime = nil
        progress = 0
        duration = asset.manifest.duration
        frameInterval = 1 / asset.manifest.fps
        maxOffset = asset.manifest.maxOffset
        referenceDistance = asset.manifest.referenceDistance
        setHeadTrackingEnabled(cameraAllowed ?? ParallaxPreferences.headTrackingEnabled())
        renderer?.videoRelief = SIMD3(asset.manifest.nearMeters, asset.manifest.farMeters, referenceDistance)

        do {
            guard let depthURL = DepthVideoAsset.mediaURL(asset.manifest.depth, in: asset.directory) else {
                throw PlaybackError.unsafeMediaPath
            }
            let colourAsset = AVURLAsset(url: asset.sourceURL)
            try await Self.validateVideo(
                colourAsset, width: asset.manifest.width, height: asset.manifest.height,
                duration: asset.manifest.duration
            )
            try await Self.validateVideo(
                AVURLAsset(url: depthURL), width: asset.manifest.width,
                height: asset.manifest.height, duration: asset.manifest.duration
            )

            var backgroundAsset: AVURLAsset?
            var backgroundDepthAsset: AVURLAsset?
            var alphaAsset: AVURLAsset?
            if asset.manifest.hasBackgroundLayers,
               let background = asset.manifest.background,
               let backgroundDepth = asset.manifest.backgroundDepth,
               let foregroundAlpha = asset.manifest.foregroundAlpha {
                guard let backgroundURL = DepthVideoAsset.mediaURL(background, in: asset.directory),
                      let backgroundDepthURL = DepthVideoAsset.mediaURL(backgroundDepth, in: asset.directory),
                      let alphaURL = DepthVideoAsset.mediaURL(foregroundAlpha, in: asset.directory) else {
                    throw PlaybackError.unsafeMediaPath
                }
                backgroundAsset = AVURLAsset(url: backgroundURL)
                backgroundDepthAsset = AVURLAsset(url: backgroundDepthURL)
                alphaAsset = AVURLAsset(url: alphaURL)
                for layer in [backgroundAsset, backgroundDepthAsset, alphaAsset] {
                    if let layer {
                        try await Self.validateVideo(
                            layer, width: asset.manifest.width, height: asset.manifest.height,
                            duration: asset.manifest.duration
                        )
                    }
                }
            }
            guard generation == token else { return }

            let colour = DecodedVideo(
                asset: colourAsset, pixelFormat: kCVPixelFormatType_32BGRA, muted: isMuted
            )
            let depth = DecodedVideo(
                asset: AVURLAsset(url: depthURL),
                pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, muted: true
            )
            var allStreams = [colour, depth]
            let background = backgroundAsset.map {
                DecodedVideo(asset: $0, pixelFormat: kCVPixelFormatType_32BGRA, muted: true)
            }
            let backgroundDepth = backgroundDepthAsset.map {
                DecodedVideo(
                    asset: $0,
                    pixelFormat: kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                    muted: true
                )
            }
            let alpha = alphaAsset.map {
                DecodedVideo(asset: $0, pixelFormat: kCVPixelFormatType_32BGRA, muted: true)
            }
            allStreams += [background, backgroundDepth, alpha].compactMap { $0 }
            guard allStreams.count == 2 || allStreams.count == 5 else {
                throw PlaybackError.missingLayerTrack
            }
            colourStream = colour
            depthStream = depth
            backgroundStream = background
            backgroundDepthStream = backgroundDepth
            alphaStream = alpha
            streams = allStreams
            renderer?.renderPath = .rayMarch
            renderer?.parallaxScale = ParallaxPreferences.parallaxStrength()
            renderer?.planeDistance = Double(asset.manifest.farMeters) > 0 ? asset.manifest.farMeters : 0.18
            status = asset.title

            installEndObserver()

            if active {
                isPlaying = true
                playPlayers()
            }
        } catch {
            guard generation == token else { return }
            isPlaying = false
            status = "Depth playback unavailable"
            self.error = Self.describe(error)
        }
    }

    func start() async {
        guard !active else { return }
        active = true
        eyePose = nil
        adaptiveOrigin = GallerySpatialOrigin()
        grip = SettledPhoneTilt()
        motionAtEye = nil
        motion.deviceMotionUpdateInterval = 1.0 / 60
        if motion.isDeviceMotionAvailable { motion.startDeviceMotionUpdates(using: .xArbitraryZVertical) }
        view?.isPaused = false
        startDisplayLink()
        if colourStream != nil {
            installEndObserver()
            isPlaying = true
            playPlayers()
        }
        startTracking()
    }

    func stop() {
        active = false
        fadeIn.cancel()
        // Abandon an open() that is still awaiting asset validation so it cannot
        // install streams or an end observer after the view has gone away.
        generation += 1
        hasPresentedFrame = false
        renderer?.onNextFramePresented(nil)
        motion.stopDeviceMotionUpdates()
        isPlaying = false
        streams.forEach { $0.player.pause() }
        clearDecodedFrames()
        if ownsDisplayLink {
            displayLink?.invalidate()
            displayLink = nil
            ownsDisplayLink = false
        }
        removeEndObserver()
        view?.isPaused = true
        stopTracking()
    }

    /// Pauses decoding and audio without tearing down tracking, for a player that
    /// is hidden behind another page but whose view is still on screen.
    func pause() {
        isPlaying = false
        fadeIn.cancel()
        streams.forEach { $0.player.pause() }
    }

    /// Backgrounding: pauses everything but remembers running playback.
    func suspend() {
        let running = isPlaying
        stop()
        resumeOnActivate = running
    }

    /// Foregrounding again: restarts tracking and resumes if it was running.
    func resumeIfNeeded() async {
        let remembered = resumeOnActivate
        resumeOnActivate = nil
        await start()
        if let remembered, !remembered, isPlaying {
            isPlaying = false
            streams.forEach { $0.player.pause() }
        }
    }

    func setMuted(_ muted: Bool) {
        userSetMuted = true
        isMuted = muted
        colourStream?.player.isMuted = muted
    }

    func togglePlayback() {
        guard colourStream != nil else { return }
        isPlaying.toggle()
        if isPlaying {
            if progress >= 0.999 { seek(to: 0) }
            playPlayers()
        } else {
            streams.forEach { $0.player.pause() }
        }
    }

    func seek(to fraction: Double) {
        guard duration > 0 else { return }
        let time = CMTime(seconds: min(max(fraction, 0), 1) * duration, preferredTimescale: 600)
        progress = fraction
        clearDecodedFrames()
        lastEnqueuedTime = nil
        for stream in streams {
            stream.player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        }
    }

    func centre() {
        adaptiveOrigin = GallerySpatialOrigin()
        if let position = eyePose?.position { adaptiveOrigin.anchor(position) }
        grip = SettledPhoneTilt()
        motionAtEye = attitude
    }

    func attach(_ view: MTKView) {
        self.view = view
        guard let renderer else { return }
        renderer.attach(to: view)
        updateProjection(for: view)
        view.isPaused = !active
    }

    func updateProjection(for view: MTKView) {
        guard let renderer, view.bounds.width > 0, view.bounds.height > 0 else { return }
        let panel = ScreenMetrics.current()
        let aspect = Float(view.bounds.height / view.bounds.width)
        let physicalHeight = min(panel.height, panel.width * aspect)
        renderer.projection = OffAxisProjection(
            screen: OffAxisProjection.Screen(width: panel.width, height: physicalHeight),
            nearPlane: renderer.projection.nearPlane,
            farPlane: renderer.projection.farPlane
        )
    }

    /// Playback does not request permission. Only an explicit UI enable can
    /// present that prompt; an already authorized camera is not itself consent.
    func setHeadTrackingEnabled(_ enabled: Bool) {
        headTrackingEnabled = enabled
        if enabled { startTracking() } else { stopTracking() }
    }

    private func stopTracking() {
        trackingEpoch += 1
        tracker.onPose = nil
        tracker.onTrackingStateChange = nil
        if cameraRunning { tracker.stop() }
        cameraRunning = false
        eyePose = nil
        adaptiveOrigin = GallerySpatialOrigin()
        motionAtEye = nil
        isTracking = false
        trackingText = "Head tracking off · tilt to look around"
    }

    private func startTracking() {
        guard active, headTrackingEnabled, !cameraRunning,
              UIApplication.shared.applicationState == .active else { return }
        guard tracker.isSupported else {
            trackingText = "Head tracking unavailable · tilt to look around"
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            trackingText = "Camera access denied · tilt to look around"
            return
        }
        trackingEpoch += 1
        let epoch = trackingEpoch
        tracker.onPose = { [weak self] pose in
            Task { @MainActor [weak self] in
                guard let self, self.active, self.cameraRunning, self.trackingEpoch == epoch else { return }
                self.isTracking = pose.isTracked
                self.trackingText = pose.isTracked ? "Move gently to look around" : "Finding your face"
                guard pose.isTracked else { return }
                if self.eyePose == nil { self.adaptiveOrigin.anchor(pose.position) }
                self.eyePose = pose
                self.motionAtEye = self.attitude
            }
        }
        tracker.onTrackingStateChange = { [weak self] tracked in
            Task { @MainActor [weak self] in
                guard let self, self.cameraRunning, self.trackingEpoch == epoch else { return }
                self.isTracking = tracked
            }
        }
        do {
            try tracker.start()
            cameraRunning = true
            trackingText = "Looking for your face"
        } catch {
            trackingText = "Head tracking unavailable · tilt to look around"
        }
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: displayLinkProxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        ownsDisplayLink = true
    }

    private func playPlayers() {
        guard active else { return }
        streams.forEach { $0.player.play() }
        fadeIn.start(on: streams.map(\.player))
    }

    /// Looping is driven by the colour item reaching its end. Register exactly
    /// one observer for the current item; it is removed again in `stop()` so a
    /// backgrounded player does not keep the item and closure alive.
    private func installEndObserver() {
        guard endObserver == nil, let item = colourStream?.item else { return }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.loops else {
                    self.isPlaying = false
                    self.progress = 1
                    self.streams.forEach { $0.player.pause() }
                    return
                }
                self.progress = 0
                self.clearDecodedFrames()
                self.lastEnqueuedTime = nil
                self.streams.forEach {
                    $0.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
                }
                self.streams.forEach { $0.player.play() }
            }
        }
    }

    private func removeEndObserver() {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
    }

    private func clamped(_ pose: HeadPose) -> HeadPose {
        var value = pose
        let limit = min(max(maxOffset, 0.005), 0.04)
        value.transform.columns.3.x = min(max(value.transform.columns.3.x, -limit), limit)
        value.transform.columns.3.y = min(max(value.transform.columns.3.y, -limit), limit)
        let screenZ = -value.transform.columns.3.z
        value.transform.columns.3.z = -min(max(screenZ, 0.2), 0.8)
        return value
    }

    private func stopPlayers() {
        streams.forEach { stream in
            stream.player.pause()
            stream.player.replaceCurrentItem(with: nil)
        }
        streams = []
        colourStream = nil
        depthStream = nil
        backgroundStream = nil
        backgroundDepthStream = nil
        alphaStream = nil
        removeEndObserver()
        isPlaying = false
    }

    private var attitude: simd_quatf? {
        guard let q = motion.deviceMotion?.attitude.quaternion else { return nil }
        return simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
    }

    /// ARKit supplies absolute eye position. Gyro only predicts rotation since the
    /// last eye observation, so phone movement is never counted twice.
    private func updateViewpoint() {
        // Strength 0 means "no viewpoint offset": feed the renderer a centred,
        // identity pose every frame so it draws the flat, unwarped image.
        // Tracking keeps running so raising the strength later still has a
        // live centre.
        guard !UIAccessibility.isReduceMotionEnabled, ParallaxPreferences.parallaxStrength() > 0 else {
            renderer?.update(headPose: HeadPose.unknown)
            isTracking = false
            trackingText = "Parallax off"
            return
        }
        let now = CACurrentMediaTime()
        var position = eyePose?.position ?? SIMD3<Float>(0, 0, -referenceDistance)
        var recentered = false
        if let current = attitude {
            recentered = grip.update(current, at: now).recentered
            if motionAtEye == nil { motionAtEye = current }
            if let anchor = motionAtEye {
                let rotation = current.inverse * anchor
                // Tracker mirrors camera x; rotate in the original device frame.
                let cameraPosition = SIMD3<Float>(-position.x, position.y, position.z)
                let predicted = rotation.act(cameraPosition)
                position = SIMD3(-predicted.x, predicted.y, predicted.z)
            }
        }
        let origin = adaptiveOrigin.value(position: position, recenter: recentered, at: now)
        var transform = matrix_identity_float4x4
        transform.columns.3 = SIMD4(position.x - origin.x, position.y - origin.y,
                                    -referenceDistance + position.z - origin.z, 1)
        renderer?.update(headPose: clamped(HeadPose(
            transform: transform, interpupillaryDistance: eyePose?.interpupillaryDistance ?? 0.064,
            timestamp: now, isTracked: true
        )))
        isTracking = eyePose.map { now - $0.timestamp < 0.25 } ?? false
        trackingText = isTracking ? "Eye position + motion" : "Tilt to look around"
    }

    private func tick() {
        guard active else { return }
        updateViewpoint()
        guard let colourStream, let depthStream else { return }
        let now = CACurrentMediaTime()
        let colourTime = colourStream.player.currentTime()
        if isPlaying, colourTime.seconds.isFinite,
           streams.dropFirst().contains(where: {
               abs($0.player.currentTime().seconds - colourTime.seconds) > 0.12
           }), now - lastStreamSync > 1 {
            for stream in streams.dropFirst() {
                stream.player.seek(to: colourTime, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            lastStreamSync = now
        }

        for stream in streams {
            var displayTime = CMTime.invalid
            if stream.output.hasNewPixelBuffer(forItemTime: colourTime),
               let buffer = stream.output.copyPixelBuffer(
                   forItemTime: colourTime, itemTimeForDisplay: &displayTime
               ) {
                stream.latest = (buffer, displayTime.seconds)
            }
        }

        guard let colour = colourStream.latest, let depth = depthStream.latest else { return }
        let background = backgroundStream?.latest
        let backgroundDepth = backgroundDepthStream?.latest
        let alpha = alphaStream?.latest
        let layerFrames = [background, backgroundDepth, alpha].compactMap { $0 }
        let allLayersPresent = alphaStream == nil || layerFrames.count == 3
        let tolerance = max(frameInterval * 1.5, 0.01)
        let inSync = abs(colour.time - depth.time) <= tolerance && allLayersPresent
            && layerFrames.allSatisfy { abs($0.time - colour.time) <= tolerance }
        if inSync,
           lastEnqueuedTime.map({ abs($0 - colour.time) > 1e-5 }) ?? true {
            renderer?.enqueue(frame: VideoFrame(
                colour: colour.buffer, depth: depth.buffer,
                backgroundColour: background?.buffer,
                backgroundDepth: backgroundDepth?.buffer,
                foregroundAlpha: alpha?.buffer,
                presentationTime: colour.time, baseline: 0
            ))
            lastEnqueuedTime = colour.time
        }

        if duration > 0, colourTime.seconds.isFinite {
            progress = min(max(colourTime.seconds / duration, 0), 1)
        }
    }

    private func clearDecodedFrames() {
        streams.forEach { $0.latest = nil }
    }

    nonisolated private static func validateVideo(
        _ asset: AVURLAsset, width: Int, height: Int, duration: Double
    ) async throws {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw PlaybackError.missingVideoTrack
        }
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let presented = size.applying(transform)
        guard Int(abs(presented.width).rounded()) == width,
              Int(abs(presented.height).rounded()) == height else {
            throw PlaybackError.geometryMismatch
        }
        let actual = try await asset.load(.duration)
        guard abs(actual.seconds - duration) <= 0.12 else {
            throw PlaybackError.durationMismatch
        }
    }

    @MainActor
    private final class DecodedVideo {
        let item: AVPlayerItem
        let output: AVPlayerItemVideoOutput
        let player: AVPlayer
        var latest: (buffer: CVPixelBuffer, time: TimeInterval)?

        init(asset: AVURLAsset, pixelFormat: OSType, muted: Bool) {
            item = AVPlayerItem(asset: asset)
            output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Bool](),
            ])
            item.add(output)
            player = AVPlayer(playerItem: item)
            player.isMuted = muted
            player.automaticallyWaitsToMinimizeStalling = false
            player.actionAtItemEnd = .pause
        }
    }

    private enum PlaybackError: Error {
        case missingVideoTrack
        case missingLayerTrack
        case geometryMismatch
        case durationMismatch
        case unsafeMediaPath
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case PlaybackError.missingVideoTrack:
            "The source movie or depth track has no video track."
        case PlaybackError.missingLayerTrack:
            "The background layer set is incomplete."
        case PlaybackError.geometryMismatch:
            "The depth track does not match the source dimensions."
        case PlaybackError.durationMismatch:
            "The depth track does not cover the source movie."
        case PlaybackError.unsafeMediaPath:
            "The depth track references a file outside its folder."
        default:
            error.localizedDescription
        }
    }
}

struct DepthVideoFeedView: View {
    @State private var assets = DepthVideoAsset.load()
    @State private var selection = 0
    @State private var model = DepthVideoPlaybackModel()
    @Environment(\.scenePhase) private var phase

    var body: some View {
        if assets.indices.contains(selection) {
            let asset = assets[selection]
            ZStack {
                Color.black.ignoresSafeArea()
                if model.renderer != nil {
                    DepthVideoCanvas(model: model)
                        .aspectRatio(CGFloat(asset.width) / CGFloat(asset.height), contentMode: .fill)
                        .clipped()
                        .ignoresSafeArea()
                }
                VStack {
                    HStack {
                        Text("Spatial video").font(.headline)
                        Spacer()
                        Text("\(selection + 1) / \(assets.count)").monospacedDigit()
                    }
                    Spacer()
                    VStack(spacing: 12) {
                        Text(model.error ?? model.status).font(.caption).multilineTextAlignment(.center)
                        if model.duration > 0 {
                            Slider(value: Binding(get: { model.progress }, set: { model.seek(to: $0) }), in: 0...1)
                                .accessibilityLabel("Video position")
                        }
                        HStack(spacing: 18) {
                            Button("Previous", systemImage: "chevron.backward") { move(-1) }
                                .buttonStyle(.glass)
                                .buttonBorderShape(.circle)
                                .accessibilityLabel("Previous depth video")
                            Button(model.isPlaying ? "Pause" : "Play",
                                   systemImage: model.isPlaying ? "pause.fill" : "play.fill") {
                                model.togglePlayback()
                            }
                            .buttonStyle(.glass)
                            .buttonBorderShape(.circle)
                            Button("Centre", systemImage: "scope") { model.centre() }
                                .buttonStyle(.glass)
                                .buttonBorderShape(.circle)
                                .accessibilityLabel("Centre the viewpoint")
                            Button("Next", systemImage: "chevron.forward") { move(1) }
                                .buttonStyle(.glass)
                                .buttonBorderShape(.circle)
                                .accessibilityLabel("Next depth video")
                        }
                        Text(model.trackingText).font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(15)
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22))
                }
                .padding(16)
            }
            .statusBarHidden()
            .task(id: asset.id) {
                await model.open(asset)
                if phase == .active { await model.start() }
            }
            .onChange(of: phase) { _, value in
                // suspend/resume keeps a running video running across
                // backgrounding while an explicit pause is respected.
                if value == .active { Task { await model.resumeIfNeeded() } } else { model.suspend() }
            }
            .onDisappear { model.stop() }
        } else {
            FirstFrameView()
        }
    }

    private func move(_ delta: Int) {
        guard !assets.isEmpty else { return }
        selection = (selection + delta + assets.count) % assets.count
    }
}

struct DepthVideoCanvas: UIViewRepresentable {
    let model: DepthVideoPlaybackModel

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: model.renderer?.device ?? MTLCreateSystemDefaultDevice())
        view.colorPixelFormat = .bgra8Unorm
        view.preferredFramesPerSecond = 60
        view.enableSetNeedsDisplay = false
        view.isPaused = true
        model.attach(view)
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        model.updateProjection(for: view)
    }
}
#endif
