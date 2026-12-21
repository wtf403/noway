#if os(iOS)
import MapKit
import OSLog
import ParallaxKit
import SwiftUI

/// A coordinate that can be cached in AppStorage.
struct NowayCoordinate: Codable, Hashable {
    var latitude: Double
    var longitude: Double

    init(_ coordinate: CLLocationCoordinate2D) {
        latitude = coordinate.latitude
        longitude = coordinate.longitude
    }

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// Verified coordinates for cities the app already names, so the globe never
/// invents a location. Other city names are resolved by MapKit and cached.
enum NowayCityCatalogue {
    private static func place(_ latitude: Double, _ longitude: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    static let coordinates: [String: CLLocationCoordinate2D] = [
        "Amsterdam": place(52.3676, 4.9041),
        "Barcelona": place(41.3874, 2.1686),
        "Berlin": place(52.5200, 13.4050),
        "Dubai": place(25.2048, 55.2708),
        "Istanbul": place(41.0082, 28.9784),
        "Lisbon": place(38.7223, -9.1393),
        "London": place(51.5074, -0.1278),
        "Madrid": place(40.4168, -3.7038),
        "Moscow": place(55.7558, 37.6173),
        "New York": place(40.7128, -74.0060),
        "Paris": place(48.8566, 2.3522),
        "Prague": place(50.0755, 14.4378),
        "Riyadh": place(24.7136, 46.6753),
        "Rome": place(41.9028, 12.4964),
        "Seoul": place(37.5665, 126.9780),
        "Shanghai": place(31.2304, 121.4737),
        "Singapore": place(1.3521, 103.8198),
        "Sydney": place(-33.8688, 151.2093),
        "Tokyo": place(35.6762, 139.6503),
        "Vienna": place(48.2082, 16.3738),
        "Warsaw": place(52.2297, 21.0122),
        "Zurich": place(47.3769, 8.5417),
    ]

    static func coordinate(for city: String) -> CLLocationCoordinate2D? {
        if let exact = coordinates[city] { return exact }
        return coordinates.first { $0.key.caseInsensitiveCompare(city) == .orderedSame }?.value
    }

    /// The catalogue city closest to a recorded coordinate, so a clip is
    /// filed under a real place instead of an unrelated nearest texture.
    static func nearest(latitude: Double, longitude: Double) -> String? {
        coordinates.min { lhs, rhs in
            func squared(_ coordinate: CLLocationCoordinate2D) -> Double {
                let dLat = coordinate.latitude - latitude
                let dLon = (coordinate.longitude - longitude) * cos(latitude * .pi / 180)
                return dLat * dLat + dLon * dLon
            }
            return squared(lhs.value) < squared(rhs.value)
        }?.key
    }
}

/// A city with at least one memory, once its coordinate is known.
struct NowayPlace: Identifiable, Hashable {
    let city: String
    let point: NowayCoordinate
    let visits: Int
    let latest: Date

    var id: String { city }
    var coordinate: CLLocationCoordinate2D { point.coordinate }
}

/// The Map screen: the real map, fully zoomed out by default. Pulling out past
/// the whole world reveals the globe, and pinching back in returns to the map
/// that was already loading underneath. Places remain compact until explicitly opened.
struct NowayGlobeView: View {
    let memories: [NowayMemory]
    /// The gallery's namespace, so a card can zoom into the viewer it opens.
    var onOpen: (NowayMemory) -> Void = { _ in }

