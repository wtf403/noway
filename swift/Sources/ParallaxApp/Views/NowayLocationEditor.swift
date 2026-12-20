#if os(iOS)
import MapKit
import SwiftUI

/// City names a person chose for a memory, keyed by its stable scene key.
/// Stored in UserDefaults so a change survives relaunch without touching
/// the downloaded scene files.
enum NowayCityOverrides {
    static let key = "noway.cityOverrides"

    static func decode(_ data: Data) -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    /// Returns the updated storage blob with one memory's city replaced.
    static func set(_ city: String, for stableKey: String, in data: Data) -> Data {
        var values = decode(data)
        let trimmed = city.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            values[stableKey] = nil
        } else {
            values[stableKey] = trimmed
        }
        return (try? JSONEncoder().encode(values)) ?? data
    }
}

/// Sheet that lets a person move a memory to another place on the map.
struct NowayLocationEditor: View {
    /// The city the memory shows now, used to center the map.
    let city: String
    let onSave: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var camera: MapCameraPosition = .automatic
    @State private var centerCoordinate: CLLocationCoordinate2D?
    @State private var homeCoordinate: CLLocationCoordinate2D?
    @State private var placeName: String?
    @State private var resolving = false
    @State private var lookupFailed = false
    @State private var userLocation = NowayUserLocation()
    @State private var resolveTask: Task<Void, Never>?
    @State private var lastResolved: CLLocationCoordinate2D?

