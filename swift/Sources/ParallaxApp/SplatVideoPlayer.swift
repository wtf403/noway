#if os(iOS)
import SwiftUI
import MetalKit
import AVFoundation
import ARKit
import simd
import ParallaxKit

/// Retains two frame payloads; file reads stay off the display callback.
private actor SplatFrameStore {
    private var cache: [URL: Data] = [:]
    func frame(_ index: Int, sequence: SplatSequence, directory: URL) throws -> Data {
        let url = directory.appendingPathComponent(sequence.frames[index].file)
        if let data = cache[url] { return data }
        let data = try Data(contentsOf: directory.appendingPathComponent(sequence.frames[index].file))
        guard !data.isEmpty, data.count.isMultiple(of: 32), data.count <= 32 * 1_000_000 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        cache[url] = data
        let next = (index + 1) % sequence.frames.count
        let nextURL = directory.appendingPathComponent(sequence.frames[next].file)
        cache = cache.filter { $0.key == url || $0.key == nextURL }
        return data
    }
}

@MainActor
final class SplatVideoPlayer: NSObject, ObservableObject {
    @Published private(set) var error: String?
    @Published private(set) var isPlaying = true
    @Published private(set) var isMuted = false
    /// True once the user changed the mute state; the default preference then
    /// never overrides their choice.
    private var userSetMuted = false
    @Published private(set) var tracking = "Move gently to look around"
    @Published private(set) var ready = false
    @Published private(set) var hasPresentedFrame = false
    private var awaitingPresentation = false
    /// The clip whose media is currently mounted. The feed uses it so a page
    /// never draws the previous clip's canvas while the next one loads.
    @Published private(set) var loadedClipID: String?
    @Published private(set) var progress = 0.0
    @Published var cameraDebugEnabled = false {
        didSet {
            if cameraDebugEnabled {
                // The debug overlay obeys the same explicit playback opt-in.
                ensureCameraSession()
            } else {
                debugCameraImage = nil
                debugSnapshot = CameraDebugSnapshot()
                lastCameraPreviewTime = 0
            }
        }
    }
    /// Separate from `cameraDebugEnabled`: marks where the gaze lands on the
    /// screen, over whatever is being shown.
    @Published var gazeDebugEnabled = false {
        didSet {
            if !gazeDebugEnabled && !cameraDebugEnabled {
                debugSnapshot = CameraDebugSnapshot()
            }
        }
    }
    @Published private(set) var debugCameraImage: UIImage?
    @Published private(set) var debugSnapshot = CameraDebugSnapshot()
    @Published var leftEye = false {
        didSet { centre() }
    }
    let depthPlayback = DepthVideoPlaybackModel()
    @Published private(set) var usesDepthVideo = false
    let device: MTLDevice?
    weak var view: UIView?
    private var pipeline: MTLRenderPipelineState?
    private var queue: MTLCommandQueue?
    private var buffer: MTLBuffer?
    private var frameCount = 0
    private let store = SplatFrameStore()
    private var sequence: SplatSequence?
    private var directory = URL(fileURLWithPath: "/")
    @Published private(set) var isSpatial = false
    var mediaPlayer: AVQueuePlayer? { player }
    private var timeObserver: Any?
    private var compositePipeline: MTLRenderPipelineState?
    private var nextBuffer: MTLBuffer?
    private var nextCount = 0
    private var nextIndex = -1
    private var targets: [MTLTexture] = []
    private let inFlight = DispatchSemaphore(value: 3)
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private let fadeIn = AudioFadeIn()
    private var frameTask: Task<Void, Never>?
    private var displayedFrame = -1
    private var active = false
    private var generation = 0
    private let session = ARSession()
    private var sessionRunning = false
    private var ownsCameraSession = false
    private var adaptiveOrigin = GallerySpatialOrigin()
    private var gripRevision = 0
    private var hasTiltLease = false
    private var lastEyeReading = -Double.infinity
    private var renderingEye = SIMD3<Float>.zero
    private var eye = SIMD3<Float>.zero
    private var filteredGaze: SIMD3<Float>?
    private var lastCameraPreviewTime = 0.0
    private var resumeOnActivate: Bool?
    private(set) var headTrackingEnabled = false

