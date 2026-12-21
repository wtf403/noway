import CoreGraphics
import Foundation
import simd

/// A fixed card reveals a moving, slightly larger image.
public enum GalleryMediaParallax {
    public enum Surface: Sendable { case home, feed }
    public struct Transform: Equatable, Sendable {
        public let scale: CGFloat
        public let offset: CGPoint
        public let rotationRadians: CGFloat
    }

    public static func transform(direction: CGPoint, card: CGSize, enabled: Bool,
                                 surface: Surface = .feed, twist: CGFloat = 0,
                                 reservesHomeCrop: Bool = false,
                                 reservesFeedCrop: Bool = false) -> Transform {
        let hasCrop = enabled
            || (reservesHomeCrop && surface == .home)
            || (reservesFeedCrop && surface == .feed)
        guard hasCrop, card.width.isFinite, card.height.isFinite,
              card.width > 0, card.height > 0 else { return Transform(scale: 1, offset: .zero, rotationRadians: 0) }
        let translationScale: CGFloat, horizontalCap: CGFloat, verticalCap: CGFloat
        let scale: CGFloat, rotation: CGFloat
        switch surface {
        case .home:
            (translationScale, horizontalCap, verticalCap) = (1.14, 26, 15)
            // Reserve enough constant overscan for yaw so a rotating image
            // never needs to pulse its scale or expose a corner. An inverse
            // rotation can add at most sin(angle) × the other padded edge.
            let reserve: CGFloat = 0.04
            let aspect = min(card.width / card.height, card.height / card.width)
            let limit = min(CGFloat.pi / 90, asin(reserve / translationScale * aspect))
            scale = translationScale + reserve
            rotation = enabled ? unit(twist) * limit : 0
        case .feed:
            (translationScale, horizontalCap, verticalCap) = (1.07, 14, 7)
            // Same neutral overscan whether or not the feed is tilting, so a
            // preview can start and stop motion without changing its crop.
            scale = translationScale + (reservesFeedCrop ? 0.02 : 0)
            rotation = 0
        }
        // At least half a point stays behind each edge even at full travel.
        func travel(_ dimension: CGFloat, cap: CGFloat) -> CGFloat {
            min(cap, max(0, dimension * (translationScale - 1) / 2 - 0.5))
        }
        return Transform(scale: scale, offset: enabled ? CGPoint(
            x: unit(direction.x) * travel(card.width, cap: horizontalCap),
            y: unit(direction.y) * travel(card.height, cap: verticalCap)) : .zero, rotationRadians: rotation)
    }

    private static func unit(_ value: CGFloat) -> CGFloat {
        value.isFinite ? min(1, max(-1, value)) : 0
    }
}

/// One physical attitude model for flat movies and spatial renderers. Holding a
/// small intentional tilt never changes the reference. A hand switch must both
/// leave the neutral zone and stay in a small angular neighborhood for 0.8 s.
public struct SettledPhoneTilt {
    public enum ScreenOrientation: Sendable {
        case portrait, portraitUpsideDown, landscapeLeft, landscapeRight

        fileprivate func screenAxes(_ device: SIMD3<Float>) -> SIMD3<Float> {
            switch self {
            case .portrait: device
            case .portraitUpsideDown: .init(-device.x, -device.y, device.z)
            case .landscapeLeft: .init(device.y, -device.x, device.z)
            case .landscapeRight: .init(-device.y, device.x, device.z)
            }
        }
    }

    public struct HomeMotion: Equatable, Sendable {
        public static let zero = Self(.zero)
        public let direction: CGPoint
        public let twist: CGFloat

        fileprivate init(_ value: SIMD3<Float>) {
            direction = .init(x: CGFloat(value.x), y: CGFloat(value.y))
            twist = CGFloat(value.z)
        }
    }

    public struct Sample {
        public let direction: CGPoint
        public let home: HomeMotion
        public let recentered: Bool
    }
    private var reference: simd_quatf?
    private var candidate: simd_quatf?
    private var candidateSince: TimeInterval = 0
    private var lastTime: TimeInterval?
    private var filtered = SIMD2<Float>.zero
    private var filteredHome = SIMD3<Float>.zero
    public init() {}

