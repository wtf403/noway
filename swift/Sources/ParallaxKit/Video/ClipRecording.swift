import Foundation

/// Camera authorization as the recorder cares about it.
///
/// The raw integer is `AVAuthorizationStatus.rawValue`, so this type stays free of
/// AVFoundation and is testable on any platform. The app maps its
/// `AVCaptureDevice.authorizationStatus(for: .video)` through
/// `init(authorizationStatus:)`.
public enum CameraAccessState: String, Sendable, Equatable, CaseIterable {
    case notDetermined
    case restricted
    case denied
    case authorized

    public init(authorizationStatus raw: Int) {
        switch raw {
        case 1: self = .restricted
        case 2: self = .denied
        case 3: self = .authorized
        default: self = .notDetermined
        }
    }

    public var canCapture: Bool { self == .authorized }
    public var needsRequest: Bool { self == .notDetermined }
}

/// Timing rules for a short parallax-source clip.
///
/// A clip is deliberately brief: the phone stays still while the object moves
/// slightly, and five seconds is enough motion to drive the parallax without
/// asking the traveller to hold an awkward pose for long.
public struct ClipRecordingTiming: Sendable, Equatable {
    public static let standardMaximum: TimeInterval = 5
    public static let standardMinimum: TimeInterval = 3
    public static let standard = ClipRecordingTiming()

    public let maximum: TimeInterval
    public let minimum: TimeInterval

    public init(
        maximum: TimeInterval = ClipRecordingTiming.standardMaximum,
        minimum: TimeInterval = ClipRecordingTiming.standardMinimum
    ) {
        self.maximum = maximum.isFinite && maximum > 0 ? maximum : 0
        self.minimum = min(max(minimum.isFinite ? minimum : 0, 0), self.maximum)
    }

    /// Clamp a measured duration into the range the recorder accepts.
    ///
    /// A non-finite measurement is treated as no time at all rather than letting
    /// `NaN` slip through every comparison.
    public func clamped(_ duration: TimeInterval) -> TimeInterval {
        guard !duration.isNaN else { return 0 }
        return min(max(duration, 0), maximum)
    }

    /// Time left before the automatic stop, never negative.
    public func remaining(at elapsed: TimeInterval) -> TimeInterval {
        maximum - clamped(elapsed)
    }

    /// Fraction of the countdown ring that is filled, 0...1.
    public func progress(at elapsed: TimeInterval) -> Double {
        guard maximum > 0 else { return 1 }
        return min(max(clamped(elapsed) / maximum, 0), 1)
    }

    /// Whole seconds left for the minimal countdown label, or nil once finished.
    public func countdownLabel(at elapsed: TimeInterval) -> String? {
        let remaining = remaining(at: elapsed)
        guard remaining > 0 else { return nil }
        return String(Int(remaining.rounded(.up)))
    }
}

/// Decides when the gallery's upward pull has gone far enough to open the
/// camera.
///
/// The threshold is half the visible screen: the pull commits where the person
/// already feels they are dragging the camera onto the screen, not at a hidden
/// point past it. A small hysteresis keeps a finger resting on the line from
/// retriggering the commit haptic on every wobble.
public struct CameraPullDecision: Sendable, Equatable {
    /// Finger travel, in points, needed to commit.
    public let commitDistance: CGFloat
    /// How far back below the threshold the finger must go to disarm.
    public let hysteresis: CGFloat

    /// True while the current pull is past the threshold and committed.
    public private(set) var committed = false

    public init(screenHeight: CGFloat, hysteresis: CGFloat = 12) {
        let height = screenHeight.isFinite && screenHeight > 0 ? screenHeight : 0
        self.commitDistance = max(height / 2, 1)
        self.hysteresis = max(hysteresis, 0)
    }

    /// Folds in the finger's upward travel (positive points).
    ///
    /// Returns `true` exactly once per crossing: on the update that first
    /// reaches the threshold it arms, and it stays silent until the finger
    /// falls back below the threshold minus the hysteresis and crosses again.
    public mutating func update(pull: CGFloat) -> Bool {
        let distance = pull.isFinite ? max(pull, 0) : 0
        if distance >= commitDistance {
            guard !committed else { return false }
            committed = true
            return true
        }
        if distance < commitDistance - hysteresis {
            committed = false
        }
        return false
    }

    /// Clears the state for the next pull.
    public mutating func reset() {
        committed = false
    }
}

/// Why a finished recording is thrown away instead of shown for review.
public enum RecordedClipDiscardReason: Equatable, Sendable {
    case emptyFile
    case tooShort(TimeInterval)
}

public enum RecordedClipDecision: Equatable, Sendable {
    case keep
    case discard(RecordedClipDiscardReason)
}

/// Decides whether a finished recording is worth keeping.
///
/// A zero-byte file usually means the writer never started, and a clip shorter
/// than the minimum has too little motion to be parallax source material.
public enum RecordedClipValidator {
    public static func decision(
        duration: TimeInterval,
        fileSize: Int64,
        minimumDuration: TimeInterval = ClipRecordingTiming.standardMinimum
    ) -> RecordedClipDecision {
        guard fileSize > 0 else { return .discard(.emptyFile) }
        let measured = duration.isFinite ? max(duration, 0) : 0
        guard measured >= minimumDuration else { return .discard(.tooShort(measured)) }
        return .keep
    }
}

/// Names for recorded clips.
///
/// The stem is a sortable timestamp, so recordings line up chronologically in the
/// library, and a collision gets a numeric suffix rather than overwriting.
public enum RecordedClipNaming {
    public static let defaultFileExtension = "mov"

    public static func fileStem(
        date: Date,
        timeZone: TimeZone = .current,
        calendar: Calendar = .current
    ) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "clip-" + formatter.string(from: date)
    }

    /// First unused name of the form `base.ext`, `base-2.ext`, `base-3.ext`...
    public static func uniqueFileName(
        base: String,
        fileExtension: String = RecordedClipNaming.defaultFileExtension,
        exists: (String) -> Bool
    ) -> String {
        let stem = base.isEmpty ? "clip" : base
        let suffix = fileExtension.hasPrefix(".")
            ? String(fileExtension.dropFirst())
            : fileExtension

        func name(_ index: Int) -> String {
            let numbered = index <= 1 ? stem : "\(stem)-\(index)"
            return suffix.isEmpty ? numbered : "\(numbered).\(suffix)"
        }

        var index = 1
        while exists(name(index)) { index += 1 }
        return name(index)
    }
}
