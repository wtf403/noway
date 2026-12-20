import Foundation

/// Manifest for one authored, frame-locked depth video.
///
/// The depth track stores relative inverse depth as full-range 10-bit HEVC luma.
/// A value of 1023 is the near edge of the authored relief and 0 the far edge.
/// The units are deliberately relative: nothing here claims a metric camera.
public struct DepthTrackManifest: Codable, Equatable, Sendable {
    public var version: Int
    public var title: String
    public var fps: Double
    public var duration: Double
    public var width: Int
    public var height: Int
    public var frameCount: Int
    public var depth: String
    public var depthCodec: String
    public var depthEncoding: String
    public var depthBits: Int
    public var depthScaling: String
    public var colorRange: String
    public var source: String
    public var sourceDuration: Double
    public var nearMeters: Float
    public var farMeters: Float
    public var referenceDistance: Float
    public var maxOffset: Float
    public var metricCalibration: Bool
    public var depthModel: String
    /// `streaming`, `offline`, `per-frame`, or `mock`. Optional so older
    /// manifest readers can still load tracks that predate this field.
    public var depthMode: String?
    /// Optional V2 streams. They are all present together: an untouched source
    /// colour stream, its recovered background and matte, plus matching depth.
    public var foregroundAlpha: String?
    public var background: String?
    public var backgroundDepth: String?
    public var sourceSHA256: String
    public var depthRangeLow: Double
    public var depthRangeHigh: Double

    public init(
        version: Int = 1,
        title: String,
        fps: Double,
        duration: Double,
        width: Int,
        height: Int,
        frameCount: Int,
        depth: String = "depth.mp4",
        depthCodec: String = "hevc_main10_lossless",
        depthEncoding: String = "uint10_luma_inverse_normalized",
        depthBits: Int = 10,
        depthScaling: String = "luma/1023",
        colorRange: String = "pc",
        source: String = "source.mp4",
        sourceDuration: Double,
        nearMeters: Float = 0.025,
        farMeters: Float = 0.18,
        referenceDistance: Float = 0.4,
        maxOffset: Float = 0.02,
        metricCalibration: Bool = false,
        depthModel: String,
        depthMode: String? = nil,
        foregroundAlpha: String? = nil,
        background: String? = nil,
        backgroundDepth: String? = nil,
        sourceSHA256: String,
        depthRangeLow: Double,
        depthRangeHigh: Double
    ) {
        self.version = version
        self.title = title
        self.fps = fps
        self.duration = duration
        self.width = width
        self.height = height
        self.frameCount = frameCount
        self.depth = depth
        self.depthCodec = depthCodec
        self.depthEncoding = depthEncoding
        self.depthBits = depthBits
        self.depthScaling = depthScaling
        self.colorRange = colorRange
        self.source = source
        self.sourceDuration = sourceDuration
        self.nearMeters = nearMeters
        self.farMeters = farMeters
        self.referenceDistance = referenceDistance
        self.maxOffset = maxOffset
        self.metricCalibration = metricCalibration
        self.depthModel = depthModel
        self.depthMode = depthMode
        self.foregroundAlpha = foregroundAlpha
        self.background = background
        self.backgroundDepth = backgroundDepth
        self.sourceSHA256 = sourceSHA256
        self.depthRangeLow = depthRangeLow
        self.depthRangeHigh = depthRangeHigh
    }

    public static func load(from url: URL) throws -> DepthTrackManifest {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(Self.self, from: data)
    }

    /// Reject a manifest that the renderer would interpret differently from the
    /// authoring pipeline. File existence is checked separately by the caller so
    /// this remains usable with security-scoped or test URLs.
    public func validate() throws {
        guard version == 1 else { throw DepthTrackError.unsupportedVersion(version) }
        guard width > 1, height > 1 else { throw DepthTrackError.invalidGeometry }
        guard frameCount > 0 else { throw DepthTrackError.invalidFrameCount }
        guard fps.isFinite, fps > 0, duration.isFinite, duration > 0 else {
            throw DepthTrackError.invalidClock
        }
        let expectedDuration = Double(frameCount) / fps
        guard abs(duration - expectedDuration) <= max(1 / fps, 0.01) else {
            throw DepthTrackError.invalidClock
        }
        // Playback uses one clock for colour and depth. A manifest that describes
        // only part of its copied source would leave the colour stream running
        // without matching depth, so reject it before opening either decoder.
        guard sourceDuration.isFinite,
              abs(sourceDuration - duration) <= max(2 / fps, 0.02) + 1e-6 else {
            throw DepthTrackError.invalidClock
        }
        guard depthCodec == "hevc_main10_lossless",
              depthEncoding == "uint10_luma_inverse_normalized",
              depthBits == 10,
              depthScaling == "luma/1023",
              colorRange == "pc" else {
            throw DepthTrackError.invalidEncoding
        }
        guard nearMeters.isFinite, farMeters.isFinite, referenceDistance.isFinite,
              nearMeters > 0, farMeters > nearMeters, referenceDistance > 0 else {
            throw DepthTrackError.invalidGeometry
        }
        guard maxOffset.isFinite, maxOffset > 0, maxOffset <= 0.1 else {
            throw DepthTrackError.invalidGeometry
        }
        guard !metricCalibration else { throw DepthTrackError.metricClaim }
        guard !depth.isEmpty, !source.isEmpty, !depthModel.isEmpty, !sourceSHA256.isEmpty else {
            throw DepthTrackError.incompleteManifest
        }
        let layerFiles = [foregroundAlpha, background, backgroundDepth]
        let absent = layerFiles.allSatisfy { $0 == nil }
        let complete = layerFiles.allSatisfy { !($0 ?? "").isEmpty }
        guard absent || complete else { throw DepthTrackError.incompleteManifest }
        guard depthRangeLow.isFinite, depthRangeHigh.isFinite, depthRangeHigh > depthRangeLow else {
            throw DepthTrackError.invalidGeometry
        }
    }

    public var hasBackgroundLayers: Bool {
        foregroundAlpha != nil && background != nil && backgroundDepth != nil
    }
}

public enum DepthTrackError: Error, Equatable, Sendable {
    case unsupportedVersion(Int)
    case invalidGeometry
    case invalidFrameCount
    case invalidClock
    case invalidEncoding
    case metricClaim
    case incompleteManifest
    case missingFile(String)
}

extension DepthTrackError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion(let version):
            "Depth track version \(version) is not supported."
        case .invalidGeometry:
            "The depth track has invalid geometry or depth bounds."
        case .invalidFrameCount:
            "The depth track has no frames."
        case .invalidClock:
            "The depth track frame clock is inconsistent."
        case .invalidEncoding:
            "The depth track is not lossless 10-bit inverse depth."
        case .metricClaim:
            "The relative depth track incorrectly claims metric calibration."
        case .incompleteManifest:
            "The depth track manifest is incomplete."
        case .missingFile(let name):
            "The depth track is missing \(name)."
        }
    }
}