    public mutating func update(_ input: simd_quatf, at time: TimeInterval,
                                screen: ScreenOrientation = .portrait) -> Sample {
        func sample(_ recentered: Bool = false) -> Sample {
            .init(direction: .init(x: CGFloat(filtered.x), y: CGFloat(filtered.y)),
                  home: .init(filteredHome), recentered: recentered)
        }
        let length = simd_length(input.vector)
        guard time.isFinite, length.isFinite, length > 0.5 else { return sample() }
        let q = input.normalized
        if let lastTime, time <= lastTime { return sample() }
        let dt = time - (lastTime ?? time)
        self.lastTime = time
        guard let old = reference, dt < 0.5 else {
            let replaced = reference != nil
            reference = q; candidate = nil; filtered = .zero
            filteredHome = .zero
            return sample(replaced)
        }

        // Quaternion sign does not change the physical pose.
        func angle(_ a: simd_quatf, _ b: simd_quatf) -> Float {
            2 * acos(min(1, abs(simd_dot(a.vector, b.vector))))
        }
        var rebased = false
        let travel = angle(old, q)
        if travel < (candidate == nil ? 0.30 : 0.24) {
            candidate = nil
        } else if let hold = candidate, angle(hold, q) <= 0.030 {
            if time - candidateSince >= 0.80 {
                reference = q; candidate = nil; rebased = true
            }
        } else {
            candidate = q; candidateSince = time
        }

        let delta = (reference ?? q).inverse * q
        let normal = delta.act(SIMD3<Float>(0, 0, 1))
        let up = delta.act(SIMD3<Float>(0, 1, 0))
        // Keep the existing feed and spatial camera inputs unchanged.
        let raw = SIMD2<Float>(normal.x - 0.65 * up.x, -normal.y) / 0.25
        let target = simd_clamp(raw, .init(repeating: -1), .init(repeating: 1))
        let response = Float(1 - exp(-min(dt, 0.08) / 0.145))
        filtered += (target - filtered) * response

        // Measure the shortest relative rotation in screen coordinates, not
        // Euler angles in the world frame. Pitch slides down/up, roll slides
        // right/left, and yaw counter-rotates the picture inside its mask.
        let axis = screen.screenAxes(delta.real < 0 ? -delta.imag : delta.imag)
        let axisLength = simd_length(axis)
        let radians: Float = 2 * atan2(axisLength, abs(delta.real))
        let rotation = axisLength > 0 ? axis * (radians / axisLength) : .zero
        // A near-half-turn is a grip change, not a directional tilt. Fade
        // smoothly before the shortest rotation becomes ambiguous at π.
        let weight = max(0, min(1, (2.1 - radians) / 0.8))
        let home = SIMD3<Float>(rotation.y / 0.25, rotation.x / 0.25, rotation.z / 0.22)
        let homeTarget = simd_clamp(home, .init(repeating: -1), .init(repeating: 1)) * weight
        filteredHome += (homeTarget - filteredHome) * response
        return sample(rebased)
    }
}

/// Spatial players ease their existing 3D camera origin instead of adding a
/// second 2D transform. Freeze the destination so new input takes effect even
/// while the old offset is returning to center.
public struct GallerySpatialOrigin {
    private var start: SIMD3<Float>?
    private var end: SIMD3<Float>?
    private var began = 0.0
    public init() {}
    public mutating func anchor(_ position: SIMD3<Float>) {
        start = nil; end = position
    }
    public mutating func value(position: SIMD3<Float>, recenter: Bool, at t: Double) -> SIMD3<Float> {
        guard let end else { anchor(position); return position }
        var now = end
        if let start {
            let p = Float(max(0, min(1, (t - began) / 0.42)))
            now = start + (end - start) * (p * p * (3 - 2 * p))
            if p >= 1 { self.start = nil }
        }
        if recenter { start = now; self.end = position; began = t }
        return now
    }
}

public enum GalleryHeroLayout {
    public static let gap: CGFloat = 14
    public static func card(in viewport: CGSize) -> CGSize {
        let h = min(max(0, viewport.height) * 0.56, 520)
        return CGSize(width: min(max(0, viewport.width) * 0.9, h * 9 / 16), height: h)
    }

    public static let rowPadding: CGFloat = 10
    private static let centerGrowth: CGFloat = 0.13

    public static func centerScale(in viewport: CGSize, card: CGSize) -> CGFloat {
        guard card.width > 0, card.height > 0, viewport.width.isFinite, viewport.height.isFinite else { return 1 }
        let widthCap = (viewport.width - 16) / card.width
        let heightCap = (viewport.height - rowPadding) / card.height
        return max(1, min(1 + centerGrowth, widthCap, heightCap))
    }

