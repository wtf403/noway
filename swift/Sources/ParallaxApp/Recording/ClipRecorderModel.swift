#if os(iOS)
@preconcurrency import AVFoundation
import Combine
import os
import Foundation
import ParallaxKit
import UIKit

/// Drives the short-clip recorder: camera session, five-second recording, and
/// moving the finished movie into the clip library.
///
/// The capture session is configured and started on a private serial queue,
/// because `startRunning()` blocks. The queue is the only writer, and the
/// preview layer reads the session on the main thread the way AVFoundation
/// intends. Timing, clamping, and save decisions live in ParallaxKit and are
/// unit-tested there; this type only wires them to the camera.
@MainActor
final class ClipRecorderModel: NSObject, ObservableObject {

    /// What the screen should show.
    enum Phase: Equatable {
        case idle
        case recording
        /// The movie output stopped; the file is being checked.
        case finishing
        /// A usable clip waiting for retake or save.
        case reviewing(URL)
    }

    enum Setup: Equatable {
        case checking
        case ready
        case noCamera
    }

    enum SaveError: LocalizedError {
        case nothingToSave

        var errorDescription: String? {
            switch self {
            case .nothingToSave: "There is no recorded clip to save."
            }
        }
    }

    let timing = ClipRecordingTiming.standard

    @Published private(set) var access: CameraAccessState = .notDetermined
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var setup: Setup = .checking
    @Published private(set) var lastError: String?
    /// Counts discarded takes, so the screen can buzz once per discard.
    @Published private(set) var discardedCount = 0

    /// Shared with the preview layer. AVFoundation objects are not Sendable,
    /// hence the explicit unsafe opt-out; the session queue above serialises
    /// configuration and running.
    nonisolated(unsafe) let session = AVCaptureSession()
    nonisolated(unsafe) private let movieOutput = AVCaptureMovieFileOutput()
    nonisolated private let sessionQueue = DispatchQueue(label: "com.wtf403.parallax.clip-recorder")

    private var countdownTask: Task<Void, Never>?
    private var started = false
    /// The file the movie output is currently writing, so an interrupted
    /// recording can be cleaned up even if the delegate never fires.
    private var activeRecordingURL: URL?
    /// True between `stopRecording()` and the delegate's finish callback.
    private var awaitingFinish = false
    /// Set when the screen is going away, so a late finish is discarded
    /// instead of surfacing a review on a dismissed screen.
    private var isStopping = false
    /// Mirrors the capture session's running state on the main actor, so a
    /// recording is never requested from a stopped session.
    private var sessionRunning = false
    /// Resets a stuck "finishing" phase if AVFoundation never reports a finish.
    private var finishWatchdog: Task<Void, Never>?
    private var lifecycleTasks: [Task<Void, Never>] = []

    // Key by the actual original URL: a late start callback cannot date a retake.
    nonisolated private let recordingStart = OSAllocatedUnfairLock(initialState: [URL: String]())

    override init() { super.init() }

    var isRecording: Bool { phase == .recording }
    var progress: Double { timing.progress(at: elapsed) }
    var minimumProgress: Double { timing.progress(at: timing.minimum) }

    // MARK: - Lifecycle

    /// Ask for camera access when needed and start the session.
    func start() async {
        if started {
            // Reappearing on the same model after a dismissal: resume cleanly.
            isStopping = false
            observeLifecycle()
            if access.canCapture { await startSession() }
            return
        }
        started = true
        isStopping = false
        observeLifecycle()
        await refreshAccess(requesting: true)
        // `stop()` may have run while the permission prompt was up.
        guard !isStopping else { return }
        if access.canCapture { await startSession() }
    }

    /// Called when the screen is going away.
    func stop() {
        countdownTask?.cancel()
        countdownTask = nil
        finishWatchdog?.cancel()
        finishWatchdog = nil
        isStopping = true
        sessionRunning = false
        lifecycleTasks.forEach { $0.cancel() }
        lifecycleTasks = []
        if movieOutput.isRecording { movieOutput.stopRecording() }
        setTorch(false)
        let session = self.session
        sessionQueue.async {
            if session.isRunning { session.stopRunning() }
        }
    }

