import Foundation

/// A point on the globe in degrees.
public struct GlobePoint: Hashable, Sendable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }
}

/// Where the globe camera should look and how far it should sit when it opens,
/// chosen from the places that actually have known coordinates.
public struct GlobeFraming: Equatable, Sendable {
    /// Camera position in degrees, the same meaning as the globe's
    /// `latitude`/`longitude`.
    public var latitude: Double
    public var longitude: Double
    /// Camera distance in sphere radii: 1 is the surface, larger is further.
    public var distance: Double

    public init(latitude: Double, longitude: Double, distance: Double) {
        self.latitude = latitude
        self.longitude = longitude
        self.distance = distance
    }
}

/// Chooses the opening camera for the globe.
///
/// The framing follows the real spread of the places with known coordinates:
/// one city opens at city zoom, several cities open far enough out to fit all
/// of them, and nothing known falls back to the whole world. It never invents
/// coordinates; unknown places are simply not part of the framing.
public enum GlobeFramingCalculator {
    /// Camera distance at which the whole planet fills the screen, matching
    /// the globe's own world view.
    public static let worldDistance = 2.4
    /// The closest the camera goes, and the zoom used for a single city.
    public static let cityDistance = 1.3
    /// How much of the half view the furthest place may use, leaving a margin
    /// so it is never on the rim.
    static let usableHalfView = 0.8
    /// Half the vertical field of view, in radians, matching the renderer's
    /// `tanHalfFov` of 0.4142.
    static let tanHalfFov = 0.4142
    /// Two places within this many degrees count as one city cluster: about
    /// 28 km, so neighbouring towns share a view but separate cities do not.
    public static let clusterDegrees = 0.25

    public static func framing(for points: [GlobePoint],
                               worldDistance: Double = worldDistance,
                               minimumDistance: Double = cityDistance) -> GlobeFraming {
        guard let first = points.first else {
            return GlobeFraming(latitude: 0, longitude: 0, distance: worldDistance)
        }
        let (latitude, longitude) = center(of: points, first: first)
        // How far the furthest place is from the centre, measured on the
        // sphere, which covers both spans, poles and the wrap at once.
        let center = GlobePoint(latitude: latitude, longitude: longitude)
        let halfSpan = points.map { angularDistance(center, $0) }.max() ?? 0
        if halfSpan <= clusterDegrees * Double.pi / 180 / 2 {
            return GlobeFraming(latitude: latitude, longitude: longitude, distance: minimumDistance)
        }
        let distance = distanceToFit(halfSpan)
        return GlobeFraming(latitude: latitude, longitude: longitude,
                            distance: min(max(distance, minimumDistance), worldDistance))
    }

    /// The camera distance that keeps a place `halfSpan` radians from the
    /// centre inside most of the view.
    static func distanceToFit(_ halfSpan: Double) -> Double {
        let sinSpan = sin(halfSpan)
        let cosSpan = cos(halfSpan)
        return (sinSpan + tanHalfFov * usableHalfView * cosSpan) / (tanHalfFov * usableHalfView)
    }

    /// The latitude and longitude the bounding box of `points` is centred on,
    /// measured the short way around the meridian.
    static func center(of points: [GlobePoint], first: GlobePoint) -> (latitude: Double, longitude: Double) {
        // The tightest box that still contains every place, so points on both
        // sides of the 180th meridian are measured the short way around.
        var minLatitude = first.latitude
        var maxLatitude = first.latitude
        var minLongitude = first.longitude
        var maxLongitude = first.longitude
        for point in points {
            minLatitude = min(minLatitude, point.latitude)
            maxLatitude = max(maxLatitude, point.latitude)
            minLongitude = min(minLongitude, point.longitude)
            maxLongitude = max(maxLongitude, point.longitude)
        }
        // Longitudes wrap, so a spread wider than half the world is really
        // the gap on the other side: re-measure around the empty side.
        if maxLongitude - minLongitude > 180 {
            let shifted = points.map { $0.longitude < 0 ? $0.longitude + 360 : $0.longitude }
            let low = shifted.min() ?? 0
            let high = shifted.max() ?? 0
            minLongitude = low
            maxLongitude = high
        }
        let centerLatitude = (minLatitude + maxLatitude) / 2
        var centerLongitude = (minLongitude + maxLongitude) / 2
        if centerLongitude > 180 { centerLongitude -= 360 }
        return (clamp(centerLatitude, -89, 89), centerLongitude)
    }

    /// Great-circle angle between two points, in radians.
    public static func angularDistance(_ a: GlobePoint, _ b: GlobePoint) -> Double {
        let radians = Double.pi / 180
        let lat1 = a.latitude * radians
        let lat2 = b.latitude * radians
        let deltaLat = (b.latitude - a.latitude) * radians
        let deltaLon = (b.longitude - a.longitude) * radians
        let h = sin(deltaLat / 2) * sin(deltaLat / 2)
            + cos(lat1) * cos(lat2) * sin(deltaLon / 2) * sin(deltaLon / 2)
        return 2 * atan2(sqrt(h), sqrt(max(0, 1 - h)))
    }

    private static func clamp(_ value: Double, _ low: Double, _ high: Double) -> Double {
        min(max(value, low), high)
    }
}
