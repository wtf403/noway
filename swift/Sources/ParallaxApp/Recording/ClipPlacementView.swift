#if os(iOS)
import AVFoundation
import MapKit
import SwiftUI

/// Where a clip was shot, picked on a map.
struct ClipPlace: Equatable {
    var name: String
    var latitude: Double
    var longitude: Double

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }
}

/// The screen after a take is saved: choose where it was shot on the map, then
/// send it to the preparation queue. It uses the same map-and-card layout as
/// `NowayLocationEditor`, with the pin fixed at the centre and the map moving
/// underneath it. Textual fields are optional, so a place picked offline can
/// still be queued.
struct ClipPlacementView: View {
    let clipURL: URL
    let store: NowayProcessingStore
    /// Shared with the gallery so a position kept warm while the camera was
    /// open is ready on arrival, instead of a cold fix behind a spinner.
    var userLocation: NowayUserLocation = NowayUserLocation()
    var onboarding: NowayOnboardingStore? = nil
    var onSubmitted: (String) -> Void = { _ in }
    var onDone: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var camera: MapCameraPosition = .automatic
    @State private var centerCoordinate: CLLocationCoordinate2D?
    @State private var placeName: String?
    @State private var resolving = false
    @State private var lookupFailed = false
    @State private var submitted = false
    @State private var submitting = false
    @State private var submitError: String?
    @State private var resolveTask: Task<Void, Never>?
    @State private var lastResolved: CLLocationCoordinate2D?
    @State private var locationDenied = false
    @State private var confirmExit = false

    private var locating: Bool { userLocation.isRequesting }