    // MARK: - Prewarm

    /// Prepares the camera while the person pulls the gallery open, so the
    /// reveal leads into a live preview instead of a cold start. It never asks
    /// for permission and never records: without access it does nothing, and
    /// the recorder's own `start()` still requests access once it is shown.
    func prewarm() async {
        guard !isStopping else { return }
        await refreshAccess(requesting: false)
        guard !isStopping, access.canCapture else { return }
        await startSession()
    }

    /// Foreground/background handling. A recording cannot continue while the app
    /// is suspended, so finish it and return to idle instead of stranding the
    /// user on a dead "recording" screen when they come back. The session is
    /// restarted on return so the preview is live again.
    private func observeLifecycle() {
        lifecycleTasks.forEach { $0.cancel() }
        let center = NotificationCenter.default
        lifecycleTasks = [
            Task { [weak self] in
                for await _ in center.notifications(named: UIApplication.didEnterBackgroundNotification) {
                    guard let self else { return }
                    self.handleEnteringBackground()
                }
            },
            Task { [weak self] in
                for await _ in center.notifications(named: UIApplication.didBecomeActiveNotification) {
                    guard let self else { return }
                    self.handleBecomingActive()
                }
            },
        ]
    }

    private func handleBecomingActive() {
        guard started, !isStopping else { return }
        if case .reviewing = phase { return }
        if access.canCapture {
            resumeSession()
        } else {
            // The user may have granted access in Settings while away.
            Task {
                await refreshAccess(requesting: false)
                if access.canCapture { await startSession() }
            }
        }
    }

    private func handleEnteringBackground() {
        switch phase {
        case .recording, .finishing:
            abandonRecording(message: "Recording stopped when the app left the foreground.")
        case .reviewing:
            // Backing out of a take must not lose it silently, so keep it for
            // review after returning; only the preview is paused here.
            break
        case .idle:
            break
        }
        pauseSession()
    }

    private func abandonRecording(message: String) {
        countdownTask?.cancel()
        countdownTask = nil
        awaitingFinish = false
        let url = activeRecordingURL
        activeRecordingURL = nil
        if movieOutput.isRecording { movieOutput.stopRecording() }
        setTorch(false)
        if case .reviewing(let pending) = phase { try? FileManager.default.removeItem(at: pending) }
        // Remove the active file after the output has stopped writing to it.
        if let url {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        resetToIdle()
        lastError = message
    }

    private func resetToIdle() {
        phase = .idle
        elapsed = 0
    }

    /// Turn the torch off on the capture queue, ignoring "already off" errors.
    private func setTorch(_ on: Bool) {
        let session = self.session
        sessionQueue.async {
            guard let device = session.inputs
                .compactMap({ ($0 as? AVCaptureDeviceInput)?.device })
                .first(where: { $0.hasTorch }) else { return }
            guard (try? device.lockForConfiguration()) != nil else { return }
            device.torchMode = on ? .on : .off
            device.unlockForConfiguration()
        }
    }

    private func refreshAccess(requesting: Bool) async {
        var state = CameraAccessState(
            authorizationStatus: Int(AVCaptureDevice.authorizationStatus(for: .video).rawValue)
        )
        if requesting, state.needsRequest {
            _ = await AVCaptureDevice.requestAccess(for: .video)
            state = CameraAccessState(
                authorizationStatus: Int(AVCaptureDevice.authorizationStatus(for: .video).rawValue)
            )
        }
        access = state
    }

    private func startSession() async {
        // Never queue a hardware start for a dismissed screen; the session
        // queue could otherwise restart the camera after `stop()`.
        guard !isStopping else { return }
        let session = self.session
        let output = self.movieOutput
        let available = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            sessionQueue.async {
                Self.configure(session: session, output: output)
                // Ready means the movie output with a video connection is in
                // place and the session actually runs; an input alone is not
                // enough (output addition can fail after the input lands).
                let available = session.inputs.contains(where: { $0 is AVCaptureDeviceInput })
                    && session.outputs.contains(output)
                    && output.connection(with: .video) != nil
                if available && !session.isRunning {
                    session.startRunning()
                }
                continuation.resume(returning: available && session.isRunning)
            }
        }
        // The screen may have gone away while the session was starting.
        guard !isStopping else {
            sessionRunning = false
            return
        }
        setup = available ? .ready : .noCamera
        sessionRunning = available
    }