    @AppStorage("noway.placeCoordinates") private var coordinateCache = Data()
    @State private var resolved: [String: NowayCoordinate] = [:]
    /// Off the globe by default: the map is what the screen opens on.
    @State private var showingGlobe = false
    @State private var globeMounted = false
    @State private var globeOpacity = 0.0
    @State private var transitionID = UUID()
    /// Camera for the globe while it is around the map.
    @State private var distance = Self.worldDistance
    @State private var longitude = 10.0
    @State private var latitude = 25.0
    /// Starts on the whole world, exactly like pulling a map all the way out.
    @State private var mapPosition: MapCameraPosition = .rect(MKMapRect.world)
    @State private var userLocation = NowayUserLocation(diagnostic:.globeTest)
    @State private var globeLink = NowayGlobeCameraLink()
    @State private var locationStage = LocationStage.idle
    @State private var globeCameraTimeout: Task<Void,Never>?
    @State private var globeCameraUnavailable = false
    @State private var viewport = NowayMapViewport()
    @State private var handoff: NowayMapHandoff?
    @State private var globeFlight: GlobeCameraFlight?
    @State private var locationWait: Task<Void, Never>?
    @State private var locationFocus: LocationFocusSession?
    @State private var deferredLocation: CLLocationCoordinate2D?
    @State private var locationUnavailable = false
    @State private var focusToken = UUID()
    @State private var markerFlight: Task<Void, Never>?
    @State private var locationDenied = false
    @State private var cityPosterWarmup: Task<Void, Never>?
    @State private var pendingCityID: URL?
    @State private var mapCityMove: MapCityMove?

    private struct MapCityMove {
        let token: UUID
        let memory: NowayMemory
        let destination: MapCamera
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let locationLog = Logger(subsystem:"com.wtf403.parallax",category:"NowayLocationFlow")
    private enum LocationStage: String {
        case idle, tapped, authorizedFix, waitingForFix, denied, noFix, waitingForGlobe, movingGlobe,
             globeCentered, mapCentered, rendererUnavailable, canceled
        var label: String {
            switch self {
            case .idle,.tapped,.authorizedFix: return ""
            case .waitingForFix: return NowayLocalized("Waiting for location")
            case .denied: return NowayLocalized("Location access denied")
            case .noFix: return NowayLocalized("Location unavailable")
            case .waitingForGlobe: return NowayLocalized("Waiting for globe")
            case .movingGlobe: return NowayLocalized("Centering globe")
            case .globeCentered: return NowayLocalized("Globe centered")
            case .mapCentered: return NowayLocalized("Map centered")
            case .rendererUnavailable: return NowayLocalized("Globe camera unavailable")
            case .canceled: return ""
            }
        }
    }

    /// Camera distance at which the whole planet fills the screen.
    private static let worldDistance = 2.4

    private var places: [NowayPlace] {
        Dictionary(grouping: memories.filter { !$0.city.isEmpty }, by: \.city)
            .compactMap { city, items in
                guard let point = resolved[city] else { return nil }
                return NowayPlace(
                    city: city,
                    point: point,
                    visits: items.count,
                    latest: items.map(\.date).max() ?? .now
                )
            }
            .sorted { $0.latest > $1.latest }
    }

    /// Places with their memories, grouped by the same city key.
    private var stops: [NowayMapStop] {
        let byCity = Dictionary(grouping: memories.filter { !$0.city.isEmpty }, by: \.city)
        return places.compactMap { place in
            let items = (byCity[place.city] ?? []).sorted { $0.date > $1.date }
            guard let first = items.first else { return nil }
            let exact = exactPoint(for: first, near: place.point)
            return NowayMapStop(city: place.city, point: exact ?? place.point,
                                memories: [first] + items.dropFirst(),
                                hasExactPoint: exact != nil)
        }
    }

