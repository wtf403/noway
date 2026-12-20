import Foundation

/// The gallery is one physical stack. Both directions remove the same front
/// card and put it at the end; signed progress controls its departure side.
public enum GalleryPlayingCardDeck {
    public struct Pose: Equatable, Sendable {
        public var dx, dy, scale, angle, depth, opacity: CGFloat
    }

    public struct Card: Sendable {
        public let index: Int
        public let pose: Pose
    }

    public static func wrap(_ index: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let remainder = index % count
        return remainder >= 0 ? remainder : remainder + count
    }

    public static func frames(count: Int, front: Int, progress: CGFloat, width: CGFloat) -> [Card] {
        guard count > 0, progress.isFinite, width.isFinite, width > 0 else { return [] }
        let fraction = count > 1 ? min(1, abs(progress)) : 0
        let visible = min(3, count)
        let outgoing = wrap(front, count: count)
        if fraction == 1 {
            return frames(count: count, front: wrap(outgoing + 1, count: count), progress: 0, width: width)
        }
        let ranks = visible + (fraction > 0 && count > visible ? 1 : 0)
        return (0..<ranks).compactMap { rank in
            let first = pose(rank: rank, width: width)
            let last = pose(rank: rank == 0 ? count - 1 : rank - 1, width: width)
            let side: CGFloat = progress < 0 ? -1 : 1
            let bow = sin(.pi * fraction)
            // Give the departing card a brief side arc. Ease it behind the
            // advancing cards rapidly just after its widest point, not
            // through a series of visibly separate layer swaps.
            let t = rank == 0 ? smooth(fraction) : fraction
            func mix(_ a: CGFloat, _ b: CGFloat, _ progress: CGFloat) -> CGFloat { a + (b - a) * progress }
            let depthT = rank == 0 ? smooth((fraction - 0.46) / 0.20) : t
            let lateralArc = rank == 0 ? side * bow * width * 0.63 : 0
            let lift = rank == 0 ? bow * 3 : 0
            let roll = rank == 0 ? side * bow * 8 : 0
            // Never expose a fourth card: the outgoing face drops behind
            // the hand before the next hidden face enters the back slot.
            let backHandoff: CGFloat = 0.67
            let opacity: CGFloat
            if rank == 0 && count > visible {
                guard fraction < backHandoff else { return nil }
                opacity = 1 - smooth((fraction - 0.44) / (backHandoff - 0.44))
            } else if rank == visible {
                guard fraction > backHandoff else { return nil }
                opacity = smooth((fraction - backHandoff) / (1 - backHandoff))
            } else {
                opacity = 1
            }
            return Card(index: wrap(outgoing + rank, count: count), pose: Pose(
                dx: mix(first.dx, last.dx, t) + lateralArc,
                dy: mix(first.dy, last.dy, t) - lift,
                scale: mix(first.scale, last.scale, t),
                angle: mix(first.angle, last.angle, t) + roll,
                depth: mix(first.depth, last.depth, depthT),
                opacity: opacity))
        }
    }

    private static func smooth(_ x: CGFloat) -> CGFloat {
        let t = min(1, max(0, x))
        return t * t * (3 - 2 * t)
    }

    private static func pose(rank: Int, width: CGFloat) -> Pose {
        let side: CGFloat = rank.isMultiple(of: 2) ? -1 : 1
        let depth = CGFloat(4 - rank)
        switch rank {
        case 0: return Pose(dx: 0, dy: 0, scale: 1, angle: 0, depth: depth, opacity: 1)
        case 1, 2:
            return Pose(dx: side * width * 0.105, dy: -7, scale: 0.86,
                        angle: side * 8, depth: depth, opacity: 1)
        default:
            return Pose(dx: 0, dy: 17, scale: 0.855,
                        angle: 0, depth: depth, opacity: 0)
        }
    }
}

/// Samples the drag and the snap on the same clock. A second grab has the
/// current on-screen progress as its starting point and can reverse it.
public struct GalleryPhysicalDeckPager: Sendable {
    private struct Drag: Sendable {
        let initial: CGFloat
        let baseline: CGFloat
        var progress: CGFloat
    }

    private struct Flight: Sendable {
        let from: CGFloat
        let to: CGFloat
        let start: TimeInterval
        let duration: TimeInterval
        let tangent: CGFloat
    }

    private var drag: Drag?
    private var flight: Flight?

    public init() {}

    public var active: Bool { drag != nil || flight != nil }
    public var isDragging: Bool { drag != nil }
    public var settlingUntil: TimeInterval? { flight.map { $0.start + $0.duration } }

    public func progress(at time: TimeInterval) -> CGFloat {
        if let drag { return drag.progress }
        guard let flight else { return 0 }
        let t = CGFloat(max(0, min(1, (time - flight.start) / flight.duration)))
        let u = 1 - t
        return flight.from + (flight.to - flight.from) * (t * t * (3 - 2 * t) + flight.tangent * t * u * u)
    }

    public mutating func move(translation: CGFloat, stride: CGFloat, at time: TimeInterval) {
        guard stride > 0, translation.isFinite else { return }
        if var drag {
            let value = drag.baseline + (translation - drag.initial) / stride
            drag.progress = min(1, max(-1, value))
            self.drag = drag
        } else {
            let p = progress(at: time)
            drag = Drag(initial: translation, baseline: p, progress: p)
            flight = nil
        }
    }

    /// nil = flight scheduled, false = return to front, true = advance once.
    public mutating func release(velocity: CGFloat, stride: CGFloat, at time: TimeInterval,
                                 cancelled: Bool, reduceMotion: Bool) -> Bool? {
        guard let drag else { return false }
        let momentum = stride > 0 && velocity.isFinite ? min(0.45, max(-0.45, velocity * 0.13 / stride)) : 0
        let projected = drag.progress + momentum
        let target: CGFloat = cancelled || abs(projected) < 0.29 ? 0 : (projected < 0 ? -1 : 1)
        return settle(to: target, velocity: cancelled ? 0 : velocity, stride: stride, at: time,
                      reduceMotion: reduceMotion)
    }

    public mutating func deal(toward side: CGFloat, at time: TimeInterval, reduceMotion: Bool) -> Bool? {
        settle(to: side < 0 ? -1 : 1, velocity: 0, stride: 1, at: time, reduceMotion: reduceMotion)
    }

    private mutating func settle(to target: CGFloat, velocity: CGFloat, stride: CGFloat,
                                 at time: TimeInterval, reduceMotion: Bool) -> Bool? {
        let from = progress(at: time)
        let distance = target - from
        self = Self()
        guard !reduceMotion, abs(distance) > 0.00001 else { return target != 0 }
        let duration = 0.13 + 0.20 * min(1, abs(Double(distance)))
        let tangent = stride > 0 && velocity.isFinite
            ? min(3, max(0, velocity / stride * duration / distance)) : 0
        flight = Flight(from: from, to: target, start: time, duration: duration, tangent: tangent)
        return nil
    }

    /// nil = nothing finished; a completion is consumable only once.
    public mutating func finish(at time: TimeInterval) -> Bool? {
        guard let flight, time >= flight.start + flight.duration else { return nil }
        self.flight = nil
        return flight.to != 0
    }
}