    /// Add breathing room without pushing the side cards out of view on
    /// compact screens. Rendering and paging both use this same distance.
    public static func stride(card: CGSize, centerScale: CGFloat, in viewport: CGSize) -> CGFloat {
        let angle = CGFloat.pi / 60 // same 3 degrees used by the peeking card
        let flankWidth = 0.92 * (card.width * cos(angle) + card.height * sin(angle))
        let baseline = max(card.width + gap, (card.width * centerScale + flankWidth) / 2 + 4)
        let peekBudget = viewport.width / 2 - baseline + flankWidth / 2 - 15
        return baseline + max(0, min(8, peekBudget))
    }

    public struct Appearance: Equatable, Sendable {
        public let scale: CGFloat
        public let tilt: Double
    }

    /// Extra scale is confined to the focused tile and eases off as it leaves
    /// center. Full flank positions preserve the original scale and angle.
    public static func appearance(phase: Double, reduceMotion: Bool, centerScale: CGFloat = 1) -> Appearance {
        guard phase.isFinite else { return Appearance(scale: 1, tilt: 0) }
        let clamped = min(1, max(-1, phase))
        let strength = max(0, min(centerGrowth, centerScale - 1))
        if reduceMotion {
            return Appearance(scale: clamped == 0 ? 1 + strength : 1, tilt: 0)
        }
        let distance = CGFloat(abs(clamped))
        let focus = 1 - distance
        return Appearance(scale: 1 - distance * 0.08 + strength * focus * focus, tilt: clamped * 3)
    }

    /// The ancestor scroll waits only for the hero's horizontal recognizer.
    /// Favor a near-vertical trace, and require a clearly sideways departure
    /// before the hero claims it. A few initial sideways points are not a swipe.
    public enum Axis { case pending, vertical, horizontal }
    public static func initialAxis(dx: CGFloat, dy: CGFloat) -> Axis {
        let x = abs(dx), y = abs(dy)
        if y >= 7, y >= x * 1.10 { return .vertical }
        if x >= 13, x >= y * 1.45 { return .horizontal }
        if max(x, y) >= 14, y >= x * 0.90 { return .vertical }
        if x >= 20 { return .horizontal }
        return .pending
    }

    public static func travel(_ raw: CGFloat, center: Int, count: Int, stride: CGFloat) -> CGFloat {
        guard count > 0, stride > 0, raw.isFinite else { return 0 }
        let lower = center < count - 1 ? -stride : 0
        let upper = center > 0 ? stride : 0
        let bounded = max(lower, min(upper, raw))
        return bounded + max(-stride * 0.24, min(stride * 0.24, (raw - bounded) * 0.42))
    }

    public enum Edge: Equatable { case left, right }

    /// An edge action requires a real outward stretch, not paging momentum.
    /// A retreat before lift disarms it, even if the remaining pull is long.
    public static func edgeRelease(center: Int, count: Int, travel: CGFloat, peak: CGFloat,
                                   velocity: CGFloat, threshold: CGFloat,
                                   cancelled: Bool) -> Edge? {
        guard !cancelled, count > 1, threshold > 0, threshold.isFinite,
              travel.isFinite, peak.isFinite, velocity.isFinite else { return nil }
        let edge: Edge, outward: CGFloat
        if center == 0 { edge = .left; outward = 1 }
        else if center == count - 1 { edge = .right; outward = -1 }
        else { return nil }
        let pull = travel * outward
        guard pull >= threshold, peak - pull <= 12, velocity * outward >= -90 else { return nil }
        return edge
    }

    public static func destination(center: Int, count: Int, stride: CGFloat, travel: CGFloat, velocity: CGFloat) -> Int {
        guard count > 0, stride > 0, travel.isFinite, velocity.isFinite else { return center }
        let forecast = travel + max(-stride * 0.45, min(stride * 0.45, velocity * 0.13))
        let step = abs(forecast) >= stride * 0.29 ? (forecast < 0 ? 1 : -1) : 0
        return min(count - 1, max(0, center + step))
    }
}