    override init() {
        device = MTLCreateSystemDefaultDevice()
        super.init()
        session.delegate = self
        session.delegateQueue = .main
        do {
            guard let device, let queue = device.makeCommandQueue() else {
                throw PlayerError.unavailable
            }
            self.queue = queue
            let library = try device.makeLibrary(source: SplatShader.source, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "splatVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "splatFragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
            let color = descriptor.colorAttachments[0]!
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .one
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            let composite = MTLRenderPipelineDescriptor()
            composite.vertexFunction = library.makeFunction(name: "blendVertex")
            composite.fragmentFunction = library.makeFunction(name: "blendFragment")
            composite.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
            compositePipeline = try device.makeRenderPipelineState(descriptor: composite)
        } catch { self.error = error.localizedDescription }
    }

    func load(_ clip: FeedClip, cameraAllowed: Bool? = nil) async {
        depthPlayback.stop()
        usesDepthVideo = false
        resumeOnActivate = nil
        stopCameraSession()
        headTrackingEnabled = cameraAllowed ?? ParallaxPreferences.headTrackingEnabled()
        // The feed's viewer owns the sound choice and applies it after load.
        // Don't restart a spatial page muted from a stale stored preference.
        if !userSetMuted { isMuted = false }
        generation += 1
        let token = generation
        frameTask?.cancel()
        frameTask = nil
        releaseMedia()
        displayedFrame = -1
        nextIndex = -1
        ready = false
        hasPresentedFrame = false
        awaitingPresentation = false
        loadedClipID = nil
        error = nil
        progress = 0
        sequence = nil
        if let asset = DepthVideoAsset.load().first(where: { $0.id == String(clip.number) }) {
            usesDepthVideo = true
            isSpatial = true
            depthPlayback.setMuted(isMuted)
            await depthPlayback.open(asset, cameraAllowed: headTrackingEnabled)
            guard generation == token, !Task.isCancelled else { return }
            error = depthPlayback.error
            ready = error == nil
            if ready { loadedClipID = clip.id }
            if active { await depthPlayback.start() }
            return
        }
        isSpatial = clip.spatialDirectory != nil
        if let directory = clip.spatialDirectory {
            self.directory = directory
            do {
                let loaded = try await Task.detached(priority: .userInitiated) {
                    try SplatSequence.load(from: directory)
                }.value
                guard generation == token, !Task.isCancelled else { return }
                sequence = loaded
            } catch {
                guard generation == token else { return }
                self.error = error.localizedDescription
                return
            }
        }
        guard generation == token, !Task.isCancelled else { return }
        let media = AVQueuePlayer()
        media.isMuted = isMuted
        player = media
        looper = AVPlayerLooper(player: media, templateItem: AVPlayerItem(url: clip.video))
        timeObserver = media.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self else { return }
                let duration = self.sequence?.duration ?? self.player?.currentItem?.duration.seconds ?? 0
                if duration.isFinite, duration > 0, time.seconds.isFinite {
                    self.progress = min(1, max(0, time.seconds / duration))
                }
                if let failure = self.player?.currentItem?.error { self.error = failure.localizedDescription }
                if !self.isSpatial { self.ready = self.player?.currentItem?.status == .readyToPlay }
            }
        }
        loadedClipID = clip.id
        if active && isPlaying {
            media.play()
            fadeIn.start(on: [media])
        }
    }

    func start() async {
        guard !active, error == nil else { return }
        active = true
        if usesDepthVideo { await depthPlayback.start(); return }
        if isSpatial && !hasTiltLease && !UIAccessibility.isReduceMotionEnabled {
            NowayTiltMotion.shared.acquire()
            gripRevision = NowayTiltMotion.shared.referenceRevision
            hasTiltLease = true
        }
        (view as? MTKView)?.isPaused = false
        if isPlaying, let player {
            player.play()
            fadeIn.start(on: [player])
        }
        ensureCameraSession()
    }

    func setHeadTrackingEnabled(_ enabled: Bool) {
        headTrackingEnabled = enabled
        depthPlayback.setHeadTrackingEnabled(enabled)
        if enabled { ensureCameraSession() } else { stopCameraSession() }
    }

    /// Never prompts. No camera access on flat clips, previews or background pages.
    private func ensureCameraSession() {
        guard active, isSpatial, !usesDepthVideo, headTrackingEnabled, !sessionRunning,
              UIApplication.shared.applicationState == .active else { return }
        guard ARFaceTrackingConfiguration.isSupported else {
            tracking = "Head tracking unavailable on this device"
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            tracking = "Enable camera access for head tracking"
            return
        }
        session.run(ARFaceTrackingConfiguration(), options: [.resetTracking, .removeExistingAnchors])
        sessionRunning = true
        ownsCameraSession = true
    }

    private func stopCameraSession() {
        // Also pause a session that ARKit has temporarily interrupted.
        if ownsCameraSession { session.pause() }
        ownsCameraSession = false
        sessionRunning = false
        lastEyeReading = -.infinity
        eye = .zero
        filteredGaze = nil
        adaptiveOrigin = GallerySpatialOrigin()
        debugCameraImage = nil
        debugSnapshot = CameraDebugSnapshot()
        tracking = "Head tracking off"
    }

    func stop() {
        depthPlayback.stop()
        if hasTiltLease { NowayTiltMotion.shared.release(); hasTiltLease = false }
        adaptiveOrigin = GallerySpatialOrigin()
        lastEyeReading = -Double.infinity
        renderingEye = .zero
        active = false
        isPlaying = false
        (view as? MTKView)?.isPaused = true
        generation += 1
        releaseMedia()
        loadedClipID = nil
        stopCameraSession()
        frameTask?.cancel()
        frameTask = nil
    }

    /// Backgrounding: remembers whether playback was running, then stops.
    func suspend() {
        guard active else { return }
        resumeOnActivate = isPlaying
        if usesDepthVideo { depthPlayback.suspend() }
        stopCameraSession()
        if hasTiltLease { NowayTiltMotion.shared.release(); hasTiltLease = false }
        active = false
        fadeIn.cancel()
        player?.pause()
        (view as? MTKView)?.isPaused = true
    }

    /// Foregrounding: restarts tracking and resumes running playback. A page
    /// that was explicitly paused by the user stays paused.
    func resumeIfNeeded() async {
        let remembered = resumeOnActivate
        resumeOnActivate = nil
        if usesDepthVideo {
            active = true
            await depthPlayback.resumeIfNeeded()
            isPlaying = depthPlayback.isPlaying
            return
        }
        await start()
        if let remembered, !remembered, isPlaying {
            toggle()
        }
    }

    func toggle() {
        if usesDepthVideo {
            depthPlayback.togglePlayback()
            isPlaying = depthPlayback.isPlaying
            return
        }
        isPlaying.toggle()
        if isPlaying && active, let player {
            player.play()
            fadeIn.start(on: [player])
        } else {
            fadeIn.cancel()
            player?.pause()
        }
    }
    /// Applies an explicit mute state, for example from the feed's shared
    /// session, and keeps it across later loads.
    func setMuted(_ muted: Bool) {
        userSetMuted = true
        isMuted = muted
        player?.isMuted = muted
        depthPlayback.setMuted(muted)
    }
    func toggleSound() {
        setMuted(!isMuted)
    }
    func centre() {
        depthPlayback.centre()
        adaptiveOrigin = GallerySpatialOrigin()
        renderingEye = .zero
        eye = .zero
        filteredGaze = nil
        debugSnapshot = CameraDebugSnapshot()
    }

    /// Stops the looping movie and drops every resource it owns. Called whenever
    /// the clip changes or playback ends so a page that scrolls away does not keep
    /// an AVPlayer, its time observer and the looper alive.
    private func releaseMedia() {
        fadeIn.cancel()
        player?.pause()
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        looper?.disableLooping()
        looper = nil
        player?.replaceCurrentItem(with: nil)
        player = nil
        buffer = nil
        nextBuffer = nil
        nextCount = 0
        frameCount = 0
        displayedFrame = -1
        nextIndex = -1
    }

    private enum PlayerError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Gaussian playback requires a Metal-capable device." }
    }
}

