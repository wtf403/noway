import Foundation
import CoreLocation

/// A display hint only. Callers must check current authorization before accessing
/// storage; a cached point is never used in place of a newly requested GPS fix.
public struct AuthorizedLocationFix: Codable, Equatable, Sendable {
    public let latitude: Double, longitude: Double, accuracy: Double
    public let timestamp: Date
    public init(latitude: Double,longitude: Double,accuracy: Double,timestamp: Date) {
        self.latitude = latitude; self.longitude = longitude; self.accuracy = accuracy; self.timestamp = timestamp
    }
    public var coordinate: CLLocationCoordinate2D { .init(latitude:latitude,longitude:longitude) }
    public func usable(now: Date = .now, maxAge: TimeInterval = 1800,
                       maxAccuracy: Double = 1500) -> Bool {
        let age = now.timeIntervalSince(timestamp)
        return latitude.isFinite && longitude.isFinite && CLLocationCoordinate2DIsValid(coordinate)
            && accuracy.isFinite && accuracy >= 0 && accuracy <= maxAccuracy && age >= -5 && age <= maxAge
    }
    public func materiallyDiffers(from other: Self) -> Bool {
        let a = CLLocation(latitude:latitude,longitude:longitude)
        let b = CLLocation(latitude:other.latitude,longitude:other.longitude)
        return a.distance(from:b) > max(100,accuracy,other.accuracy)
    }
}

/// The tap owns the camera until its first movement finishes or a new action
/// supersedes it. A later location callback must never pull the camera back.
public struct LocationFocusSession: Equatable, Sendable {
    public let startedAt: Date
    public private(set) var destination: AuthorizedLocationFix?
    public private(set) var mayRefine = false

    public init(startedAt: Date = .now) { self.startedAt = startedAt }

    public mutating func useWarm(_ fix: AuthorizedLocationFix) {
        destination = fix
        mayRefine = true
    }

    /// Only a newer, materially different, better fix received while the
    /// original warm flight is still underway can steer that flight.
    public mutating func refine(with fix: AuthorizedLocationFix, at now: Date = .now) -> Bool {
        guard mayRefine, let previous = destination, now.timeIntervalSince(startedAt) <= 0.65,
              fix.timestamp > previous.timestamp, fix.usable(now:now,maxAge:15,maxAccuracy:25_000),
              (fix.accuracy <= previous.accuracy*1.25 || now.timeIntervalSince(previous.timestamp) > 60)
        else { return false }
        mayRefine = false
        guard fix.materiallyDiffers(from:previous) else { return false }
        destination = fix
        return true
    }

    public mutating func finish() { mayRefine = false }
}