/// One sampled page coordinate for a drag, its release, and a subsequent grab.
/// Unlike animating layout to an integer immediately, it retains the position
/// actually on screen while the snap is in flight.
public struct GalleryHeroPager: Sendable {
    private struct Drag: Sendable {
        var first: CGFloat
        var baseline: CGFloat
        var raw: CGFloat
        var position: CGFloat
        var anchor: Int
    }
    private struct Flight: Sendable {
        var from: CGFloat
        var to: Int
        var start: TimeInterval
        var duration: TimeInterval
        var tangent: CGFloat
    }
    private var drag: Drag?
    private var flight: Flight?
    public init() {}

    public var settlingUntil: TimeInterval? { flight.map { $0.start + $0.duration } }
    public var dragAnchor: Int? { drag?.anchor }
    public var rawTravel: CGFloat { drag?.raw ?? 0 }

    /// A re-grab inside the deck must reach the edge before it can count as
    /// overscroll. Stretch left over from an earlier pull cannot arm another.
    public func edgeTravel(for translation: CGFloat) -> CGFloat {
        guard let drag else { return 0 }
        let translated = drag.baseline + translation
        return translation >= 0 ? max(0, min(translation, translated)) :
            min(0, max(translation, translated))
    }

    public func position(at time: TimeInterval, resting: Int) -> CGFloat {
        if let drag { return drag.position }
        guard let flight else { return CGFloat(resting) }
        let t = CGFloat(max(0, min(1, (time - flight.start) / flight.duration)))
        let u = 1 - t
        // Cubic Hermite with bounded initial velocity and zero final velocity.
        return flight.from + (CGFloat(flight.to) - flight.from) *
            (t * t * (3 - 2 * t) + flight.tangent * t * u * u)
    }

    public mutating func move(translation: CGFloat, resting: Int, count: Int, stride: CGFloat, at time: TimeInterval, cyclic: Bool = false) {
        guard count > 0, stride > 0, translation.isFinite else { return }
        if drag == nil {
            let p = position(at: time, resting: resting)
            let anchor = cyclic ? Int(p.rounded()) : min(max(0, Int(p.rounded())), count - 1)
            let displayed = (CGFloat(anchor) - p) * stride
            let lower = anchor < count - 1 ? -stride : 0
            let upper = anchor > 0 ? stride : 0
            let bound = min(upper, max(lower, displayed))
            // Undo edge compression before reapplying it: grabbing during a
            // rubber-band rebound must not compress the existing offset twice.
            let base = cyclic ? displayed : bound + (displayed - bound) / 0.42
            drag = Drag(first: translation, baseline: base, raw: base, position: p, anchor: anchor)
            flight = nil
            return
        }
        guard var d = drag else { return }
        d.raw = d.baseline + (translation - d.first)
        let travel = cyclic ? max(-stride, min(stride, d.raw)) :
            GalleryHeroLayout.travel(d.raw, center: d.anchor, count: count, stride: stride)
        d.position = CGFloat(d.anchor) - travel / stride
        drag = d
    }

    public mutating func settle(to target: Int, resting: Int, velocity: CGFloat, stride: CGFloat,
                                at time: TimeInterval, reduceMotion: Bool) {
        let from = position(at: time, resting: resting)
        let distance = CGFloat(target) - from
        self = Self()
        guard !reduceMotion, abs(distance) > 0.00001, stride > 0 else { return }
        // Small corrections settle sooner. Only momentum toward the target
        // carries through, with no overshoot or backward lurch on reversal.
        let duration = 0.13 + 0.17 * min(1, abs(Double(distance)))
        let tangent = velocity.isFinite ? min(3, max(0, -velocity / stride * duration / distance)) : 0
        flight = Flight(from: from, to: target, start: time, duration: duration, tangent: tangent)
    }

    public mutating func finishIfSettled(at time: TimeInterval) {
        if let end = settlingUntil, time >= end { flight = nil }
    }
}

/// A button release is no longer a tap if the finger ever travelled far
/// enough to drag. The current displacement can be zero on a reversed drag.
public struct CarouselPressTrace {
    private static let dragThreshold: CGFloat = 4
    private(set) public var allowsActivation = true
    public init() {}

    public mutating func begin() { allowsActivation = true }

    public mutating func move(x: CGFloat, y: CGFloat) {
        if !x.isFinite || !y.isFinite || x * x + y * y >= Self.dragThreshold * Self.dragThreshold {
            allowsActivation = false
        }
    }

    public mutating func cancel() { allowsActivation = false }
}