extension SplatVideoPlayer: MTKViewDelegate {
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard active, error == nil, let sequence, let pipeline, let queue, let device else { return }
        if let failure = player?.currentItem?.error { error = failure.localizedDescription; return }
        let time = player?.currentTime().seconds ?? 0
        let sample = sequence.frameBlend(at: time)
        let index = sample.current

        if frameTask == nil && index != displayedFrame {
            let token = generation
            frameTask = Task { [weak self, store, directory, device] in
                do {
                    let current = try await store.frame(index, sequence: sequence, directory: directory)
                    let following = sample.next
                    let next = try await store.frame(following, sequence: sequence, directory: directory)
                    guard let self, !Task.isCancelled, self.generation == token else { return }
                    func upload(_ data: Data) throws -> MTLBuffer {
                        guard let buffer = data.withUnsafeBytes({ bytes in
                            device.makeBuffer(bytes: bytes.baseAddress!, length: bytes.count, options: .storageModeShared)
                        }) else { throw PlayerError.unavailable }
                        return buffer
                    }
                    // Reuse the already uploaded look-ahead buffer on sequential playback.
                    let currentBuffer = self.nextIndex == index ? self.nextBuffer : nil
                    self.buffer = try currentBuffer ?? upload(current)
                    self.frameCount = current.count / 32
                    self.nextBuffer = try following == index ? self.buffer : upload(next)
                    self.nextCount = next.count / 32
                    self.nextIndex = following
                    self.displayedFrame = index
                    self.ready = true
                    self.frameTask = nil

                } catch {
                    guard let self, !Task.isCancelled, self.generation == token else { return }
                    self.error = "Couldn’t read splat frame \(index + 1): \(error.localizedDescription)"
                    self.frameTask = nil
                    self.player?.pause()
                }
            }
        }
        guard inFlight.wait(timeout: .now()) == .success else { return }
        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let command = queue.makeCommandBuffer(), let compositePipeline else {
            inFlight.signal()
            return
        }
        let width = drawable.texture.width, height = drawable.texture.height
        if targets.first?.width != width || targets.first?.height != height {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm_srgb,
                width: width, height: height, mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            targets = (0..<2).compactMap { _ in device.makeTexture(descriptor: descriptor) }
        }
        guard targets.count == 2 else { inFlight.signal(); return }
        let size = view.drawableSize
        let fill = max(Float(size.width) / Float(sequence.width), Float(size.height) / Float(sequence.height))
        let reduced = UIAccessibility.isReduceMotionEnabled
        if reduced && hasTiltLease { NowayTiltMotion.shared.release(); hasTiltLease = false }
        if !reduced && !hasTiltLease {
            NowayTiltMotion.shared.acquire()
            gripRevision = NowayTiltMotion.shared.referenceRevision
            hasTiltLease = true
        }
        // Exactly one native 3D offset: head tracking when fresh, phone tilt
        // otherwise. Never crop or translate a composited depth/splat canvas.
        let tilt = NowayTiltMotion.shared.tilt
        let strength = ParallaxPreferences.parallaxStrength()
        let tiltEye = SIMD3<Float>(Float(tilt.x), -Float(tilt.y), 0) * (0.014 * strength)
        let activeEye = CACurrentMediaTime() - lastEyeReading < 0.30 ? eye : tiltEye
        renderingEye = reduced || strength == 0 ? .zero : renderingEye + (activeEye - renderingEye) * 0.25
        let camera = [SIMD4<Float>(Float(sequence.focalLength) * fill, Float(sequence.focalLength) * fill,
                                   Float(size.width), Float(size.height)), SIMD4<Float>(renderingEye, 0)]
        for (slot, source) in [buffer, nextBuffer].enumerated() {
            let offscreen = MTLRenderPassDescriptor()
            offscreen.colorAttachments[0].texture = targets[slot]
            offscreen.colorAttachments[0].loadAction = .clear
            offscreen.colorAttachments[0].storeAction = .store
            offscreen.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
            guard let encoder = command.makeRenderCommandEncoder(descriptor: offscreen) else {
                inFlight.signal(); return
            }
            if let source {
                encoder.setRenderPipelineState(pipeline)
                encoder.setVertexBuffer(source, offset: 0, index: 0)
                camera.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 1) }
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6,
                                       instanceCount: slot == 0 ? frameCount : nextCount)
            }
            encoder.endEncoding()
        }
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { inFlight.signal(); return }
        // If disk loading falls behind, hold a complete frame rather than extrapolating.
        var blend: Float = displayedFrame == sample.current ? sample.fraction : 0
        encoder.setRenderPipelineState(compositePipeline)
        encoder.setFragmentTexture(targets[0], index: 0)
        encoder.setFragmentTexture(targets[1], index: 1)
        encoder.setFragmentBytes(&blend, length: MemoryLayout<Float>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        let semaphore = inFlight
        command.addCompletedHandler { _ in semaphore.signal() }
        if buffer != nil, !hasPresentedFrame, !awaitingPresentation {
            awaitingPresentation = true
            let token = generation
            FramePresentation.observe(drawable, on: command) { [weak self] in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    self.hasPresentedFrame = true
                }
            }
        }
        command.present(drawable)
        command.commit()
    }
}

