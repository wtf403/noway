import ParallaxKit
import SwiftUI

/// The fixed viewport shared by the actual gallery, its flat player and the
/// rendered motion fixture. Its transform affects only the image or video.
struct NowayMotionMedia<Media: View>: View {
    let media: Media
    let enabled: Bool
    let surface: GalleryMediaParallax.Surface
    let direction: CGPoint
    let twist: CGFloat
    var reservesHomeCrop = false
    var reservesFeedCrop = false

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let transform = GalleryMediaParallax.transform(direction: direction, card: size,
                                                            enabled: enabled, surface: surface, twist: twist,
                                                            reservesHomeCrop: reservesHomeCrop,
                                                            reservesFeedCrop: reservesFeedCrop)
            let placed = media
                .frame(width: size.width, height: size.height)
                .scaleEffect(transform.scale)
                .rotationEffect(.radians(Double(transform.rotationRadians)))
                .offset(x: transform.offset.x, y: transform.offset.y)
                // As motion arrives/leaves the settled front, blend only the
                // live offset/rotation. The neutral crop never changes.
                .animation(.easeOut(duration: 0.16), value: (reservesHomeCrop || reservesFeedCrop) && enabled)
                .frame(width: size.width, height: size.height)
                .clipped()
            #if os(iOS) && DEBUG
            let moving = max(abs(transform.offset.x), abs(transform.offset.y)) > 0.5
                || abs(transform.rotationRadians) > 0.003
            placed.modifier(NowayMotionRenderProbe(applying: surface == .home && enabled && moving))
            #else
            placed
            #endif
        }
    }
}

#if os(iOS)
import CoreMotion
import UIKit
import simd
#if DEBUG
import OSLog

private let motionLog = Logger(subsystem: "com.wtf403.parallax", category: "NowayHomeMotion")
#endif

/// One Core Motion source shared by the gallery and the active player.
@MainActor
@Observable
final class NowayTiltMotion {
    static let shared = NowayTiltMotion()

    private(set) var tilt = CGPoint.zero
    private(set) var home = SettledPhoneTilt.HomeMotion.zero
    /// Spatial players rebase their native camera without layering an image translation on top.
    private(set) var referenceRevision = 0

    @ObservationIgnored private var pose = SettledPhoneTilt()
    @ObservationIgnored private var screen: SettledPhoneTilt.ScreenOrientation = .portrait
    @ObservationIgnored private let motion = CMMotionManager()
    @ObservationIgnored private var consumers = 0
    @ObservationIgnored private var lease = 0
    #if DEBUG
    @ObservationIgnored private var firstReading = false
    @ObservationIgnored private var reportedMovement = false
    @ObservationIgnored private var reportedHardwareError = false
    @ObservationIgnored private var mockTask: Task<Void, Never>?
    #endif

