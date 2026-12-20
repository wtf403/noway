#if os(iOS) && !targetEnvironment(simulator)
import Foundation
import simd

/// Head tracking through Apple's accessibility motion tracking subsystem.
///
/// The private AccessibilitySharedSupport framework exposes AXSSMotionTracker, the
/// same object the iOS accessibility settings use for camera-driven cursor motion.
/// It talks to a system daemon over XPC and publishes its result as an
/// AXSSMotionTrackingState holding a 2D look-at point and a face-present flag.
/// Nothing here publishes a 3D head transform, so this tracker synthesises one:
/// the point offset maps to a lateral head offset at a fixed viewing distance.
///
/// Everything crosses the ObjC runtime by name at run time. The class symbols live
/// in a private framework and a third-party process may be refused by the daemon's
/// entitlement checks, so every failure degrades to unsupported rather than crash.
public final class AXSSHeadTracker: NSObject, HeadTracking, @unchecked Sendable {

    /// Nominal viewer distance, metres, synthesised into the pose.
    public static let referenceDistance: Float = 0.5
    /// Normalised look-at offset treated as one metre of lateral head motion.
    public static let unitsPerNorm: Float = 1.0
    private static let mapMidpoint: Float = 0.5

    private static let frameworkPath =
        "/System/Library/PrivateFrameworks/AccessibilitySharedSupport.framework/AccessibilitySharedSupport"

    /// Loads the framework and resolves the class names once. Nil means this
    /// build/runtime does not carry the subsystem and the tracker is unusable.
    private struct Runtime {
        let trackerClass: AnyClass
        let inputConfigClass: AnyClass
        let expressionConfigClass: AnyClass

        static func load() -> Runtime? {
            guard dlopen(frameworkPath, RTLD_LAZY) != nil,
                  let tracker = NSClassFromString("AXSSMotionTracker"),
                  let input = NSClassFromString("AXSSMotionTrackingInputConfiguration"),
                  let expression = NSClassFromString("AXSSMotionTrackingExpressionConfiguration")
            else { return nil }
            return Runtime(trackerClass: tracker, inputConfigClass: input, expressionConfigClass: expression)
        }
    }

    private static let runtime = Runtime.load()

    /// True when the classes resolve. Whether the daemon serves a third-party
    /// caller is only discovered once start() is called.
    public static var isSupported: Bool { runtime != nil }

    private let instance: NSObject
    private let lock = NSLock()
    private var storedPose: HeadPose?
    private var storedOnPose: ((HeadPose) -> Void)?
    private var storedOnStateChange: ((Bool) -> Void)?
    private var wasTracked = false
    private var referencePose: HeadPose?
    private var positionFilter = OneEuroFilter3()
    private var lastTimestamp: TimeInterval?

    /// Construction errors are deferred to start() because the ObjC designated
    /// initialiser cannot throw.
    private var constructionError: Error?

    override init() {
        if let runtime = Self.runtime,
           let tracker = runtime.trackerClass.alloc().perform(NSSelectorFromString("init"))?.takeUnretainedValue() as? NSObject {
            let initSelector = NSSelectorFromString("init")
            let inputConfig = runtime.inputConfigClass.alloc().perform(initSelector)?.takeUnretainedValue()
            let expressionConfig = runtime.expressionConfigClass.alloc().perform(initSelector)?.takeUnretainedValue()
            tracker.perform(NSSelectorFromString("setInputConfiguration:"), with: inputConfig)
            tracker.perform(NSSelectorFromString("setExpressionConfiguration:"), with: expressionConfig)
            instance = tracker
            super.init()
            instance.perform(NSSelectorFromString("setDelegate:"), with: self)
        } else {
            instance = NSObject()
            super.init()
            constructionError = HeadTrackingError.sessionFailed("AXSSMotionTracker could not be constructed")
        }
    }

    public var isSupported: Bool { Self.runtime != nil }

    public var latestPose: HeadPose? {
        get { lock.lock(); defer { lock.unlock() }; return storedPose }
    }

    public var onPose: ((HeadPose) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return storedOnPose }
        set { lock.lock(); storedOnPose = newValue; lock.unlock() }
    }

    public var onTrackingStateChange: ((Bool) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return storedOnStateChange }
        set { lock.lock(); storedOnStateChange = newValue; lock.unlock() }
    }

    public func start() throws {
        if let error = constructionError { throw error }
        instance.perform(NSSelectorFromString("start"))
    }

    public func stop() {
        instance.perform(NSSelectorFromString("stop"))
    }

    /// Treat the current pose as neutral and hint Apple's own face calibration.
    public func reset() {
        lock.lock()
        referencePose = storedPose
        lock.unlock()
        instance.perform(NSSelectorFromString("recalibrateFace"))
    }

    // MARK: - Daemon callbacks

    @objc(motionTrackingDaemonUpdatedState:)
    public func daemonUpdatedState(_ state: NSObject) {
        let hasFace = state.perform(NSSelectorFromString("hasFace"))?.takeUnretainedValue() as? Bool ?? false
        guard hasFace else {
            lock.lock()
            let callback = wasTracked ? storedOnStateChange : nil
            wasTracked = false
            lock.unlock()
            callback?(false)
            return
        }
        guard let value = state.perform(NSSelectorFromString("lookAtPoint"))?.takeUnretainedValue() as? NSValue else {
            return
        }
        var point = CGPoint.zero
        value.getValue(&point)

        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        var pose = Self.synthesise(point, timestamp: now)
        if let reference = referencePose {
            pose.transform = pose.transform * simd_inverse(reference.transform)
        }
        if let last = lastTimestamp, last > 0 {
            let delta = Float(max(min(now - last, 0.1), 1.0 / 240.0))
            let current = SIMD3<Float>(pose.transform.columns.3.x, pose.transform.columns.3.y, pose.transform.columns.3.z)
            let filtered = positionFilter.filter(current, deltaTime: delta)
            pose.transform.columns.3.x = filtered.x
            pose.transform.columns.3.y = filtered.y
            pose.transform.columns.3.z = filtered.z
        }
        lastTimestamp = now
        let poseCallback = storedOnPose
        let stateCallback = wasTracked ? nil : storedOnStateChange
        wasTracked = true
        storedPose = pose
        lock.unlock()
        poseCallback?(pose)
        stateCallback?(true)
    }

    /// Build a device-space pose from the daemon's 2D look-at point.
    ///
    /// The offset is treated as translation only. The renderer reads
    /// screenFramePosition, so this is all the parallax window needs; rotations are
    /// not recoverable from the published state.
    static func synthesise(_ point: CGPoint, timestamp: TimeInterval) -> HeadPose {
        var transform = matrix_identity_float4x4
        // Coordinates are undocumented; the assumption is [0,1] range, centre 0.5.
        transform.columns.3 = SIMD4<Float>(
            unitsPerNorm * (Float(point.x) - mapMidpoint),
            unitsPerNorm * (Float(point.y) - mapMidpoint),
            referenceDistance,
            1
        )
        return HeadPose(
            transform: transform,
            interpupillaryDistance: 0.064,
            timestamp: timestamp,
            isTracked: true
        )
    }
}

#endif