    /// Retry a failed setup, e.g. after the camera was busy. Re-reads access
    /// first so a permission change made in Settings is picked up too.
    func retrySetup() async {
        guard !isStopping else { return }
        setup = .checking
        await refreshAccess(requesting: false)
        guard !isStopping, access.canCapture else { return }
        await startSession()
    }

    /// Build the back-camera video session once. No audio input is added, so the
    /// clip needs no microphone permission.
    nonisolated private static func configure(
        session: AVCaptureSession,
        output: AVCaptureMovieFileOutput
    ) {
        // Repair a partial session: a previous attempt can leave an input
        // without the movie output, so check each piece instead of bailing on
        // any existing input.
        if session.inputs.contains(where: { $0 is AVCaptureDeviceInput }),
           session.outputs.contains(output),
           output.connection(with: .video) != nil {
            return
        }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .high

        if !session.outputs.contains(output) {
            if session.canAddOutput(output) {
                session.addOutput(output)
            } else if let input = session.inputs.first(where: { $0 is AVCaptureDeviceInput }) {
                // Roll back the lone input so the next retry starts clean.
                session.removeInput(input)
            }
            guard session.outputs.contains(output) else { return }
        }

        if !session.inputs.contains(where: { $0 is AVCaptureDeviceInput }) {
            guard let device = AVCaptureDevice.default(
                    .builtInWideAngleCamera, for: .video, position: .back),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else { return }
            session.addInput(input)
        }

        // The app is portrait-only, so both the preview and the movie file need
        // a 90° rotation from the back camera's sensor orientation.
        if let connection = output.connection(with: .video),
           connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
    }

    // MARK: - Recording

    /// Begins a take when the shutter is pressed.
    func beginRecording() {
        guard phase == .idle else { return }
        startRecording()
    }

    /// Finishes the take when the shutter is released.
    func endRecording() {
        guard phase == .recording else { return }
        stopRecording()
    }

    /// Accessibility equivalent of holding and releasing the shutter.
    func toggleRecording() {
        switch phase {
        case .idle: startRecording()
        case .recording: stopRecording()
        case .finishing, .reviewing: break
        }
    }

    private func startRecording() {
        guard access.canCapture, setup == .ready, sessionRunning,
              !movieOutput.isRecording, !isStopping else { return }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mov")
        try? FileManager.default.removeItem(at: url)

        // The output stops itself at the limit; the countdown below is the
        // visible ring and a second line of defence.
        movieOutput.maxRecordedDuration = CMTime(seconds: timing.maximum, preferredTimescale: 600)
        recordingStart.withLock { $0.removeAll() }
        activeRecordingURL = url
        awaitingFinish = false
        movieOutput.startRecording(to: url, recordingDelegate: self)

        lastError = nil
        elapsed = 0
        phase = .recording
        startCountdown()
    }

    func stopRecording() {
        guard phase == .recording, !awaitingFinish else { return }
        phase = .finishing
        awaitingFinish = true
        countdownTask?.cancel()
        countdownTask = nil
        if movieOutput.isRecording { movieOutput.stopRecording() }
        setTorch(false)
        startFinishWatchdog()
    }

