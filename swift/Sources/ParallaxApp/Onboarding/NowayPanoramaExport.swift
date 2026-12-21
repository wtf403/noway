import AVFoundation

/// Copy the source's compressed video samples. No RGB conversion, second
/// decoder, microphone, or encoder competes with the interactive preview.
enum NowayPanoramaExport {
    static let loopStart = CMTime(seconds: 15, preferredTimescale: 600)

    static func write(source: URL, start: CMTime, duration: CMTime, to destination: URL) async throws {
        let asset = AVURLAsset(url: source, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let composition = AVMutableComposition()
        guard let video = try await asset.loadTracks(withMediaType: .video).first,
              let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw AVError(.noSourceTrack) }
        let end = try await video.load(.timeRange).end
        guard start >= loopStart, start <= end, duration > .zero, duration <= end - loopStart else {
            throw AVError(.invalidSourceMedia)
        }
        let first = min(duration, end - start)
        if first > .zero {
            try track.insertTimeRange(CMTimeRange(start: start, duration: first), of: video, at: .zero)
        }
        if first < duration {
            try track.insertTimeRange(CMTimeRange(start: loopStart, duration: duration - first), of: video, at: first)
        }
        guard let session = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)
        else { throw AVError(.exportFailed) }
        try Task.checkCancellation()
        try await session.export(to: destination, as: .mp4)
        try Task.checkCancellation()
    }
}