    var body: some View {
        ZStack {
            // The map stays mounted under the globe, so pinching back in
            // shows tiles that are already loaded instead of a cold, blank
            // map. It is centered on the globe's current view the moment the
            // globe appears, and kept centered while the globe is dragged.
            NowayMapPreview(
                stops: stops,
                position: $mapPosition,
                isActive: !globeMounted,
                userLocation: userLocation,
                viewport: viewport, onFirstCamera: applyDeferredLocation,
                handoff: handoff, onReady: finishHandoff,
                onFocus: { coordinate in
                    cancelFocus()
                    recenterMap(on: coordinate)
                },
                onInteraction: cancelFocus,
                onCameraSettled: mapCameraSettled,
                onShowGlobe: showGlobe,
                onOpen: { memory in flyTo(memory) }
            )
            .allowsHitTesting(!globeMounted)
            .accessibilityHidden(globeMounted)
            .ignoresSafeArea()

            if globeMounted {
                GlobeCanvas(
                    distance: $distance,
                    longitude: $longitude,
                    latitude: $latitude,
                    reduceMotion: reduceMotion,
                    onPinchIn: hideGlobe,
                    onInteraction: resumeGlobeInteraction,
                    onFocusPoint: { point in
                        resumeGlobeInteraction()
                        moveGlobeTo(.init(latitude: point.latitude,longitude: point.longitude))
                    },
                    onFirstFrame: firstGlobeFrame,
                    cameraLink: globeLink,
                    userPoint: userLocation.isDenied ? nil : userLocation.coordinate.map {
                        GlobePoint(latitude: $0.latitude, longitude: $0.longitude)
                    },
                    places: stops,
                    onOpen: { memory, _ in flyTo(memory) }
                )
                .ignoresSafeArea()
                .opacity(globeOpacity)
                // A barely visible settle while the globe fades in over the
                // map, so the handover reads as one surface resolving rather
                // than a quick shift between two.
                .scaleEffect(1 + (1 - globeOpacity) * 0.008)
                .allowsHitTesting(showingGlobe)
                .accessibilityHidden(!showingGlobe)
            }

            if places.isEmpty && !globeMounted {
                NowayText("Places you visit will appear here as you add memories.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(14)
                    .glassEffect(.regular, in: .rect(cornerRadius: 18))
                    .padding(24)
            }

            // The same control on both surfaces; over the globe it recenters
            // the globe instead of the map underneath.
            VStack {
                HStack {
                    Spacer()
                    myLocationButton
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)

        }
        .background(Color(uiColor: .systemBackground))
        .task(id: Set(memories.map(\.city))) {
            _ = GlobeRenderer.shared
            if NowayUserLocation.DiagnosticFixture.globeTest != nil, !globeMounted {
                let frame = GlobeFraming(latitude:25,longitude:10,distance:Self.worldDistance)
                showGlobe(frame:frame,sourceCamera:MapCamera(centerCoordinate:.init(latitude:25,longitude:10),distance:9_000_000))
            } else {
                userLocation.start()
            }
            await resolveCoordinates()
        }
        // Keeps the map under the globe loading the region the globe shows,
        // so the handover back to the map never waits for tiles.
        .onChange(of: GlobeFraming(latitude: latitude, longitude: longitude, distance: distance)) { _, _ in
            recenterMapUnderGlobe()
        }
        .onChange(of: userLocation.latest) { _, fix in
            guard var request = locationFocus, let fix, !userLocation.isDenied else { return }
            let shouldRefine = request.refine(with:fix)
            if request != locationFocus { locationFocus = request }
            if shouldRefine { aimAtLocation(fix.coordinate) }
        }
        .onChange(of: userLocation.isDenied) { _, denied in
            if denied && locationFocus != nil { cancelFocus(); setLocationStage(.denied) }
        }
        .onDisappear {
            cancelFocus(); transitionID = UUID(); handoff = nil
            showingGlobe = false; globeMounted = false; globeOpacity = 0
            userLocation.stop()
        }
        .alert(NowayLocalized("Location access"), isPresented: $locationDenied) {
            if let settings = URL(string: UIApplication.openSettingsURLString) {
                Link(NowayLocalized("Open Settings"), destination: settings)
            }
            Button(NowayLocalized("OK"), role: .cancel) {}
        } message: {
            NowayText("Allow location access in Settings to use My Location.")
        }
        .alert(NowayLocalized("Location unavailable"),isPresented:$locationUnavailable) {
            Button(NowayLocalized("OK"),role:.cancel) {}
        } message: {
            NowayText("Your location isn't available right now. Try again when you have a clear view of the sky.")
        }
        .alert(NowayLocalized("Globe camera unavailable"),isPresented:$globeCameraUnavailable) {
            Button(NowayLocalized("OK"),role:.cancel) {}
        } message: {
            NowayText("Your location was found, but the globe did not finish moving. Try My Location again.")
        }
        .accessibilityIdentifier("noway.globe")
    }

    /// Centers the map on the person. Disabled, with the loading spinner
    /// inside it, while a fix is being requested.
    private var myLocationButton: some View {
        NowayMyLocationButton(userLocation:userLocation,waitingForCamera:locationStage == .waitingForGlobe,
                               status:locationStage.label,action:moveToMyLocation)
    }

    private func setLocationStage(_ stage: LocationStage) {
        locationStage = stage
        // Event labels only. No raw fix, location, city, device ID, or timestamp fields.
        Self.locationLog.notice("stage=\(stage.rawValue,privacy:.public) surface=\(globeMounted ? "globe" : "map",privacy:.public)")
    }

    private func cancelFocus() {
        if locationFocus != nil { setLocationStage(.canceled) }
        globeCameraTimeout?.cancel(); globeCameraTimeout = nil
        globeLink.cancel()
        globeFlight = nil
        markerFlight?.cancel(); markerFlight = nil
        locationWait?.cancel(); locationWait = nil
        cityPosterWarmup?.cancel(); cityPosterWarmup = nil
        mapCityMove = nil; pendingCityID = nil
        deferredLocation = nil; locationFocus = nil; focusToken = UUID()
    }

    private func moveToMyLocation() {
        guard !userLocation.isRequesting else { return }
        if showingGlobe && handoff != nil { resumeGlobeInteraction() }
        else { cancelFocus() }
        setLocationStage(.tapped)
        guard !userLocation.isDenied else { setLocationStage(.denied); locationDenied = true; return }
        let token = focusToken
        locationFocus = LocationFocusSession()
        if let fix = userLocation.immediatelyAvailable(allowApproximate:true) {
            locationDenied = false
            locationFocus?.useWarm(fix)
            setLocationStage(.authorizedFix)
            aimAtLocation(fix.coordinate)
            userLocation.start()
            return
        }
        setLocationStage(.waitingForFix)
        locationWait = Task { @MainActor in
            let fix = await userLocation.currentFix(allowApproximate:true)
            guard !Task.isCancelled, token == focusToken else { return }
            locationWait = nil
            guard let fix, !userLocation.isDenied else {
                locationFocus = nil
                locationDenied = userLocation.isDenied
                setLocationStage(locationDenied ? .denied : .noFix)
                locationUnavailable = !locationDenied
                return
            }
            setLocationStage(.authorizedFix)
            aimAtLocation(fix.coordinate)
        }
    }

    private func aimAtLocation(_ coordinate: CLLocationCoordinate2D) {
        // A tap while the first globe frame or map camera is warming must
        // travel on that surface as soon as it is ready, not vanish.
        if (globeMounted && !showingGlobe) || (!globeMounted && viewport.camera == nil) {
            deferredLocation = coordinate
            if globeMounted { setLocationStage(.waitingForGlobe) }
            return
        }
        let token = focusToken
        if showingGlobe {
            setLocationStage(.waitingForGlobe)
            globeCameraTimeout?.cancel()
            globeCameraTimeout = Task { @MainActor in
                do { try await Task.sleep(for:.seconds(2)) } catch { return }
                guard token == focusToken else { return }
                cancelFocus()
                setLocationStage(.rendererUnavailable)
                globeCameraUnavailable = true
            }
            moveGlobeTo(coordinate,onStarted:{
                guard token == focusToken else { return }
                setLocationStage(.movingGlobe)
            }) {
                guard token == focusToken else { return }
                globeCameraTimeout?.cancel(); globeCameraTimeout = nil
                locationFocus = nil
                setLocationStage(.globeCentered)
            }
        } else {
            recenterMap(on:coordinate) {
                guard token == focusToken else { return }
                locationFocus = nil
                setLocationStage(.mapCentered)
            }
        }
    }

    private func applyDeferredLocation() {
        guard let target = deferredLocation, !(globeMounted && !showingGlobe) else { return }
        deferredLocation = nil
        aimAtLocation(target)
    }

    private func recenterMap(on coordinate: CLLocationCoordinate2D, completion: (() -> Void)? = nil) {
        guard let c = viewport.camera, CLLocationCoordinate2DIsValid(coordinate) else { return }
        let target = MapCamera(centerCoordinate: coordinate, distance: c.distance, heading: c.heading, pitch: c.pitch)
        withAnimation(reduceMotion ? nil : .smooth(duration:0.38),completionCriteria:.logicallyComplete) {
            mapPosition = .camera(target)
        } completion: { completion?() }
    }

    /// Hand off a target to the renderer. It owns every intermediate frame,
    /// so a second tap starts at the displayed camera rather than jumping.
    private func moveGlobeTo(_ coordinate: CLLocationCoordinate2D, onStarted: (() -> Void)? = nil,
                             completion: (() -> Void)? = nil) {
        let target = GlobePoint(latitude:min(max(coordinate.latitude,-89.99),89.99),longitude:coordinate.longitude)
        let id = UUID()
        let command = GlobeCameraFlight(id:id,destination:target,reduceMotion:reduceMotion,onStarted:onStarted) {
            guard globeFlight?.id == id else { return }
            globeFlight = nil
            completion?()
        }
        globeFlight = command
        globeLink.send(command)
    }

    /// Wait for the visible camera, then present the actual viewer once.
    /// There is no temporary video layer or second, marker-to-viewer zoom.
    private func flyTo(_ memory: NowayMemory) {
        guard handoff == nil, pendingCityID != memory.id,
              let stop = stops.first(where: { $0.memories.contains(where: { $0.id == memory.id }) })
        else { return }
        let replacingMapMove = mapCityMove != nil
        cancelFocus()
        let token = focusToken
        pendingCityID = memory.id
        cityPosterWarmup = Task { @MainActor in
            guard !Task.isCancelled else { return }
            _ = await NowayCoverImages.image(for: memory)
        }
        markerFlight = Task { @MainActor in
            // A missing renderer frame or clamped camera must not leave a
            // pending selection that can reopen after later navigation.
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard focusToken == token else { return }
            cancelFocus()
        }

        if showingGlobe {
            moveGlobeTo(stop.coordinate) { finishCityMove(memory, token: token) }
        } else {
            let destination = MapCamera(centerCoordinate: stop.coordinate, distance: 560, heading: 0, pitch: 0)
            mapCityMove = MapCityMove(token: token, memory: memory, destination: destination)
            if !replacingMapMove, let camera = viewport.camera, let settled = viewport.settledCamera,
               arrived(camera, at: destination), arrived(settled, at: destination) {
                // MapKit emits no end callback when there is no work to do.
                finishCityMove(memory, token: token)
                return
            }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.42)) {
                mapPosition = .camera(destination)
            }
        }
    }

