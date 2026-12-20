#if os(iOS)
import AVFoundation
import AVKit
import ParallaxKit
import SwiftUI

/// Record a short clip of a mostly still scene: the phone is held still while
/// the object moves slightly, which is the source material for parallax.
///
/// One screen, three moments: live preview with the record control, a review of
/// the take with retake/save, and a minimal message when the camera is not
/// available. Text is kept to the shortest label that still explains the shot.
struct ClipRecorderView: View {
    /// Called with the saved clip's location once it is in the library.
    private var onSaved: (URL) -> Void
    private let destination: @MainActor () throws -> URL

    @StateObject private var model: ClipRecorderModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage(NowayPreferences.Key.haptics) private var hapticsEnabled = true
    @State private var savedURL: URL?
    @State private var saveFailed = false
    @State private var confirmDiscard = false

    init(warmedModel: ClipRecorderModel? = nil, destination: @escaping @MainActor () throws -> URL,
         onSaved: @escaping (URL) -> Void) {
        // A model the gallery prewarmed keeps its already running session, so
        // the preview is live on arrival instead of starting the camera cold.
        _model = StateObject(wrappedValue: warmedModel ?? ClipRecorderModel())
        self.destination = destination
        self.onSaved = onSaved
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if model.access.canCapture {
                CameraPreview(session: model.session)
                    .ignoresSafeArea()
                content
            } else {
                CameraAccessMessage(access: model.access)
            }

            // Full-screen cover: permission and review states have no other way
            // out. Live capture keeps its own close button, so this is hidden
            // there to avoid a duplicate control.
            if showsStandaloneClose {
                VStack {
                    HStack {
                        closeButton
                        Spacer()
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    Spacer()
                }
            }
        }
        .task { await model.start() }
        .onDisappear {
            model.discardUnsavedClip()
            model.stop()
        }
        .statusBarHidden()
        .interactiveDismissDisabled(hasUnsavedClip)
        .sensoryFeedback(.start, trigger: model.isRecording) { _, isRecording in
            hapticsEnabled && isRecording
        }
        .sensoryFeedback(.success, trigger: savedURL) { _, url in
            hapticsEnabled && url != nil
        }
        .onChange(of: savedURL) { _, url in
            if let url { onSaved(url) }
        }
        .alert(NowayLocalized("Could not save"), isPresented: $saveFailed) {
            Button(NowayLocalized("OK"), role: .cancel) {}
        } message: {
            NowayText("The clip could not be moved into the library.")
        }
        .alert(NowayLocalized("Discard clip?"), isPresented: $confirmDiscard) {
            Button(NowayLocalized("Keep editing"), role: .cancel) {}
            Button(NowayLocalized("Discard"), role: .destructive) {
                dismiss()
            }
        } message: {
            NowayText("The recorded clip will not be saved.")
        }
    }

    /// Anything left on screen can be lost: a take in review, or a recording
    /// still in progress (closing abandons it). Both ask before going away.
    private func close() {
        if hasUnsavedClip {
            confirmDiscard = true
        } else {
            dismiss()
        }
    }

    private var hasUnsavedClip: Bool {
        switch model.phase {
        case .reviewing, .recording, .finishing: true
        case .idle: false
        }
    }

    private var showsStandaloneClose: Bool {
        guard model.access.canCapture else { return true }
        return false
    }

    private var closeButton: some View {
        Button {
            close()
        } label: {
            Image(systemName: "chevron.backward")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .accessibilityLabel(NowayLocalized("Close camera"))
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .reviewing(let url):
            ClipReview(url: url, onRetake: model.retake, onSave: save)
        case .idle, .recording, .finishing:
            captureControls
        }
    }

