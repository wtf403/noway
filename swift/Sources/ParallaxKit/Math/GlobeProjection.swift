import Foundation
import simd

/// Projects a place on the globe's surface the same way the globe shader
/// builds its camera rays, so a label drawn in UIKit lands exactly on the
/// point the sphere shows.
public enum GlobeProjection {
    /// The renderer's vertical half field of view (`tanHalfFov` in the shader).
    public static let tanHalfFov = 0.4142

    /// Unit vector for a point in degrees.
    static func vector(_ point: GlobePoint) -> SIMD3<Double> {
        let latitude = point.latitude * .pi / 180
        let longitude = point.longitude * .pi / 180
        return SIMD3(cos(latitude) * sin(longitude), sin(latitude), cos(latitude) * cos(longitude))
    }

    /// The coordinate drawn underneath a gesture, in the shader's normalized
    /// screen space (+y is up). Unlike guessing from a drag, this is the
    /// near intersection of the actual camera ray with the unit globe.
    public static func surfacePoint(x: Double, y: Double, camera: GlobeFraming,
                                    aspect: Double) -> GlobePoint? {
        guard x.isFinite, y.isFinite, abs(x) <= 1, abs(y) <= 1,
              camera.latitude.isFinite, camera.longitude.isFinite,
              camera.distance.isFinite, camera.distance > 1, aspect > 0, aspect.isFinite else { return nil }
        let radial = vector(GlobePoint(latitude: camera.latitude, longitude: camera.longitude))
        let eye = radial * camera.distance
        let forward = -radial
        let right = normalize(cross(forward, SIMD3<Double>(0, 1, 0)))
        let up = cross(right, forward)
        let ray = normalize(forward + right * (x * aspect * tanHalfFov) + up * (y * tanHalfFov))
        let b = dot(eye, ray)
        let discriminant = b * b - (dot(eye, eye) - 1)
        guard discriminant >= 0 else { return nil }
        let t = -b - sqrt(discriminant)
        guard t > 0 else { return nil }
        let hit = eye + ray * t
        return GlobePoint(latitude: asin(max(-1, min(1, hit.y))) * 180 / .pi,
                          longitude: atan2(hit.x, hit.z) * 180 / .pi)
    }

    /// The Metal renderer accepts any number of turns; MapKit does not.
    public static func wrappedLongitude(_ degrees: Double) -> Double {
        let wrapped = degrees.truncatingRemainder(dividingBy: 360)
        return wrapped > 180 ? wrapped - 360 : (wrapped < -180 ? wrapped + 360 : wrapped)
    }

    /// True when the point is on the part of the sphere the camera can see.
    ///
    /// A point on the surface is visible exactly when it faces the camera:
    /// its normal (`point`) points back toward the eye, so `dot(eye, point)`
    /// is greater than the sphere's radius squared. Testing against the
    /// camera direction instead would show half the sphere, including places
    /// hidden behind the horizon.
    public static func isVisible(_ point: GlobePoint,
                                 cameraLatitude: Double,
                                 cameraLongitude: Double,
                                 distance: Double) -> Bool {
        let direction = vector(GlobePoint(latitude: cameraLatitude, longitude: cameraLongitude))
        return dot(direction * distance, vector(point)) > 1.0
    }

    /// Keep the complete label visible for a genuinely on-screen coordinate.
    /// Offscreen anchors must disappear, not masquerade as locations on the edge.
    public static func markerCenter(x: Double, y: Double, viewport: CGRect, size: CGSize) -> CGPoint? {
        guard x.isFinite, y.isFinite, abs(x) <= 1, abs(y) <= 1,
              size.width <= viewport.width, size.height <= viewport.height else { return nil }
        let px = viewport.minX + (1 + x) * viewport.width / 2
        let py = viewport.minY + (1 - y) * viewport.height / 2
        return CGPoint(x: max(viewport.minX + size.width / 2, min(px, viewport.maxX - size.width / 2)),
                       y: max(viewport.minY + size.height / 2, min(py, viewport.maxY - size.height / 2)))
    }

    /// Normalised screen offset for the point, or nil when it is hidden.
    /// `x` and `y` are in the same units as the shader's `p`: -1 is the left
    /// or bottom edge and 1 the right or top edge.
    public static func project(_ point: GlobePoint,
                               cameraLatitude: Double,
                               cameraLongitude: Double,
                               distance: Double,
                               aspect: Double) -> (x: Double, y: Double, depth: Double)? {
        let direction = vector(GlobePoint(latitude: cameraLatitude, longitude: cameraLongitude))
        let eye = direction * distance
        let surface = vector(point)
        guard dot(eye, surface) > 1.0 else { return nil }
        let forward = -direction
        let right = normalize(cross(forward, SIMD3<Double>(0, 1, 0)))
        let up = cross(right, forward)
        let relative = surface - eye
        let depth = dot(relative, forward)
        guard depth > 0 else { return nil }
        let x = dot(relative, right) / (depth * tanHalfFov * max(aspect, 0.0001))
        let y = dot(relative, up) / (depth * tanHalfFov)
        return (x, y, depth)
    }
}
