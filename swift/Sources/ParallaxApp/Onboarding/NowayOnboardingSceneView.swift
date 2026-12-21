#if os(iOS)
import AVFoundation
import CoreMotion
import SceneKit
import SwiftUI
import simd

/// A prerecorded equirectangular panorama, seen from inside a video sphere.
/// It uses device attitude, never an AVCaptureSession or front-camera tracking.
struct NowayOnboardingSceneView: View {
    let videoURL: URL
    var recorder: NowayPanoramaRecorder? = nil
    var playbackStart: CMTime = NowayPanoramaExport.loopStart
    var isPaused = false
    var onReady: () -> Void = {}
    var onFailure: (String) -> Void = { _ in }
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        PanoramaCanvas(videoURL: videoURL, recorder: recorder, playbackStart: playbackStart,
                       active: phase == .active && !isPaused,
                       reduceMotion: reduceMotion, onReady: onReady, onFailure: onFailure)
            .background(.black)
            .accessibilityIdentifier("noway.onboarding.scene")
    }
}

private struct PanoramaCanvas: UIViewRepresentable {
    let videoURL: URL
    let recorder: NowayPanoramaRecorder?
    let playbackStart: CMTime
    let active: Bool
    let reduceMotion: Bool
    let onReady: () -> Void
    let onFailure: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView()
        view.backgroundColor = .black
        view.preferredFramesPerSecond = 60
        view.antialiasingMode = .multisampling2X
        view.autoenablesDefaultLighting = false
        view.allowsCameraControl = false
        context.coordinator.attach(view)
        return view
    }

    func updateUIView(_ view: SCNView, context: Context) {
        context.coordinator.update(url: videoURL, recorder: recorder, playbackStart: playbackStart,
                                   active: active, reduceMotion: reduceMotion,
                                   onReady: onReady, onFailure: onFailure)
    }

    static func dismantleUIView(_ view: SCNView, coordinator: Coordinator) {
        coordinator.stop()
        view.delegate = nil
        view.scene = nil
    }

    @MainActor
    final class Coordinator: NSObject, SCNSceneRendererDelegate {
        private weak var view: SCNView?
        private weak var recorder: NowayPanoramaRecorder?
        private let camera = SCNNode()
        private let material = SCNMaterial()
        private let motion = CMMotionManager()
        private var player: AVPlayer?
        private var item: AVPlayerItem?
        private var output: AVPlayerItemVideoOutput?
        private var statusObservation: NSKeyValueObservation?
        private var loopObserver: NSObjectProtocol?
        private var failureObserver: NSObjectProtocol?
        private var url: URL?
        private var playbackStart = CMTime.zero
        private var active = false
        private var reduceMotion = false
        private var reference: simd_quatf?
        private var relative = simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
        private var yaw: Float = .pi
        private var pitch: Float = 0
        private var dragOrigin = CGPoint.zero
        private var dragYaw: Float = 0
        private var dragPitch: Float = 0
        private var ready = false
        private var frameAvailable = false
        private var failed = false
        private var generation = 0
        private var onReady: () -> Void = {}
        private var onFailure: (String) -> Void = { _ in }

        func attach(_ view: SCNView) {
            self.view = view
            view.isAccessibilityElement = true
            view.accessibilityIdentifier = "noway.onboarding.scene.panorama"
            view.accessibilityLabel = NowayLocalized("360° example scene")
            view.accessibilityCustomActions = [
                UIAccessibilityCustomAction(name: NowayLocalized("Look left"), target: self, selector: #selector(lookLeft)),
                UIAccessibilityCustomAction(name: NowayLocalized("Look right"), target: self, selector: #selector(lookRight)),
                UIAccessibilityCustomAction(name: NowayLocalized("Look up"), target: self, selector: #selector(lookUp)),
                UIAccessibilityCustomAction(name: NowayLocalized("Look down"), target: self, selector: #selector(lookDown)),
                UIAccessibilityCustomAction(name: NowayLocalized("Recenter scene"), target: self, selector: #selector(recenter))
            ]
            let scene = SCNScene()
            let sphere = SCNSphere(radius: 10)
            sphere.segmentCount = 96
            material.lightingModel = .constant
            material.isDoubleSided = true
            material.diffuse.wrapS = .repeat
            material.diffuse.wrapT = .clamp
            sphere.firstMaterial = material
            let shell = SCNNode(geometry: sphere)
            // Invert the sphere so its movie is readable from the inside.
            shell.scale = SCNVector3(-1, 1, 1)
            scene.rootNode.addChildNode(shell)
            camera.camera = SCNCamera()
            camera.camera?.fieldOfView = 75
            camera.camera?.zNear = 0.01
            camera.camera?.zFar = 20
            orient()
            scene.rootNode.addChildNode(camera)
            view.scene = scene
            view.pointOfView = camera
            view.delegate = self
            view.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(pan(_:))))
        }

        func update(url: URL, recorder: NowayPanoramaRecorder?, playbackStart: CMTime, active: Bool, reduceMotion: Bool,
                    onReady: @escaping () -> Void, onFailure: @escaping (String) -> Void) {
            self.onReady = onReady
            self.onFailure = onFailure
            self.recorder = recorder
            let changed = self.url != url || self.playbackStart != playbackStart
            let activityChanged = self.active != active
            let motionChanged = self.reduceMotion != reduceMotion
            self.reduceMotion = reduceMotion
            self.active = active
            view?.accessibilityHint = NowayLocalized(reduceMotion
                ? "Drag to look around, or use the look and recenter accessibility actions."
                : "Turn your phone or drag to look around. Accessibility actions also move the view.")
            if changed {
                unload()
                self.url = url
                self.playbackStart = playbackStart
                load(url, playbackStart: playbackStart)
            }
            attachRecorder()
            guard changed || activityChanged || motionChanged else { return }
            view?.isPlaying = active
            if active {
                if !failed { player?.play() }
                if reduceMotion {
                    motion.stopDeviceMotionUpdates()
                    reference = nil
                    relative = simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
                    orient()
                } else {
                    startMotion()
                }
            } else {
                recorder?.setActive(false)
                player?.pause()
                motion.stopDeviceMotionUpdates()
                reference = nil
            }
        }

        private func load(_ url: URL, playbackStart: CMTime) {
            generation += 1
            let token = generation
            view?.delegate = self
            let item = AVPlayerItem(url: url)
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ])
            item.add(output)
            self.item = item
            self.output = output
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            player.actionAtItemEnd = .pause
            if playbackStart > .zero {
                Task { @MainActor [weak self, weak player] in
                    guard let self, let player, self.generation == token else { return }
                    await player.seek(to: playbackStart, toleranceBefore: .zero, toleranceAfter: .zero)
                }
            }
            self.player = player
            material.diffuse.contents = player
            statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
                let message = item.status == .failed
                    ? (item.error?.localizedDescription ?? "The example video could not be opened.") : nil
                if let message {
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token else { return }
                        self.fail(message)
                    }
                }
            }
            loopObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token else { return }
                    await self.player?.seek(to: playbackStart, toleranceBefore: .zero, toleranceAfter: .zero)
                    guard self.generation == token, self.active else { return }
                    self.player?.play()
                }
            }
            failureObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == token else { return }
                    self.fail(self.item?.error?.localizedDescription ?? "The example video stopped unexpectedly.")
                }
            }
        }

        private func startMotion() {
            guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
            motion.deviceMotionUpdateInterval = 1.0 / 60
            motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] data, _ in
                guard let data else { return }
                let q = data.attitude.quaternion
                let attitude = simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
                Task { @MainActor [weak self] in
                    guard let self, self.active, !self.reduceMotion else { return }
                    if self.reference == nil { self.reference = attitude }
                    if let reference = self.reference {
                        // Relative device axes match the portrait camera axes;
                        // calibrating removes the arbitrary heading at entry.
                        let target = reference.inverse * attitude
                        self.relative = simd_slerp(self.relative, target, 0.22)
                        self.orient()
                    }
                }
            }
        }

        private func orient() {
            camera.simdOrientation = simd_quatf(angle: yaw, axis: SIMD3(0, 1, 0))
                * simd_quatf(angle: pitch, axis: SIMD3(1, 0, 0)) * relative
        }

        // VoiceOver reserves ordinary swipes for navigation, so a pan gesture
        // alone cannot provide an equivalent way to explore the panorama.
        @objc private func lookLeft() -> Bool { look(horizontal: .pi / 8, vertical: 0) }
        @objc private func lookRight() -> Bool { look(horizontal: -.pi / 8, vertical: 0) }
        @objc private func lookUp() -> Bool { look(horizontal: 0, vertical: .pi / 12) }
        @objc private func lookDown() -> Bool { look(horizontal: 0, vertical: -.pi / 12) }

        private func look(horizontal: Float, vertical: Float) -> Bool {
            guard active else { return false }
            yaw += horizontal
            pitch = min(max(pitch + vertical, -.pi / 2), .pi / 2)
            orient()
            return true
        }

        @objc private func recenter() -> Bool {
            guard active else { return false }
            yaw = 0
            pitch = 0
            reference = nil
            relative = simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
            orient()
            return true
        }

        @objc private func pan(_ gesture: UIPanGestureRecognizer) {
            guard let view, active else { return }
            if gesture.state == .began {
                dragOrigin = gesture.translation(in: view)
                dragYaw = yaw
                dragPitch = pitch
            }
            let translation = gesture.translation(in: view)
            yaw = dragYaw + Float(translation.x - dragOrigin.x) / Float(max(view.bounds.width, 1)) * .pi
            pitch = min(max(dragPitch + Float(translation.y - dragOrigin.y)
                / Float(max(view.bounds.height, 1)) * .pi / 2, -.pi / 2), .pi / 2)
            orient()
        }

        nonisolated func renderer(_ renderer: any SCNSceneRenderer, didRenderScene scene: SCNScene, atTime time: TimeInterval) {
            Task { @MainActor [weak self] in self?.didRender() }
        }

        private func didRender() {
            guard active, !ready, !failed, let player, let output else { return }
            // Require a decoded movie frame and a subsequent SceneKit render
            // pass, rather than equating AVPlayerItem.readyToPlay with imagery.
            if frameAvailable {
                // The probe is only for startup. Release the extra 8K output
                // and stop scheduling a main-actor task for every preview frame.
                item?.remove(output)
                self.output = nil
                view?.delegate = nil
                ready = true
                attachRecorder()
                onReady()
            } else if output.hasNewPixelBuffer(forItemTime: player.currentTime()) {
                frameAvailable = true
            }
        }

        private func attachRecorder() {
            guard let player, let url else { return }
            recorder?.attach(player: player, source: url, ready: ready && active && !failed)
        }

        private func fail(_ message: String) {
            guard !failed else { return }
            failed = true
            player?.pause()
            recorder?.setActive(false)
            onFailure(message)
        }

        private func unload() {
            recorder?.setActive(false)
            generation += 1
            statusObservation = nil
            if let loopObserver { NotificationCenter.default.removeObserver(loopObserver) }
            if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
            loopObserver = nil
            failureObserver = nil
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
            item = nil
            output = nil
            material.diffuse.contents = UIColor.black
            ready = false
            frameAvailable = false
            failed = false
        }

        func stop() {
            recorder?.setActive(false)
            active = false
            motion.stopDeviceMotionUpdates()
            reference = nil
            view?.isPlaying = false
            unload()
        }
    }
}
#endif