    /// The delegate normally fires within a moment of `stopRecording()`. If it
    /// does not, return to idle instead of leaving the screen stuck.
    private func startFinishWatchdog() {
        finishWatchdog?.cancel()
        finishWatchdog = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, self.phase == .finishing else { return }
            self.awaitingFinish = false
            self.activeRecordingURL = nil
            self.lastError = "Recording could not be finalized."
            self.resetToIdle()
        }
    }

    private func startCountdown() {
        countdownTask?.cancel()
        countdownTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, self.phase == .recording else { return }
                let elapsed = self.movieOutput.recordedDuration.seconds
                self.elapsed = self.timing.clamped(elapsed)
                if elapsed >= self.timing.maximum {
                    self.stopRecording()
                    return
                }
            }
        }
    }

    private func finishRecording(at url: URL, error: Error?) async {
        countdownTask?.cancel()
        countdownTask = nil
        finishWatchdog?.cancel()
        finishWatchdog = nil
        // A finish that arrives after the app abandoned the take must not
        // resurrect it into review.
        let wasAbandoned = isStopping || phase == .idle
            || (awaitingFinish == false && activeRecordingURL != url)
        awaitingFinish = false
        if activeRecordingURL == url { activeRecordingURL = nil }
        if wasAbandoned {
            try? FileManager.default.removeItem(at: url)
            return
        }
        setTorch(false)

        // A recording stopped at the duration limit can still report an error
        // while the file is complete; AVFoundation marks that case in userInfo.
        let succeeded = error == nil
            || ((error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? false)
        guard succeeded else {
            try? FileManager.default.removeItem(at: url)
            lastError = error?.localizedDescription ?? "Recording failed."
            resetToIdle()
            return
        }

        let duration = await Self.duration(of: url)
        let size = Self.fileSize(at: url)
        switch RecordedClipValidator.decision(duration: duration, fileSize: size) {
        case .keep:
            phase = .reviewing(url)
            pauseSession()
        case .discard(let reason):
            try? FileManager.default.removeItem(at: url)
            lastError = switch reason {
            case .emptyFile: "The clip came out empty."
            case .tooShort: "Clip discarded. Hold for at least \(Int(timing.minimum)) seconds."
            }
            discardedCount += 1
            resetToIdle()
        }
    }

    // MARK: - Review

    func retake() {
        guard case .reviewing(let url) = phase else { return }
        try? FileManager.default.removeItem(at: url)
        resetToIdle()
        resumeSession()
    }

    /// Drop a reviewed-but-unsaved take, e.g. when the screen is dismissed.
    func discardUnsavedClip() {
        guard case .reviewing(let url) = phase else { return }
        try? FileManager.default.removeItem(at: url)
        resetToIdle()
        resumeSession()
    }

    /// Save only in the verified account's recording directory, decided on
    /// the main actor by the pinned store immediately before this move.
    @discardableResult
    func saveReviewedClip(into directory: URL) throws -> URL {
        guard case .reviewing(let url) = phase else { throw SaveError.nothingToSave }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let base = RecordedClipNaming.fileStem(date: .now)
        let name = RecordedClipNaming.uniqueFileName(base: base) { candidate in
            FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate).path)
        }
        let destination = directory.appendingPathComponent(name)
        try FileManager.default.moveItem(at: url, to: destination)
        if let timestamp = recordingStart.withLock({ $0.removeValue(forKey: url) }) {
            NowayOriginalCaptureDate.mark(destination, timestamp: timestamp)
        }
        resetToIdle()
        return destination
    }

    private func pauseSession() {
        sessionRunning = false
        let session = self.session
        sessionQueue.async {
            if session.isRunning { session.stopRunning() }
        }
        setTorch(false)
    }

    private func resumeSession() {
        // If the session never got an input (e.g. the camera was busy), running
        // it does nothing and the preview stays black; reconfigure instead.
        if setup != .ready {
            Task { await startSession() }
            return
        }
        let session = self.session
        sessionQueue.async { [weak self] in
            let running: Bool
            if session.isRunning {
                running = true
            } else {
                session.startRunning()
                running = session.isRunning
            }
            Task { @MainActor [weak self] in self?.sessionRunning = running }
        }
    }

    // MARK: - Helpers

    nonisolated private static func duration(of url: URL) async -> TimeInterval {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration) else { return 0 }
        return duration.seconds.isFinite ? duration.seconds : 0
    }

    nonisolated private static func fileSize(at url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? NSNumber)?.int64Value ?? 0
    }
}

extension ClipRecorderModel: AVCaptureFileOutputRecordingDelegate {
    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        let timestamp = NowayOriginalCaptureDate.timestamp(at: .now, in: .current)
        recordingStart.withLock { $0[fileURL] = timestamp }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        Task { @MainActor in
            await self.finishRecording(at: outputFileURL, error: error)
        }
    }
}
#endif
