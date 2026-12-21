#if os(iOS)
import CoreLocation
import ParallaxKit
import SwiftUI

/// Asks for "while using the app" location access and keeps the latest fix,
/// so the map can show where the person is and start centered on them.
@MainActor
@Observable
final class NowayUserLocation: NSObject {
    enum DiagnosticFixture: String {
        case warm, denied, noFix
        static var globeTest: Self? {
            #if DEBUG
            let args = ProcessInfo.processInfo.arguments
            if args.contains("--noway-preview"),
               let flag = args.first(where:{ $0.hasPrefix("--noway-globe-location-test=") }) {
                return Self(rawValue:String(flag.dropFirst("--noway-globe-location-test=".count)))
            }
            #endif
            return nil
        }
    }

    private let diagnostic: DiagnosticFixture?
    private let manager = CLLocationManager()
    private(set) var coordinate: CLLocationCoordinate2D?
    private(set) var isDenied = false
    /// True while a fix is being requested, so callers can show progress.
    private(set) var isRequesting = false
    private(set) var authorizationStatus: CLAuthorizationStatus
    /// Requests waiting for the same fix, so a second caller joins the first
    /// request instead of getting an empty answer.
    private struct Waiter {
        let id: UUID
        let allowApproximate: Bool
        let continuation: CheckedContinuation<AuthorizedLocationFix?, Never>
    }
    @ObservationIgnored private var pending: [Waiter] = []
    /// True while waiting for the system's answer to the permission prompt;
    /// managers that already have access get a fix requested right away.
    @ObservationIgnored private var awaitingAuthorization = false
    /// True while the map is on screen, so fixes stay warm and the next
    /// request is instant instead of waiting for a cold GPS fix.
    @ObservationIgnored private var isTracking = false
    /// When the last accepted fix arrived, so a stale fix from a previous
    /// session is not mistaken for a fresh one.
    private(set) var latest: AuthorizedLocationFix?
    @ObservationIgnored private var wantsTracking = false
    @ObservationIgnored private var trackingAccuracy: CLAccuracyAuthorization?
    @ObservationIgnored private var precisionRevokedAt: Date?
    @ObservationIgnored private var lastPersisted: AuthorizedLocationFix?
    private var cacheURL: URL { URL.cachesDirectory.appendingPathComponent("noway-last-map-fix.json") }
    private var authorized: Bool {
        manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorizedWhenInUse
    }

    private func sample(_ value: CLLocation) -> AuthorizedLocationFix {
        .init(latitude: value.coordinate.latitude, longitude: value.coordinate.longitude,
              accuracy: value.horizontalAccuracy, timestamp: value.timestamp)
    }
    /// CLLocationManager can already have a valid system fix before delivering
    /// its first callback. No prompting, network lookup or waiting on this path.
    func immediatelyAvailable(maxAge: TimeInterval = 1800, allowApproximate: Bool = false) -> AuthorizedLocationFix? {
        if let diagnostic {
            guard diagnostic == .warm else { return nil }
            let fix = AuthorizedLocationFix(latitude:-33.8688,longitude:151.2093,accuracy:30,timestamp:.now)
            latest = fix; coordinate = fix.coordinate
            return fix
        }
        guard authorized else { clearCache(); return nil }
        let accuracy = manager.accuracyAuthorization
        // Never expose previously authorized precision after a downgrade.
        // On this path only use a new callback observed in reduced mode.
        if accuracy != .fullAccuracy {
            guard trackingAccuracy == accuracy, let latest,
                  latest.usable(maxAge:min(60,maxAge),maxAccuracy:allowApproximate ? 25_000 : 1500) else { return nil }
            return latest
        }
        let system = manager.location.map(sample)
        // Prefer live data; touch the disk only for a genuinely cold start.
        if let warm = [system,latest].compactMap({ $0 }).filter({ $0.usable(maxAge:maxAge) })
            .max(by: { $0.timestamp < $1.timestamp }) {
            latest = warm; coordinate = warm.coordinate
            return warm
        }
        guard let data = try? Data(contentsOf:cacheURL),
              let saved = try? JSONDecoder().decode(AuthorizedLocationFix.self,from:data),
              saved.usable(maxAge:maxAge) else { return nil }
        latest = saved; coordinate = saved.coordinate
        return saved
    }
    private func adoptAccuracy(_ accuracy: CLAccuracyAuthorization) {
        guard trackingAccuracy != accuracy else { return }
        precisionRevokedAt = trackingAccuracy == .fullAccuracy && accuracy != .fullAccuracy ? .now : nil
        if accuracy != .fullAccuracy || trackingAccuracy != nil { clearCache() }
        trackingAccuracy = accuracy
    }
    private func clearCache() {
        latest = nil; coordinate = nil; lastPersisted = nil
        try? FileManager.default.removeItem(at: cacheURL)
    }
    private func revoke() {
        isDenied = true; clearCache(); stop()
    }

    init(diagnostic: DiagnosticFixture? = nil) {
        self.diagnostic = diagnostic
        authorizationStatus = diagnostic.map { $0 == .denied ? .denied : .authorizedWhenInUse }
            ?? CLLocationManager().authorizationStatus
        super.init()
        if diagnostic != nil {
            isDenied = diagnostic == .denied
        } else {
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        }
    }

