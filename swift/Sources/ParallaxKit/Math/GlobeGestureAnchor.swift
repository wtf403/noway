import Foundation
import MapKit
import simd

/// Camera geometry used by the interactive Metal globe, not a degrees-per-pixel approximation.
public enum GlobeGestureAnchor {
    // The live native map is already mounted. Spend at most ten display samples
    // correcting the anchor, never waiting for the network or a rendered tile.
    public static let maximumHandoffSamples = 10
    public static func scaleSettling(at sample: Int) -> Bool { sample >= maximumHandoffSamples - 3 }

    /// The 4096-wide atlas has 4096/(2π) texels per radian at the equator.
    /// Leave detailed zoom to MapKit before a texel grows beyond ~2 logical
    /// points on a phone. Keep a useful overview on short/large screens.
    public static func minimumAtlasDistance(height: Double) -> Double {
        min(2.05,max(1.65,1 + height * 0.55 * .pi / (4096 * GlobeProjection.tanHalfFov)))
    }

    public static func surface(at p: CGPoint, in bounds: CGRect, camera: GlobeFraming) -> GlobePoint? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        return GlobeProjection.surfacePoint(x: 2 * (p.x-bounds.minX)/bounds.width-1,
            y: 1-2*(p.y-bounds.minY)/bounds.height, camera: camera, aspect: bounds.width/bounds.height)
    }

    /// A tap only focuses a place once the camera is close to the surface.
    /// On the whole-globe view a tap reads as scrolling the world under the
    /// finger, so it is left to dragging and pinching instead.
    public static let maximumTapDistance = 1.8

    public static func tapSurface(at p: CGPoint, in bounds: CGRect, camera: GlobeFraming) -> GlobePoint? {
        guard camera.distance <= maximumTapDistance else { return nil }
        return surface(at: p, in: bounds, camera: camera)
    }

    /// Sample local geographic scale at the actual anchor, not at screen center.
    /// The geometric mean of the two axes is stable across aspect ratios.
    public static func metersPerPoint(at p: CGPoint, in bounds: CGRect,
                                      coordinate: (CGPoint) -> CLLocationCoordinate2D?) -> Double? {
        let q = CGPoint(x: min(max(p.x,bounds.minX+5),bounds.maxX-5),
                        y: min(max(p.y,bounds.minY+5),bounds.maxY-5))
        guard bounds.width >= 10, bounds.height >= 10 else { return nil }
        func span(_ x: CGFloat, _ y: CGFloat) -> Double? {
            guard let a = coordinate(CGPoint(x:q.x-x,y:q.y-y)),
                  let b = coordinate(CGPoint(x:q.x+x,y:q.y+y)),
                  CLLocationCoordinate2DIsValid(a), CLLocationCoordinate2DIsValid(b) else { return nil }
            return CLLocation(latitude:a.latitude,longitude:a.longitude)
                .distance(from: CLLocation(latitude:b.latitude,longitude:b.longitude)) / 10
        }
        guard let x = span(5,0), let y = span(0,5), x > 0, y > 0 else { return nil }
        return sqrt(x*y)
    }

    public static func metersPerPoint(at p: CGPoint, in bounds: CGRect, camera: GlobeFraming) -> Double? {
        metersPerPoint(at: p,in: bounds) { point in
            surface(at: point,in: bounds,camera: camera).map { .init(latitude:$0.latitude,longitude:$0.longitude) }
        }
    }

    /// Find a globe camera with both the existing map scale and the pinch anchor.
    /// A target near the limb can become unrepresentable; keep the best valid camera.
    public static func matchingCamera(target: GlobePoint, at p: CGPoint, in bounds: CGRect,
                                      metersPerPoint goal: Double?, defaultDistance: Double) -> GlobeFraming? {
        let center = GlobeFraming(latitude: target.latitude,longitude: target.longitude,distance:defaultDistance)
        let minimum = minimumAtlasDistance(height: bounds.height)
        var range = max(minimum,defaultDistance)
        var best: GlobeFraming?
        var bestError = Double.infinity
        func sample(_ range: Double) -> Double? {
            let options = cameras(holding:target,at:p,in:bounds,distance:range,previous:center)
            var closest: Double?
            for camera in options {
                guard let goal else { best = camera; bestError = 0; return 0 }
                guard let scale = metersPerPoint(at:p,in:bounds,camera:camera) else { continue }
                let error = log(goal/scale)
                if abs(error) < bestError { best = camera; bestError = abs(error) }
                if closest.map({ abs(error) < abs($0) }) ?? true { closest = error }
            }
            return closest
        }
        // Try the usual monotonic region first, then bracket the fit when
        // polar or limb geometry makes a fixed-point update oscillate.
        for _ in 0..<8 {
            guard let error = sample(range), abs(error) >= 0.02 else { break }
            let adjusted = min(8,max(minimum,1+(range-1)*min(1.6,max(0.65,exp(error)))))
            if abs(adjusted-range) < 1e-4 { break }
            range = adjusted
        }
        if bestError < 0.02 { return best }
        var previous: (range: Double, error: Double)?
        func bracket(_ last: (range: Double, error: Double), _ next: Double, _ error: Double) {
            guard last.error.sign != error.sign else { return }
            var low = last.range, high = next
            for _ in 0..<12 {
                let mid = (low+high)/2
                guard let e = sample(mid) else { high = mid; continue }
                if e.sign == last.error.sign { low = mid } else { high = mid }
                if bestError < 0.02 { return }
            }
        }
        for n in 0...32 {
            let trial = 1 + (minimum-1)*pow(7/(minimum-1), Double(n)/32)
            if let error = sample(trial) {
                if let last = previous { bracket(last,trial,error) }
                previous = (trial,error)
            } else if let last = previous {
                // A domain boundary can fall between samples near a pole.
                // Approach the edge from the valid side before abandoning it.
                var low = last.range, high = trial
                for _ in 0..<12 {
                    let mid = (low+high)/2
                    if let error = sample(mid) { low = mid; bracket(last,mid,error) }
                    else { high = mid }
                    if bestError < 0.02 { break }
                }
                previous = nil
            }
            if bestError < 0.02 { return best }
        }
        return best
    }

    /// Keep a fixed world point under the moving pinch midpoint as distance changes.
    /// The local hit is east, north, radial in the camera basis. Solve its latitude
    /// analytically, and then rotate its longitude; no discontinuity at the date line.
    public static func camera(holding target: GlobePoint, at p: CGPoint, in bounds: CGRect,
                              distance: Double, previous: GlobeFraming) -> GlobeFraming? {
        cameras(holding:target,at:p,in:bounds,distance:distance,previous:previous).first
    }

    /// One pinch update can never swing the globe more than this, in degrees.
    /// Holding a point near the limb or a pole under the fingers needs a huge
    /// rotation for a small distance change, so an aggressive pinch would
    /// otherwise teleport the world between frames.
    public static let maximumPinchStepDegrees = 2.5

    /// The anchored camera, rate-limited toward the exact one. Stability wins
    /// over a perfect anchor: the point may drift a little under the fingers
    /// rather than the globe jumping.
    public static func pinchCamera(holding target: GlobePoint, at p: CGPoint, in bounds: CGRect,
                                   distance: Double, previous: GlobeFraming) -> GlobeFraming {
        guard let exact = camera(holding:target,at:p,in:bounds,distance:distance,previous:previous)
        else { return GlobeFraming(latitude:previous.latitude,longitude:previous.longitude,distance:distance) }
        let from = GlobePoint(latitude:previous.latitude,longitude:previous.longitude)
        let to = GlobePoint(latitude:exact.latitude,longitude:exact.longitude)
        let swing = GlobeFramingCalculator.angularDistance(from,to) * 180 / .pi
        guard swing > maximumPinchStepDegrees else { return exact }
        let limited = flight(from:from,to:to,progress:maximumPinchStepDegrees/swing)
        return GlobeFraming(latitude:limited.latitude,longitude:limited.longitude,distance:distance)
    }

    private static func cameras(holding target: GlobePoint, at p: CGPoint, in bounds: CGRect,
                                distance: Double, previous: GlobeFraming) -> [GlobeFraming] {
        guard let local = surface(at:p,in:bounds,camera:.init(latitude:0,longitude:0,distance:distance))
        else { return [] }
        let v = GlobeProjection.vector(local), rad = Double.pi / 180
        let ratio = sin(target.latitude*rad) / hypot(v.y,v.z)
        guard ratio.isFinite, abs(ratio) <= 1 + 1e-10 else { return [] }
        let a = asin(min(1,max(-1,ratio))), offset = atan2(v.y,v.z)
        return [a-offset,.pi-a-offset,-.pi-a-offset].filter { abs($0) <= 89.99*rad }
            .sorted { abs($0/rad-previous.latitude) < abs($1/rad-previous.latitude) }
            .map { lat in
                let lon = target.longitude - atan2(v.x,v.z*cos(lat)-v.y*sin(lat))/rad
                return GlobeFraming(latitude:lat/rad,longitude:GlobeProjection.wrappedLongitude(lon),distance:distance)
            }
    }

    /// Rotate along the short great-circle arc, even across +180/-180. An
    /// exactly antipodal choice has no unique path; pick a stable tangent.
    public static func flight(from start: GlobePoint, to end: GlobePoint, progress: Double) -> GlobePoint {
        if progress <= 0 { return start }; if progress >= 1 { return end }
        let a = GlobeProjection.vector(start), b = GlobeProjection.vector(end)
        let c = max(-1,min(1,dot(a,b))), delta = b-a*c
        if c > 1-1e-14 { return end }
        let tangent = length(delta) > 1e-10 ? normalize(delta) :
            normalize(cross(a, abs(a.y) > 0.8 ? SIMD3<Double>(1,0,0) : SIMD3<Double>(0,1,0)))
        let phase = acos(c)*progress, v = a*cos(phase)+tangent*sin(phase)
        return .init(latitude: asin(max(-1,min(1,v.y)))*180 / .pi, longitude: atan2(v.x,v.z)*180 / .pi)
    }

    /// The map only opens the memory after its camera has actually arrived;
    /// geodesic distance treats markers at ±180 as neighbors.
    public static func arrived(camera: CLLocationCoordinate2D,distance: Double,
                               destination: CLLocationCoordinate2D,targetDistance: Double) -> Bool {
        guard CLLocationCoordinate2DIsValid(camera), CLLocationCoordinate2DIsValid(destination),
              abs(distance-targetDistance) < 70 else { return false }
        let a = CLLocation(latitude: camera.latitude,longitude: camera.longitude)
        let b = CLLocation(latitude: destination.latitude,longitude: destination.longitude)
        return a.distance(from:b) < 12
    }

    /// Correct using *MapKit's measured projection* at the finger position,
    /// not the globe's FOV or a presumed MapKit altitude/viewport ratio.
    public static func mapCenter(current: CLLocationCoordinate2D, underFinger: CLLocationCoordinate2D,
                                 wanted: CLLocationCoordinate2D) -> CLLocationCoordinate2D? {
        guard [current,underFinger,wanted].allSatisfy(CLLocationCoordinate2DIsValid) else { return nil }
        let size = MKMapRect.world.size.width
        let a = MKMapPoint(current), b = MKMapPoint(underFinger), c = MKMapPoint(wanted)
        var dx = (c.x-b.x).truncatingRemainder(dividingBy:size)
        if dx > size/2 { dx -= size }; if dx < -size/2 { dx += size }
        let rawX = (a.x+dx).truncatingRemainder(dividingBy:size)
        let y = max(1,min(size-1,a.y+c.y-b.y))
        guard rawX.isFinite, y.isFinite else { return nil }
        return MKMapPoint(x:rawX < 0 ? rawX+size : rawX,y:y).coordinate
    }
}

/// Passive intent gate: camera changes alone (pan, rotation, inertia or a
/// programmatic move) can never open the globe, even at the native zoom cap.
public struct GlobeZoomOutIntent {
    private var highestSpan = 0.0
    private var previousSpan: Double?
    private var contracting = false
    private var consumed = false

    public init() {}
    public mutating func observe(span: Double) {
        guard span.isFinite, span > 0 else { self = Self(); return }
        if let previousSpan, span != previousSpan { contracting = span < previousSpan }
        highestSpan = max(highestSpan, span)
        previousSpan = span
    }
    public func wantsGlobe(distance: Double, worldDistance: Double) -> Bool {
        guard !consumed, contracting, let previousSpan, worldDistance.isFinite,
              distance.isFinite, worldDistance > 0, distance >= worldDistance * 0.78 else { return false }
        return highestSpan - previousSpan >= max(6, highestSpan * 0.08)
    }
    public mutating func consume() { consumed = true }
}