extension SplatVideoPlayer: @preconcurrency ARSessionDelegate {
    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard sessionRunning, active, headTrackingEnabled else { return }
        updateCameraPreview(frame: frame)
        guard let face = frame.anchors.compactMap({ $0 as? ARFaceAnchor }).first, face.isTracked else {
            tracking = "Looking for your face"
            eye *= 0.9
            debugSnapshot.isTracked = false
            return
        }
        // Strength is re-read every frame so a Settings change applies without
        // reopening the scene. 0 pins the eye at the centre.
        let strength = ParallaxPreferences.parallaxStrength()
        guard strength > 0 else {
            eye = .zero
            tracking = "Parallax off"
            return
        }
        let eyeTransform = leftEye ? face.leftEyeTransform : face.rightEyeTransform
        let eyeInWorld = face.transform * eyeTransform.columns.3
        let local = frame.camera.viewMatrix(for: .portrait) * eyeInWorld
        let rawEye = SIMD3<Float>(local.x, local.y, abs(local.z))
        guard rawEye.z.isFinite, rawEye.z > 0.12, rawEye.z < 1.5 else { return }
        let position = SIMD2<Float>(rawEye.x, rawEye.y)
        let revision = NowayTiltMotion.shared.referenceRevision
        let baseline = adaptiveOrigin.value(position: rawEye, recenter: revision != gripRevision, at: frame.timestamp)
        gripRevision = revision
        lastEyeReading = CACurrentMediaTime()
        let offset = position - SIMD2(baseline.x, baseline.y)
        // SHARP camera looks along +z with +y down. Limit extrapolation to 2 cm.
        let target = SIMD3<Float>(min(0.02, max(-0.02, offset.x)), min(0.02, max(-0.02, -offset.y)), 0)
        // 1 is the authored amount, above 1 exaggerates up to the 1.5 clamp.
        eye += (target * strength - eye) * 0.25
        tracking = "Move gently to look around"