    /// Called when the map opens: prompts the first time, then resumes
    /// updates if access was already granted.
    func start() {
        guard diagnostic == nil else { return }
        wantsTracking = true
        switch manager.authorizationStatus {
        case .notDetermined:
            if awaitingAuthorization { return }
            awaitingAuthorization = true
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            isDenied = false
            beginTracking()
        case .denied, .restricted:
            revoke()
        @unknown default:
            revoke()
        }
    }

    /// Starts updates only when access was already granted: no permission
    /// prompt and no waiting for a fix. Called while the camera is open so a
    /// place screen that opens next has a warm position instead of a cold GPS
    /// wait and a spinning current-location indicator.
    func prewarm() {
        guard diagnostic == nil else { return }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            wantsTracking = true
            isDenied = false
            beginTracking()
        default:
            break
        }
    }

    /// Stops the continuous updates when the map goes away. The last fix is
    /// kept, so the next request can answer from it immediately.
    func stop() {
        wantsTracking = false
        isTracking = false
        if diagnostic == nil { manager.stopUpdatingLocation() }
        finishAllRequests()
    }

    /// Waits for a real fix instead of guessing with a short sleep.
    ///
    /// Returns the cached coordinate unless `refresh` is true. `nil` means
    /// access is denied or no fix arrived before the timeout.
    func currentCoordinate(refresh: Bool = false, timeout: Duration = .seconds(8),
                           maxAge: TimeInterval = 60) async -> CLLocationCoordinate2D? {
        await currentFix(refresh:refresh,timeout:timeout,maxAge:maxAge,allowApproximate:false)?.coordinate
    }

    func currentFix(refresh: Bool = false, timeout: Duration = .seconds(8),
                    maxAge: TimeInterval = 60, allowApproximate: Bool) async -> AuthorizedLocationFix? {
        if !refresh, let fix = immediatelyAvailable(maxAge:maxAge,allowApproximate:allowApproximate) { return fix }
        if diagnostic != nil {
            if isDenied { return nil }
            isRequesting = true
            defer { isRequesting = false }
            try? await Task.sleep(for:.milliseconds(220))
            return nil
        }
        switch manager.authorizationStatus {
        case .denied, .restricted: revoke(); return nil
        default: break
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { wait in
                guard !Task.isCancelled else { wait.resume(returning:nil); return }
                pending.append(Waiter(id:id,allowApproximate:allowApproximate,continuation:wait))
                isRequesting = true
                start()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for:timeout)
                    self?.finish(id:id,fix:nil)
                }
            }
        } onCancel: { Task { @MainActor [weak self] in self?.finish(id:id,fix:nil) } }
    }

    /// Prompts for "while using the app" access, e.g. from Settings.
    func requestAuthorization() {
        awaitingAuthorization = true
        manager.requestWhenInUseAuthorization()
    }

    private func finish(id: UUID, fix: AuthorizedLocationFix?) {
        guard let i = pending.firstIndex(where:{ $0.id == id }) else { return }
        let waiter = pending.remove(at:i)
        isRequesting = !pending.isEmpty
        waiter.continuation.resume(returning:fix)
    }

    private func finishAllRequests() {
        for waiter in pending { finish(id:waiter.id,fix:nil) }
    }

    /// Keeps location updates running while the map is visible, so pressing
    /// My Location does not have to wait for a cold fix.
    private func beginTracking() {
        guard !isTracking else { return }
        isTracking = true
        manager.startUpdatingLocation()
    }
}

extension NowayUserLocation: @preconcurrency CLLocationManagerDelegate {
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        if manager.authorizationStatus != .notDetermined {
            awaitingAuthorization = false
        }
        switch manager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            isDenied = false
            adoptAccuracy(manager.accuracyAuthorization)
            if wantsTracking { beginTracking() }
        case .denied, .restricted:
            revoke()
        default:
            clearCache()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard authorized, wantsTracking else { return }
        let accuracy = manager.accuracyAuthorization
        adoptAccuracy(accuracy)
        guard let fix = locations.map(sample)
            .filter({ $0.usable(maxAge:30,maxAccuracy:accuracy == .fullAccuracy ? 1500 : 25_000)
                && $0.timestamp >= (precisionRevokedAt ?? .distantPast) })
            .max(by:{ $0.timestamp < $1.timestamp })
        else { return }
        if let latest, latest.timestamp > fix.timestamp { return }
        latest = fix
        coordinate = fix.coordinate
        if manager.accuracyAuthorization == .fullAccuracy,
           lastPersisted.map({ fix.timestamp.timeIntervalSince($0.timestamp) > 30 || fix.materiallyDiffers(from: $0) }) ?? true,
           let data = try? JSONEncoder().encode(fix) {
            // Caches is local, excluded from device backups and purgeable.
            if (try? data.write(to: cacheURL, options: [.atomic, .completeFileProtection])) != nil { lastPersisted = fix }
        }
        for waiter in pending where waiter.allowApproximate || fix.accuracy <= 1500 {
            finish(id:waiter.id,fix:fix)
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if (error as? CLError)?.code == .denied {
            revoke()
        }
    }
}
#endif