    private var canQueue: Bool {
        centerCoordinate != nil && !submitting && !submitted
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            map
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                card
            }
        }
        .preferredColorScheme(.dark)
        .tint(.gray)
        .guidedStep(onboarding?.step == .placement ? .placement : nil,
                    target: canQueue ? .send : nil,
                    hint: submitting ? "" : canQueue ? "Send for processing" : "Choose a place")
        .task { await prepare() }
        .onDisappear { resolveTask?.cancel() }
        .alert(NowayLocalized("You sure you want to exit?"), isPresented: $confirmExit) {
            Button(NowayLocalized("Cancel"), role: .cancel) {}
            Button(NowayLocalized("Exit"), role: .destructive) {
                dismiss()
            }
        }
    }

    // MARK: Map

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

    private var topBar: some View {
        HStack {
            Button {
                confirmExit = true
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .accessibilityLabel(NowayLocalized("Close"))

            Spacer()

            Button {
                Task { await moveToMyLocation() }
            } label: {
                Group {
                    if locating {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "location.fill")
                            .font(.system(size: 13, weight: .semibold))
                    }
                }
                .frame(width: 24, height: 24)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .tint(.blue)
            .disabled(locating || locationDenied)
            .opacity(locationDenied ? 0.5 : 1)
            .accessibilityIdentifier("noway.placement.myLocation")
            .accessibilityLabel(NowayLocalized("My Location"))
            .alert(NowayLocalized("Location access"),
                   isPresented: $locationDenied) {
                if let settings = URL(string: UIApplication.openSettingsURLString) {
                    Link(NowayLocalized("Open Settings"), destination: settings)
                }
                Button(NowayLocalized("OK"), role: .cancel) {}
            } message: {
                NowayText("Allow location access in Settings to use My Location.")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
    }

    // MARK: Bottom card

    private var card: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ClipThumbnail(url: clipURL)
                    .frame(width: 54, height: 72)
                    .clipShape(.rect(cornerRadius: 14))
                    .accessibilityHidden(true)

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

                Button {
                    Task { await queue() }
                } label: {
                    ZStack {
                        if resolving || submitting {
                            ProgressView()
                                .tint(.white)
                        } else {
                            Image(systemName: "checkmark")
                                .font(.system(size: 15, weight: .semibold))
                        }
                    }
                    .frame(width: 34, height: 34)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .tint(.blue)
                .disabled(!canQueue)
                .accessibilityIdentifier("noway.recording.queue")
                .accessibilityLabel(queueLabel)
                .guideTarget(.send)
            }

            if lookupFailed {
                Text(NowayLocalized("Couldn't find a place here. Try another spot."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let submitError {
                Text(submitError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        }
        .padding(14)
        .background {
            UnevenRoundedRectangle(topLeadingRadius: 26, topTrailingRadius: 26, style: .continuous)
                .fill(.thinMaterial)
                .ignoresSafeArea(edges: .bottom)
        }
        .animation(.easeOut(duration: 0.25), value: submitted)
        .animation(.easeOut(duration: 0.25), value: placeName == nil)
        .accessibilityElement(children: .contain)
    }

    private var queueLabel: String {
        if submitted { return NowayLocalized("Queued") }
        if submitting { return NowayLocalized("Queuing…") }
        return NowayLocalized("Send to processing")
    }

    private var placeTitle: String {
        if let placeName { return placeName }
        if centerCoordinate != nil { return resolving ? NowayLocalized("Finding the place…") : NowayLocalized("Selected place") }
        return NowayLocalized("Tap the map")
    }

    private var subtitle: String {
        if submitted {
            return NowayLocalized("The clip is in the preparation queue. Progress appears in the gallery.")
        }
        if locationDenied {
            return NowayLocalized("Allow location access in Settings to use My Location.")
        }
        if let centerCoordinate {
            return String(format: "%.4f, %.4f", centerCoordinate.latitude, centerCoordinate.longitude)
        }
        return NowayLocalized("Move the map to choose where you recorded this clip.")
    }

    // MARK: Actions

    /// Starts the map on the person's position, falls back to the clip's own
    /// metadata, and otherwise shows a wide view so they can find their spot.
    private func prepare() async {
        // A fix warmed while the camera was open answers immediately; this only
        // waits when nothing recent is known yet.
        if let coordinate = await userLocation.currentCoordinate(maxAge: 300) {
            centerCoordinate = coordinate
            lastResolved = coordinate
            camera = .region(MKCoordinateRegion(center: coordinate,
                                                span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)))
            await resolveName(at: coordinate)
        } else if let coordinate = await clipCoordinate() {
            locationDenied = userLocation.isDenied
            centerCoordinate = coordinate
            lastResolved = coordinate
            camera = .region(MKCoordinateRegion(center: coordinate,
                                                span: MKCoordinateSpan(latitudeDelta: 0.12, longitudeDelta: 0.12)))
            await resolveName(at: coordinate)
        } else {
            locationDenied = userLocation.isDenied
            camera = .region(MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: 25, longitude: 15),
                                                span: MKCoordinateSpan(latitudeDelta: 120, longitudeDelta: 120)))
        }
    }

    private func clipCoordinate() async -> CLLocationCoordinate2D? {
        let asset = AVURLAsset(url: clipURL)
        guard let metadata = try? await asset.load(.metadata) else { return nil }
        for item in metadata where item.commonKey == .commonKeyLocation {
            guard let data = try? await item.load(.dataValue),
                  let marker = String(data: data, encoding: .isoLatin1),
                  let latitudeText = marker.split(separator: "lat=").dropFirst().first?.split(separator: "+").first,
                  let longitudeText = marker.split(separator: "lon=").dropFirst().first?.split(separator: "+").first,
                  let latitude = Double(latitudeText), let longitude = Double(longitudeText)
            else { continue }
            return CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        }
        return nil
    }

    /// Moves the map to the person's current position and looks its name up.
    private func moveToMyLocation() async {
        guard !locating else { return }

        guard let coordinate = await userLocation.currentCoordinate(refresh: true) else {
            locationDenied = userLocation.isDenied
            return
        }

        locationDenied = false
        withAnimation(.easeOut(duration: 0.3)) {
            camera = .region(MKCoordinateRegion(center: coordinate,
                                                span: MKCoordinateSpan(latitudeDelta: 0.02, longitudeDelta: 0.02)))
        }
        centerCoordinate = coordinate
        placeName = nil
        lookupFailed = false
        lastResolved = coordinate
        resolveTask?.cancel()
        resolveTask = Task { await resolveName(at: coordinate) }
    }

    private func resolveName(at coordinate: CLLocationCoordinate2D) async {
        resolving = true
        defer {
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

    private func queue() async {
        guard centerCoordinate != nil, !submitted else { return }
        submitting = true
        submitError = nil
        defer { submitting = false }

        let jobID = await store.submit(videoURL: clipURL, city: placeName)
        guard let jobID else {
            submitError = store.error ?? NowayLocalized("Could not send the clip.")
            return
        }
        onSubmitted(jobID)
        withAnimation(.easeOut(duration: 0.25)) { submitted = true }
        try? await Task.sleep(for: .seconds(1.1))
        onDone()
        dismiss()
    }
}

/// First frame of the saved take.
struct ClipThumbnail: View {
    let url: URL
    @State private var image: UIImage?

    var body: some View {
        GeometryReader { geometry in
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
            } else {
                Rectangle().fill(.white.opacity(0.09))
            }
        }
        .task(id: url) {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 240, height: 320)
            if let frame = try? await generator.image(at: .zero), !Task.isCancelled {
                image = UIImage(cgImage: frame.image)
            }
        }
    }
}
#endif
