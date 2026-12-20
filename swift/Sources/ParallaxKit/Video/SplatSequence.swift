import Foundation

/// A timed sequence of OpenCV-coordinate, back-to-front sorted Gaussian frames.
public struct SplatSequence: Codable, Sendable {
    public struct Frame: Codable, Sendable {
        public let file: String
        public let time: Double
    }
    public let version: Int
    public let title: String
    public let fps: Double
    public let duration: Double
    public let width: Int
    public let height: Int
    public let focalLength: Double
    public let format: String
    public let coordinateSystem: String
    public let video: String
    public let frames: [Frame]

    public static func load(from directory: URL) throws -> Self {
        let sequence = try JSONDecoder().decode(Self.self, from: Data(contentsOf: directory.appendingPathComponent("sequence.json")))
        guard sequence.version == 1, sequence.format == "splat32", sequence.coordinateSystem == "opencv",
              sequence.fps.isFinite, sequence.fps > 0,
              sequence.duration.isFinite, sequence.duration > 0,
              sequence.focalLength.isFinite, sequence.focalLength > 0,
              sequence.width > 0, sequence.height > 0, !sequence.frames.isEmpty,
              safeFilename(sequence.video) else { throw SequenceError.invalidManifest }
        var previous = -Double.infinity
        for frame in sequence.frames {
            guard safeFilename(frame.file), frame.time.isFinite, frame.time >= 0,
                  frame.time > previous, frame.time < sequence.duration else {
                throw SequenceError.invalidManifest
            }
            previous = frame.time
        }
        guard sequence.frames[0].time == 0 else { throw SequenceError.invalidManifest }
        return sequence
    }

    public func frameIndex(at time: Double) -> Int {
        guard time.isFinite else { return 0 }
        let t = max(0, time).truncatingRemainder(dividingBy: duration)
        var low = 0, high = frames.count
        while low < high {
            let mid = (low + high) / 2
            if frames[mid].time <= t { low = mid + 1 } else { high = mid }
        }
        return max(0, low - 1)
    }

    /// Screen-space dissolve timing. Independently reconstructed clouds have no point correspondence.
    /// Hold the last frame at a loop boundary instead of dissolving across a possible cut.
    public func frameBlend(at time: Double) -> (current: Int, next: Int, fraction: Float) {
        let index = frameIndex(at: time)
        guard time.isFinite, index + 1 < frames.count else { return (index, index, 0) }
        let local = max(0, time).truncatingRemainder(dividingBy: duration)
        let interval = frames[index + 1].time - frames[index].time
        let fraction = Float(min(1, max(0, (local - frames[index].time) / interval)))
        return (index, index + 1, fraction)
    }

    private static func safeFilename(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && !value.contains("/") && !value.contains("\\")
    }

    public enum SequenceError: LocalizedError {
        case invalidManifest
        public var errorDescription: String? { "This splat sequence has invalid timing, camera data or frame paths." }
    }
}