    private func arrived(_ camera: MapCamera, at destination: MapCamera) -> Bool {
        GlobeGestureAnchor.arrived(camera: camera.centerCoordinate, distance: camera.distance,
                                  destination: destination.centerCoordinate, targetDistance: destination.distance)
    }

    private func mapCameraSettled(_ camera: MapCamera) {
        guard let move = mapCityMove, !globeMounted, arrived(camera, at: move.destination) else { return }
        finishCityMove(move.memory, token: move.token)
    }

    private func finishCityMove(_ memory: NowayMemory, token: UUID) {
        guard focusToken == token, pendingCityID == memory.id else { return }
        // Consume the pending selection before calling out: duplicate or late
        // completion callbacks must never present a second time.
        focusToken = UUID()
        markerFlight?.cancel(); markerFlight = nil
        cityPosterWarmup = nil
        mapCityMove = nil; pendingCityID = nil
        onOpen(memory)
    }

    private func showGlobe(frame: GlobeFraming, sourceCamera: MapCamera) {
        guard !globeMounted, GlobeRenderer.shared != nil else { return }
        cancelFocus()
        transitionID = UUID()
        let id = transitionID
        latitude = min(max(frame.latitude,-89.99),89.99)
        longitude = GlobeProjection.wrappedLongitude(frame.longitude)
        distance = frame.distance
        // Stop native inertia at the exact pose we sampled. Keep the map fully
        // opaque until Metal has presented the globe's first valid frame.
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) {
            mapPosition = .camera(sourceCamera)
            globeOpacity = 0.001
            globeMounted = true
        }
        Task { @MainActor in
            try? await Task.sleep(for:.milliseconds(850))
            guard transitionID == id, !showingGlobe else { return }
            // Renderer unavailable: leave the working native map visible.
            globeMounted = false
            applyDeferredLocation()
        }
    }