/// A fresh downward pull that began at the scroll's true top. Finger travel
/// determines intention; UIKit's real overscroll determines space and readiness.
public struct GalleryTopPullDecision {
    private enum Direction { case pending, rejected, down, retreating }
    private var direction: Direction
    private var extreme: CGFloat = 0
    private var travel: CGFloat = 0
    private var highestNativeGap: CGFloat = 0

    public init(startOffset: CGFloat) {
        direction = startOffset.isFinite && abs(startOffset) <= 1 ? .pending : .rejected
    }

    public mutating func move(x: CGFloat, y: CGFloat) {
        guard x.isFinite, y.isFinite else { direction = .rejected; return }
        travel = y
        switch direction {
        case .pending:
            switch GalleryHeroLayout.initialAxis(dx: x, dy: y) {
            case .pending: return
            case .horizontal: direction = .rejected
            case .vertical: direction = y > 0 ? .down : .rejected
            }
            extreme = y
        case .rejected: return
        case .down:
            if extreme - y >= 7 {
                direction = .retreating
                extreme = y
                highestNativeGap = 0
            }
            else { extreme = max(extreme, y) }
        case .retreating:
            if y - extreme >= 9 { direction = .down; extreme = y }
            else { extreme = min(extreme, y) }
        }
    }

    public var reveals: Bool {
        (direction == .down || direction == .retreating) && travel > 0
    }

    /// UIKit can publish its last content offset after the touch sample and
    /// start rebounding before touch-up. Retain the native gap for this stroke.
    public mutating func observeOverscroll(_ gap: CGFloat) {
        guard direction == .down, gap.isFinite else { return }
        highestNativeGap = max(highestNativeGap, gap)
    }

    public var canFinishPull: Bool { direction == .down && travel >= 72 }

    public func commits(overscroll: CGFloat) -> Bool {
        canFinishPull && max(highestNativeGap, overscroll.isFinite ? overscroll : 0) >= Self.readyGap
    }

    public static let pillHeight: CGFloat = 32
    public static let topPadding: CGFloat = 4
    /// Space for the whole pill, its top padding, and a margin over the card.
    public static let minimumGap: CGFloat = pillHeight + topPadding + 4
    public static let readyGap: CGFloat = minimumGap + 7

    /// Place the whole pill strictly in the measured space between the
    /// header and the first card, whether or not a safe-area inset is present.
    public static func pillTop(headerBottom: CGFloat, cardTop: CGFloat) -> CGFloat? {
        guard headerBottom.isFinite, cardTop.isFinite, cardTop - headerBottom >= minimumGap else { return nil }
        return headerBottom + topPadding
    }

    public static func revealProgress(overscroll: CGFloat) -> CGFloat {
        guard overscroll.isFinite else { return 0 }
        return max(0, min(1, (overscroll - minimumGap) / (readyGap - minimumGap)))
    }
}

/// Uniform clip softening while moving between full-height native pages.
public enum FeedSwipeSoftness {
    /// Native backdrop sampling need not stop at the view bounds. Leave a
    /// narrow strip of the original image visible at the page's top and
    /// bottom, with a feather into the rest of the independently softened clip.
    public static func edgeMaskLocations(pageHeight: CGFloat) -> [CGFloat] {
        guard pageHeight.isFinite, pageHeight > 0 else { return [0, 0.25, 0.5, 0.5, 0.75, 1] }
        let clear = min(1.5 / pageHeight, 0.25)
        let feather = min(5 / pageHeight, 0.5)
        return [0, clear, feather, 1 - feather, 1 - clear, 1]
    }

    public static let edgeMaskOpacities: [CGFloat] = [0, 0, 1, 1, 0, 0]

    public static func amount(offset: CGFloat, pageHeight: CGFloat, pageCount: Int) -> CGFloat {
        guard offset.isFinite, pageHeight.isFinite, pageHeight >= 1, pageCount >= 2,
              offset > 0 else { return 0 }
        let position = offset / pageHeight
        guard position < CGFloat(pageCount - 1) else { return 0 }
        let fraction = position - position.rounded(.down)
        let nearest = min(fraction, 1 - fraction)
        guard nearest * pageHeight > 0.75 else { return 0 }
        let t = 2 * nearest
        // Smooth in and out in either direction. Returning the scroll view to
        // a previous offset returns the same effect at that exact location.
        return t * t * (3 - 2 * t)
    }
}