    var body: some View {
        ZStack(alignment: .bottom) {
            map
                .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark").frame(width: 24, height: 24)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel(NowayLocalized("Cancel"))
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                Spacer(minLength: 0)
                card
            }
        }
        .preferredColorScheme(.dark)
        .tint(.gray)
        .task { await prepare() }
        .onDisappear { resolveTask?.cancel() }
    }

    private var map: some View {
        Map(position: $camera)
            .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
            .mapControls {}
            .onMapCameraChange(frequency: .continuous) { context in
                centerCoordinate = context.region.center
            }
            .onMapCameraChange(frequency: .onEnd) { context in
                let coordinate = context.region.center
                centerCoordinate = coordinate
                if let lastResolved, Self.distance(from: lastResolved, to: coordinate) < 40 { return }
                lastResolved = coordinate
                placeName = nil
                lookupFailed = false
                resolveTask?.cancel()
                resolveTask = Task { await resolveName(at: coordinate) }
            }
            .overlay {
                NowayMapCenterPin()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(placeTitle)
                        .font(.headline)
                        .lineLimit(1)
                        .contentTransition(.opacity)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                if resolving {
                    ProgressView()
                        .tint(.gray)
                        .frame(width: 30, height: 30)
                } else {
                    Button {
                        recenter()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .frame(width: 30, height: 30)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .disabled(centerCoordinate == nil)
                    .opacity(centerCoordinate == nil ? 0 : 1)
                    .accessibilityHidden(centerCoordinate == nil)
                    .accessibilityLabel(NowayLocalized("Pick another place"))
                    .transition(.symbolEffect(.appear))
                }
            }

            if lookupFailed {
                Text(NowayLocalized("Couldn't find a place here. Try another spot."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Button {
                guard let placeName else { return }
                onSave(placeName)
                dismiss()
            } label: {
                Label(NowayLocalized("Save"), systemImage: "checkmark")
                    .font(.body.weight(.semibold))
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.capsule)
            .padding(.top, 16)
            .disabled(centerCoordinate == nil || placeName == nil)
            .accessibilityIdentifier("noway.location.save")
        }
        .padding(14)
        .background {
            UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26, style: .continuous)
                .fill(.thinMaterial)
                .ignoresSafeArea(edges: .bottom)
        }
        .animation(.easeOut(duration: 0.25), value: placeName == nil)
    }

    private var placeTitle: String {
        if let placeName { return placeName }
        if centerCoordinate != nil { return resolving ? NowayLocalized("Finding the place…") : NowayLocalized("Selected place") }
        return NowayLocalized("Move the map")
    }

    private var subtitle: String {
        if let centerCoordinate {
            return String(format: "%.4f, %.4f", centerCoordinate.latitude, centerCoordinate.longitude)
        }
        return NowayLocalized("Move the map to choose a new place.")
    }

    // MARK: Actions

    /// Starts on the memory's current city when it can be located, and
    /// otherwise shows a wide view so the person can find their spot.
    private func prepare() async {
        var coordinate = await initialCoordinate()
        if coordinate == nil {
            coordinate = await userLocation.currentCoordinate()
        }
        if let coordinate {
            centerCoordinate = coordinate
            homeCoordinate = coordinate
            lastResolved = coordinate
            camera = .region(MKCoordinateRegion(
                center: coordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.12, longitudeDelta: 0.12)
            ))
            if city.isEmpty {
                await resolveName(at: coordinate)
            } else {
                placeName = city
            }
        } else {
            camera = .region(MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 25, longitude: 15),
                span: MKCoordinateSpan(latitudeDelta: 120, longitudeDelta: 120)
            ))
        }
    }

    private func initialCoordinate() async -> CLLocationCoordinate2D? {
        guard !city.isEmpty else { return nil }
        if let known = NowayCityCatalogue.coordinate(for: city) { return known }
        let request = MKGeocodingRequest(addressString: city)
        request?.preferredLocale = .current
        return try? await request?.mapItems.first?.location.coordinate
    }

    /// Brings the map back to the place it opened on and looks its name up
    /// again, in case the person moved far away.
    private func recenter() {
        guard let coordinate = homeCoordinate ?? centerCoordinate else { return }
        withAnimation(.easeOut(duration: 0.3)) {
            camera = .region(MKCoordinateRegion(
                center: coordinate,
                span: MKCoordinateSpan(latitudeDelta: 0.12, longitudeDelta: 0.12)
            ))
        }
        placeName = nil
        lookupFailed = false
        lastResolved = coordinate
        resolveTask?.cancel()
        Task { await resolveName(at: coordinate) }
    }

    private func resolveName(at coordinate: CLLocationCoordinate2D) async {
        resolving = true
        defer {
            // A newer lookup may have started; only the latest one turns the
            // progress indicator off.
            if let center = centerCoordinate,
               Self.distance(from: center, to: coordinate) < 1 {
                resolving = false
            }
        }
        do {
            let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
            let request = MKReverseGeocodingRequest(location: location)
            let items = try await request?.mapItems
            guard !Task.isCancelled else { return }
            if let representations = items?.first?.addressRepresentations {
                placeName = representations.cityName
                    ?? representations.cityWithContext
                    ?? representations.regionName
            }
            lookupFailed = placeName == nil
        } catch {
            guard !Task.isCancelled else { return }
            lookupFailed = true
        }
    }

    /// Rough ground distance in meters, used to skip lookups for the same spot.
    private static func distance(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D) -> Double {
        CLLocation(latitude: from.latitude, longitude: from.longitude)
            .distance(from: CLLocation(latitude: to.latitude, longitude: to.longitude))
    }
}

/// The centre marker shared by the map sheets: a round head on a short stem
/// whose tip sits exactly on the map centre, so moving the map changes the
/// place under it.
struct NowayMapCenterPin: View {
    private static let headDiameter: CGFloat = 18
    private static let stemHeight: CGFloat = 18

    var body: some View {
        VStack(spacing: 0) {
            Circle()
                .fill(.white)
                .overlay {
                    Circle()
                        .fill(.black.opacity(0.55))
                        .frame(width: 7, height: 7)
                }
                .frame(width: Self.headDiameter, height: Self.headDiameter)

            Capsule()
                .fill(.white)
                .frame(width: 3, height: Self.stemHeight)
        }
        .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
        .offset(y: -(Self.headDiameter + Self.stemHeight) / 2)
    }
}
#endif