        guard cameraDebugEnabled || gazeDebugEnabled else { return }
        let gaze = CameraDebugProjection.gazeDirection(
            face: face,
            eyeTransform: eyeTransform,
            camera: frame.camera,
            orientation: .portrait
        )
        if let gaze {
            filteredGaze = filteredGaze.map { simd_normalize($0 + (gaze - $0) * 0.35) } ?? gaze
        }
        let screenEye = SIMD3<Float>(offset.x, offset.y, rawEye.z)
        debugSnapshot = CameraDebugProjection.snapshot(
            frame: frame,
            face: face,
            orientation: .portrait,
            viewport: view?.bounds.size ?? .zero,
            leftEye: leftEye,
            eye: screenEye,
            gaze: filteredGaze
        )
    }
    func session(_ session: ARSession, didFailWithError error: Error) {
        tracking = "Head tracking interrupted"
        eye = .zero
        debugSnapshot.isTracked = false
    }
    func sessionWasInterrupted(_ session: ARSession) {
        eye = .zero
        sessionRunning = false
        debugSnapshot.isTracked = false
    }
    func sessionInterruptionEnded(_ session: ARSession) {
        guard ownsCameraSession else { return }
        centre()
        // Only resume the camera if this player is still active and head
        // tracking is allowed; a stopped or depth-only player must not leave
        // an AR session running.
        ensureCameraSession()
    }

    private func updateCameraPreview(frame: ARFrame) {
        guard cameraDebugEnabled else { return }
        let now = CACurrentMediaTime()
        guard now - lastCameraPreviewTime >= 0.1 else { return }
        lastCameraPreviewTime = now
        debugCameraImage = CameraDebugProjection.previewImage(frame: frame, orientation: .portrait)
    }
}

final class SplatMetalView: MTKView {
    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = min(2, traitCollection.displayScale)
        drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
    }
}

struct SplatCanvas: UIViewRepresentable {
    let player: SplatVideoPlayer
    func makeUIView(context: Context) -> MTKView {
        let view = SplatMetalView(frame: .zero, device: player.device)
        view.isUserInteractionEnabled = false
        view.autoResizeDrawable = false
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.preferredFramesPerSecond = 60

        view.delegate = player
        player.view = view
        return view
    }
    func updateUIView(_ view: MTKView, context: Context) {}
    static func dismantleUIView(_ view: MTKView, coordinator: ()) {
        view.isPaused = true
        view.delegate = nil
    }
}
#endif