    private func firstGlobeFrame() {
        guard globeMounted, !showingGlobe else { return }
        showingGlobe = true
        withAnimation(reduceMotion ? nil : .easeInOut(duration:0.32)) { globeOpacity = 1 }
        applyDeferredLocation()
    }

    private func resumeGlobeInteraction() {
        cancelFocus()
        handoff = nil
        transitionID = UUID()
        if globeOpacity != 1 {
            withAnimation(reduceMotion ? nil : .easeInOut(duration:0.32)) { globeOpacity = 1 }
        }
    }

    private func hideGlobe(focus: GlobePoint, range: Double, windowPoint: CGPoint, scale: Double?) {
        guard showingGlobe, handoff == nil else { return }
        cancelFocus()
        let c = CLLocationCoordinate2D(latitude:focus.latitude,longitude:focus.longitude)
        guard CLLocationCoordinate2DIsValid(c) else { return }
        handoff = NowayMapHandoff(target:c,windowPoint:windowPoint,distance:max(1,(range-1)*6_371_000),
                                  metersPerPoint:scale)
        setMapCamera(focus:focus,range:range)
    }

    private func finishHandoff(_ id: UUID) {
        guard showingGlobe, handoff?.id == id else { return }
        transitionID = id
        withAnimation(reduceMotion ? nil : .easeInOut(duration:0.32),completionCriteria:.logicallyComplete) {
            globeOpacity = 0
        } completion: {
            guard transitionID == id else { return }
            showingGlobe = false; globeMounted = false; handoff = nil
        }
    }