    func acquire() {
        consumers += 1
        guard consumers == 1 else { return }
        lease &+= 1
        let currentLease = lease
        pose = SettledPhoneTilt()
        tilt = .zero
        home = .zero
        #if DEBUG
        firstReading = false
        reportedMovement = false
        reportedHardwareError = false
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--noway-preview") && args.contains("--noway-motion=synthetic") {
            startMock(lease: currentLease)
            return
        }
        motionLog.notice("Core Motion available: \(self.motion.isDeviceMotionAvailable, privacy: .public)")
        #endif
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 30
        // No compass or location permission. Yaw is relative to the grip.
        motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) { [weak self] reading, error in
            if let reading {
                let q = reading.attitude.quaternion
                let pose = simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w))
                let timestamp = reading.timestamp
                Task { @MainActor [weak self] in self?.consume(pose, at: timestamp, lease: currentLease) }
            }
            #if DEBUG
            if error != nil {
                Task { @MainActor [weak self] in self?.hardwareError(lease: currentLease) }
            }
            #endif
        }
    }

    func release() {
        guard consumers > 0 else { return }
        consumers -= 1
        guard consumers == 0 else { return }
        lease &+= 1
        motion.stopDeviceMotionUpdates()
        #if DEBUG
        mockTask?.cancel()
        mockTask = nil
        #endif
        tilt = .zero
        home = .zero
    }

    private func consume(_ q: simd_quatf, at timestamp: TimeInterval, lease currentLease: Int) {
        guard currentLease == lease, consumers > 0, UIApplication.shared.applicationState == .active else { return }
        // Match the UI's orientation, even if the device is held sideways in a
        // portrait-locked scene.
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive && $0.keyWindow != nil }
        switch scene?.effectiveGeometry.interfaceOrientation {
        case .portrait: screen = .portrait
        case .portraitUpsideDown: screen = .portraitUpsideDown
        case .landscapeLeft: screen = .landscapeLeft
        case .landscapeRight: screen = .landscapeRight
        default: break
        }
        let state = pose.update(q, at: timestamp, screen: screen)
        if state.recentered { referenceRevision &+= 1 }
        if tilt != state.direction { tilt = state.direction }
        if home != state.home { home = state.home }
        #if DEBUG
        // Coarse diagnostics only: no quaternions, motion samples or video details.
        if !firstReading {
            firstReading = true
            motionLog.notice("First active motion sample received")
        }
        if !reportedMovement, max(abs(home.direction.x), abs(home.direction.y), abs(home.twist)) > 0.1 {
            reportedMovement = true
            motionLog.notice("Meaningful motion passed the settled-grip filter")
        }
        #endif
    }

    #if DEBUG
    private func hardwareError(lease currentLease: Int) {
        guard lease == currentLease, !reportedHardwareError else { return }
        reportedHardwareError = true
        motionLog.error("Core Motion update error")
    }

    private func startMock(lease currentLease: Int) {
        motionLog.notice("Debug synthetic motion source started")
        mockTask = Task { @MainActor [weak self] in
            let start = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled {
                let now = ProcessInfo.processInfo.systemUptime
                let t = Float(now - start)
                let pitch = simd_quatf(angle: 0.20 * sin(t * 2.2), axis: .init(1, 0, 0))
                let roll = simd_quatf(angle: 0.20 * sin(t * 1.7), axis: .init(0, 1, 0))
                let yaw = simd_quatf(angle: 0.12 * sin(t * 1.1), axis: .init(0, 0, 1))
                self?.consume(pitch * roll * yaw, at: now, lease: currentLease)
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }
    #endif
}

/// Home owns one sensor lease across the gallery. The hero is a manually
/// positioned stack; a nested media view's scroll-visibility callback isn't
/// the authority for whether the screen is active.
private struct NowayMotionLease: ViewModifier {
    let enabled: Bool
    let isHome: Bool
    @State private var held = false

    func body(content: Content) -> some View {
        content
            .onAppear { update(enabled) }
            .onChange(of: enabled) { _, flag in update(flag) }
            .onDisappear { update(false) }
    }

    private func update(_ wanted: Bool) {
        guard wanted != held else { return }
        held = wanted
        if wanted { NowayTiltMotion.shared.acquire() } else { NowayTiltMotion.shared.release() }
        #if DEBUG
        if isHome { motionLog.notice("Home motion subscription: \(wanted, privacy: .public)") }
        #endif
    }
}

private struct NowayTiltParallax: ViewModifier {
    let enabled: Bool
    let inSelectedPlayer: Bool
    let reservesHomeCrop: Bool
    let surface: GalleryMediaParallax.Surface
    let reservesFeedCrop: Bool
    @State private var motion = NowayTiltMotion.shared

    func body(content: Content) -> some View {
        // Read Observation values in the actual body, before the geometry
        // closure. Otherwise updates can be stranded inside that closure.
        let home = enabled && surface == .home ? motion.home : .zero
        let direction = enabled && surface == .feed ? motion.tilt : home.direction
        NowayMotionMedia(media: content, enabled: enabled,
                         surface: surface,
                         direction: direction, twist: home.twist,
                         reservesHomeCrop: reservesHomeCrop, reservesFeedCrop: reservesFeedCrop)
            // Home owns one lease across the whole gallery; a feed surface
            // (the selected player or a held preview) holds its own.
            .modifier(NowayMotionLease(enabled: enabled && surface == .feed, isHome: false))
    }
}

#if DEBUG
private struct NowayMotionRenderProbe: ViewModifier {
    let applying: Bool
    @State private var logged = false

    func body(content: Content) -> some View {
        content
            .onChange(of: applying, initial: true) { _, applies in
                guard applies, !logged else { return }
                logged = true
                motionLog.notice("Home media view applied a nonzero transform")
            }
    }
}
#endif

extension View {
    func nowayHomeMotion(enabled: Bool) -> some View {
        modifier(NowayMotionLease(enabled: enabled, isHome: true))
    }

    /// Apply to media before adding labels, buttons and the fixed card mask.
    func nowayTiltParallax(enabled: Bool, inSelectedPlayer: Bool = false) -> some View {
        modifier(NowayTiltParallax(enabled: enabled, inSelectedPlayer: inSelectedPlayer,
                                  reservesHomeCrop: false, surface: inSelectedPlayer ? .feed : .home,
                                  reservesFeedCrop: false))
    }

    /// A held card preview tilts like the selected player: the media moves
    /// inside the fixed glass plate, which keeps its rim and corner.
    func nowayPreviewParallax(enabled: Bool) -> some View {
        modifier(NowayTiltParallax(enabled: enabled, inSelectedPlayer: false,
                                  reservesHomeCrop: false, surface: .feed,
                                  reservesFeedCrop: true))
    }

    /// All deck faces keep the same image geometry; only the settled front
    /// reads the live sensor. This also keeps the crop stable in Reduce Motion.
    func nowayDeckParallax(tracksMotion: Bool) -> some View {
        modifier(NowayTiltParallax(enabled: tracksMotion, inSelectedPlayer: false,
                                  reservesHomeCrop: true, surface: .home,
                                  reservesFeedCrop: false))
    }
}
#endif
