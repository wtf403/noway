#if os(iOS)
import AVFoundation
import Combine
import ParallaxKit
import UIKit

/// Records the complete equirectangular sphere, never screen chrome.
@MainActor
final class NowayPanoramaRecorder: NSObject, ObservableObject {
    @Published private(set) var phase: ClipRecorderModel.Phase = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var lastError: String?
    @Published private(set) var isReady = false
    /// Counts discarded takes, so the screen can buzz once per discard.
    @Published private(set) var discardedCount = 0
    let timing = ClipRecordingTiming.standard
    var isRecording: Bool { phase == .recording }
    var progress: Double { timing.progress(at: elapsed) }
    var minimumProgress: Double { timing.progress(at: timing.minimum) }

    private weak var player: AVPlayer?
    private var source: URL?
    private var displayLink: CADisplayLink?
    private var start = CMTime.zero
    private var requestedStop = false
    private var exportTask: Task<Void, Never>?

    func attach(player: AVPlayer, source: URL, ready: Bool) {
        if self.player !== player {
            interrupt()
            self.player = player
            self.source = source
        }
        if isReady != ready { isReady = ready }
    }

    func setActive(_ active: Bool) {
        if !active {
            isReady = false
            interrupt()
        }
    }

    func toggleRecording() { isRecording ? endRecording() : beginRecording() }

    func beginRecording() {
        guard isReady, phase == .idle, let player else { return }
        let time = player.currentTime()
        guard time.isNumeric else { return }
        start = max(NowayPanoramaExport.loopStart, time)
        lastError = nil
        elapsed = 0
        requestedStop = false
        phase = .recording
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFramesPerSecond = 30
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    func endRecording() {
        guard isRecording else { return }
        // Releasing before the minimum keeps no take at all: say so and buzz
        // instead of exporting a clip that review would only throw away.
        guard elapsed >= timing.minimum else {
            interrupt()
            lastError = "Clip discarded. Hold for at least \(Int(timing.minimum)) seconds."
            discardedCount += 1
            return
        }
        requestedStop = true
        tick()
    }

    @objc private func tick() {
        guard isRecording, let player, let source else { return }
        let current = player.currentTime()
        guard current.isNumeric else { return }
        var delta = current - start
        if delta < .zero {
            guard let end = player.currentItem?.duration, end.isNumeric else { return }
            delta = end - start + current - NowayPanoramaExport.loopStart
        }
        elapsed = timing.clamped(delta.seconds)
        guard elapsed >= timing.maximum || (requestedStop && elapsed >= timing.minimum) else { return }
        displayLink?.invalidate()
        displayLink = nil
        phase = .finishing
        let duration = CMTime(seconds: elapsed, preferredTimescale: 600)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("noway-panorama-\(UUID().uuidString).mp4")
        exportTask = Task { [weak self, start] in
            do {
                try await NowayPanoramaExport.write(source: source, start: start, duration: duration, to: url)
                guard let self, !Task.isCancelled else { throw CancellationError() }
                self.exportTask = nil
                self.phase = .reviewing(url)
            } catch {
                try? FileManager.default.removeItem(at: url)
                guard let self, !Task.isCancelled else { return }
                self.interrupt()
                self.lastError = error.localizedDescription
            }
        }
    }

    func retake() { discardUnsavedClip() }

    func discardUnsavedClip() {
        guard case .reviewing(let url) = phase else { return }
        try? FileManager.default.removeItem(at: url)
        phase = .idle
        elapsed = 0
        lastError = nil
    }

    @discardableResult
    func saveReviewedClip(into directory: URL) throws -> URL {
        guard case .reviewing(let url) = phase else { throw CaptureError.nothingToSave }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let base = RecordedClipNaming.fileStem(date: .now)
        let name = RecordedClipNaming.uniqueFileName(base: base) { candidate in
            FileManager.default.fileExists(atPath: directory.appendingPathComponent(candidate).path)
        }
        let destination = directory.appendingPathComponent(name)
        try FileManager.default.moveItem(at: url, to: destination)
        phase = .idle
        elapsed = 0
        return destination
    }

    func stop() {
        isReady = false
        interrupt()
        discardUnsavedClip()
        player = nil
        source = nil
    }

    private func interrupt() {
        guard phase == .recording || phase == .finishing else { return }
        displayLink?.invalidate()
        displayLink = nil
        exportTask?.cancel()
        exportTask = nil
        phase = .idle
        elapsed = 0
    }

    private enum CaptureError: LocalizedError {
        case nothingToSave
        var errorDescription: String? { "There is no recorded clip to save." }
    }
}
#endif