    private func recenterMapUnderGlobe() {
        guard showingGlobe, handoff == nil, globeFlight == nil else { return }
        setMapCamera(focus: GlobePoint(latitude: latitude, longitude: longitude), range: distance)
    }

    private func setMapCamera(focus: GlobePoint, range: Double) {
        let center = CLLocationCoordinate2D(latitude: focus.latitude,
                                           longitude: GlobeProjection.wrappedLongitude(focus.longitude))
        guard CLLocationCoordinate2DIsValid(center), range.isFinite else { return }
        // Altitude above the unit sphere, in Earth metres. Using a camera
        // instead of a clamped region also avoids displacing the requested
        // center around the antimeridian and at high latitudes.
        let meters = max(1, (range - 1) * 6_371_000)
        mapPosition = .camera(MapCamera(centerCoordinate: center, distance: meters,
                                        heading: 0, pitch: 0))
    }

    /// The clip's own coordinate when the camera recorded one and it agrees
    /// with the city it is listed under. A memory moved to another city never
    /// gets a pinpoint in the old one.
    private func exactPoint(for memory: NowayMemory, near city: NowayCoordinate) -> NowayCoordinate? {
        guard let location = memory.recordedLocation else { return nil }
        let point = CLLocation(latitude: location.latitude, longitude: location.longitude)
        let center = CLLocation(latitude: city.latitude, longitude: city.longitude)
        guard point.distance(from: center) <= 150_000 else { return nil }
        return NowayCoordinate(point.coordinate)
    }

    private func resolveCoordinates() async {
        var cache = (try? JSONDecoder().decode([String: NowayCoordinate].self, from: coordinateCache)) ?? [:]
        for city in Set(memories.map(\.city)) where !city.isEmpty && resolved[city] == nil {
            if let known = NowayCityCatalogue.coordinate(for: city) {
                resolved[city] = NowayCoordinate(known)
            } else if let cached = cache[city] {
                resolved[city] = cached
            } else if let point = await geocode(city) {
                let coordinate = NowayCoordinate(point)
                resolved[city] = coordinate
                cache[city] = coordinate
            }
        }
        if let data = try? JSONEncoder().encode(cache) {
            coordinateCache = data
        }
    }

    private func geocode(_ city: String) async -> CLLocationCoordinate2D? {
        let request = MKGeocodingRequest(addressString: city)
        request?.preferredLocale = .current
        do {
            let items = try await request?.mapItems
            return items?.first?.location.coordinate
        } catch {
            return nil
        }
    }
}
#endif