    private var captureControls: some View {
        VStack {
            Spacer(minLength: 0)

            if model.setup == .noCamera {
                noCameraBanner
            } else if !model.isRecording, let error = model.lastError {
                Text(error)
                    .font(.footnote)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
            }

            HStack(spacing: 40) {
                backButton
                recordButton
                retryButton
            }
            .padding(.bottom, 4)

            if !model.isRecording, model.phase != .finishing {
                Text(NowayLocalized("Hold for 5 sec"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.8))
            } else if model.isRecording {
                Text(NowayLocalized("Release to finish"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

    /// Camera access is granted but no camera input could be configured (e.g.
    /// the camera is busy). Explain it and offer a retry instead of a dark
    /// preview with a disabled shutter.
    private var noCameraBanner: some View {
        VStack(spacing: 10) {
            NowayText("The camera is unavailable.")
                .font(.footnote)
            Button(NowayLocalized("Try again")) {
                Task { await model.retrySetup() }
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .accessibilityLabel(NowayLocalized("Retry camera"))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .capsule)
    }

    private var backButton: some View {
        Button {
            close()
        } label: {
            Image(systemName: "chevron.backward")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .disabled(model.isRecording || model.phase == .finishing)
        .opacity(model.isRecording || model.phase == .finishing ? 0.35 : 1)
        .accessibilityLabel(NowayLocalized("Close camera"))
    }

    /// Placeholder for a future retry action; disabled for now so the shutter
    /// row keeps a balanced layout.
    private var retryButton: some View {
        Button {
        } label: {
            Image(systemName: "arrow.counterclockwise")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 24, height: 24)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .disabled(true)
        .opacity(0.35)
        .accessibilityLabel(NowayLocalized("Retry"))
    }

    private var recordButton: some View {
        ZStack {
            Circle()
                .stroke(.white.opacity(0.35), lineWidth: 3)
                .frame(width: 76, height: 76)

            // The shortest clip that survives review. The notch sits on the
            // ring at three seconds, so holding past it is visibly safe.
            Capsule()
                .fill(.white.opacity(0.8))
                .frame(width: 3, height: 8)
                .offset(y: -34)
                .rotationEffect(.degrees(360 * model.minimumProgress))
                .accessibilityHidden(true)

            if model.isRecording || model.phase == .finishing {
                // Leave a small gap on both sides of the notch so the arc never
                // touches it: it starts just past it and stops just short of it.
                let gap = 0.02
                Circle()
                    .trim(from: gap, to: max(gap, model.progress - gap))
                    .stroke(.white, style: StrokeStyle(lineWidth: 6, lineCap: .butt))
                    .rotationEffect(.degrees(-90 + 360 * model.minimumProgress))
                    .frame(width: 65, height: 65)
                    .animation(.linear(duration: 0.05), value: model.progress)

                Circle()
                    .fill(.red)
                    .frame(width: 54, height: 54)
                    .transition(.scale.combined(with: .opacity))
            } else {
                Circle()
                    .fill(.white)
                    .frame(width: 62, height: 62)
            }
        }
        .frame(width: 76, height: 76)
        .contentShape(Circle())
        .glassEffect(.regular, in: .circle)
        .onLongPressGesture(minimumDuration: 0, maximumDistance: 80) {
        } onPressingChanged: { pressing in
            guard model.setup == .ready else { return }
            if pressing {
                model.beginRecording()
            } else {
                model.endRecording()
            }
        }
        .opacity(model.setup == .ready ? 1 : 0.4)
        .accessibilityIdentifier("camera.record")
        .accessibilityElement()
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(NowayLocalized(recordAccessibilityLabel))
        .accessibilityAction {
            model.toggleRecording()
        }
        .accessibilityValue(model.isRecording ? Text(model.progress, format: .percent.precision(.fractionLength(0))) : Text(""))
    }

    private var recordAccessibilityLabel: String {
        if model.phase == .finishing { return "Stop recording" }
        if model.isRecording { return "Release to finish" }
        return "Hold for 5 sec"
    }

    private func save() {
        do {
            savedURL = try model.saveReviewedClip(into: destination())
        } catch {
            saveFailed = true
        }
    }
}

/// Live camera image. A `UIView` whose backing layer is the preview layer, so
/// the layer resizes with the view and no layout code is needed.
private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        override func layoutSubviews() {
            super.layoutSubviews()
            previewLayer.frame = bounds
            applyPortraitRotation()
        }

        /// The connection only exists once the session has an input, which can
        /// happen after this view is created, so the rotation is applied here
        /// whenever the layer (re)appears instead of once in `makeUIView`.
        func applyPortraitRotation() {
            guard let connection = previewLayer.connection,
                  connection.isVideoRotationAngleSupported(90),
                  connection.videoRotationAngle != 90 else { return }
            connection.videoRotationAngle = 90
        }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.applyPortraitRotation()
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        if view.previewLayer.session !== session {
            view.previewLayer.session = session
        }
        view.applyPortraitRotation()
    }
}

/// The take, played back, with the two decisions that matter.
private struct ClipReview: View {
    let url: URL
    let onRetake: () -> Void
    let onSave: () -> Void

    @State private var player: AVPlayer
    @State private var confirmRetake = false

    init(url: URL, onRetake: @escaping () -> Void, onSave: @escaping () -> Void) {
        self.url = url
        self.onRetake = onRetake
        self.onSave = onSave
        let player = AVPlayer(url: url)
        player.isMuted = true
        _player = State(initialValue: player)
    }

    var body: some View {
        ZStack {
            ClipPlayerSurface(player: player)
                .ignoresSafeArea()
                .onAppear {
                    player.play()
                }
                .task { await loopPlayback() }

            VStack {
                Spacer()

                HStack(spacing: 40) {
                    // Disabled once a take exists, so leaving is decided by
                    // Save or Retake. The header stays empty.
                    Button {} label: {
                        Image(systemName: "chevron.backward")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .disabled(true)

                    Button {
                        player.pause()
                        onSave()
                    } label: {
                        Image(systemName: "checkmark")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 40, height: 40)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .tint(.blue)
                    .accessibilityLabel(NowayLocalized("Save clip"))

                    Button {
                        player.pause()
                        confirmRetake = true
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel(NowayLocalized("Retake"))
                }
                .padding(.bottom, 4)
            }
        }
        .alert(NowayLocalized("You sure you want to retake the video?"), isPresented: $confirmRetake) {
            Button(NowayLocalized("Cancel"), role: .cancel) {
                player.play()
            }
            Button(NowayLocalized("Retake"), role: .destructive) {
                onRetake()
            }
        } message: {
            NowayText("The recorded clip will be discarded.")
        }
    }

    /// Keep the short take replaying until the user decides, so the preview
    /// always shows motion rather than a frozen last frame.
    private func loopPlayback() async {
        guard let item = player.currentItem else { return }
        for await _ in NotificationCenter.default.notifications(
            named: AVPlayerItem.didPlayToEndTimeNotification,
            object: item
        ) {
            await player.seek(to: .zero)
            player.play()
        }
    }
}

/// The recorded take, filling the screen. AVKit's `VideoPlayer` fits the movie
/// inside its frame, which leaves black bands above and below a portrait take;
/// this shows the same content edge to edge without its transport controls,
/// since the review screen has its own.
private struct ClipPlayerSurface: UIViewRepresentable {
    let player: AVPlayer

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> Surface {
        let surface = Surface()
        surface.backgroundColor = .black
        surface.playerLayer.videoGravity = .resizeAspectFill
        surface.playerLayer.player = player
        return surface
    }

    func updateUIView(_ surface: Surface, context: Context) {
        if surface.playerLayer.player !== player { surface.playerLayer.player = player }
    }

    static func dismantleUIView(_ surface: Surface, coordinator: ()) {
        surface.playerLayer.player = nil
    }
}

/// Denied and restricted are dead ends the user can only fix in Settings, so
/// say where. Undetermined resolves itself on first launch.
private struct CameraAccessMessage: View {
    let access: CameraAccessState

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill")
                .font(.largeTitle)
                .foregroundStyle(.secondary)

            Text(title)
                .font(.headline)
                .multilineTextAlignment(.center)

            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if access == .denied || access == .restricted,
               let settings = URL(string: UIApplication.openSettingsURLString) {
                Link(NowayLocalized("Open Settings"), destination: settings)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
            }
        }
        .padding(28)
    }

    private var title: String {
        switch access {
        case .authorized: NowayLocalized("Camera ready")
        case .notDetermined: NowayLocalized("Camera access")
        case .denied: NowayLocalized("Camera access denied")
        case .restricted: NowayLocalized("Camera unavailable")
        }
    }

    private var detail: String {
        switch access {
        case .authorized: ""
        case .notDetermined: NowayLocalized("Allow camera access to record a clip.")
        case .denied: NowayLocalized("Allow camera access in Settings to record a clip.")
        case .restricted: NowayLocalized("Camera use is restricted on this device.")
        }
    }
}
#endif
