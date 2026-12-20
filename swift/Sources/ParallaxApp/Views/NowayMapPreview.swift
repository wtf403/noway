#if os(iOS)
import MapKit
import ParallaxKit
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// One place on the map: a city with its coordinate and the memories made
/// there, newest first. The first memory is the preview.
struct NowayMapStop: Identifiable {
    let city: String
    let point: NowayCoordinate
    let memories: [NowayMemory]
    /// True when `point` is the clip's own coordinate rather than the city
    /// centre, so the card can show a pinpoint on the exact spot.
    let hasExactPoint: Bool
    var id: String { city }
    var coordinate: CLLocationCoordinate2D { point.coordinate }
    var visits: Int { memories.count }
    var latest: Date { memories.first?.date ?? .distantPast }
}

/// A point in the shared UIWindow coordinate space, not in safe-area or Metal pixels.
struct NowayMapHandoff: Identifiable {
    let id = UUID()
    let target: CLLocationCoordinate2D
    let windowPoint: CGPoint
    let distance: Double
    let metersPerPoint: Double?
}

@MainActor final class NowayMapViewport {
    weak var view: UIView?
    var camera: MapCamera?
    var settledCamera: MapCamera?
    var pinchMidpoint: CGPoint?
    var zoomOutIntent = GlobeZoomOutIntent()
}
/// Record the *live* two-finger midpoint without recognizing, delaying, or
/// preventing the native MapKit pinch. Attached only while this viewport exists.
private final class NowayMapPinchObserver: UIGestureRecognizer {
    weak var viewport: NowayMapViewport?
    private var fingers = Set<UITouch>()
    var sample: (() -> Void)?
    init(viewport: NowayMapViewport) {
        self.viewport = viewport
        super.init(target: nil,action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard let probe = viewport?.view else { return }
        fingers.formUnion(touches.filter { probe.bounds.contains($0.location(in:probe)) })
        updateMidpoint()
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { updateMidpoint() }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { remove(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { remove(touches) }
    override func reset() {
        fingers.removeAll()
        viewport?.zoomOutIntent = GlobeZoomOutIntent()
        viewport?.pinchMidpoint = nil
    }
    private func remove(_ touches: Set<UITouch>) {
        fingers.subtract(touches)
        viewport?.zoomOutIntent = GlobeZoomOutIntent()
        viewport?.pinchMidpoint = nil
        if fingers.isEmpty { state = .failed }
    }
    private func updateMidpoint() {
        guard fingers.count == 2, let view = viewport?.view else {
            viewport?.zoomOutIntent = GlobeZoomOutIntent()
            viewport?.pinchMidpoint = nil
            return
        }
        let points = fingers.map { $0.location(in:view) }
        viewport?.pinchMidpoint = .init(x:(points[0].x+points[1].x)/2,y:(points[0].y+points[1].y)/2)
        viewport?.zoomOutIntent.observe(span: hypot(points[0].x-points[1].x, points[0].y-points[1].y))
        sample?()
    }
}
private final class NowayMapViewportView: UIView {
    var observer: NowayMapPinchObserver?
    override func willMove(toWindow newWindow: UIWindow?) {
        if let observer {
            window?.removeGestureRecognizer(observer)
            newWindow?.addGestureRecognizer(observer)
        }
        super.willMove(toWindow:newWindow)
    }
}
private struct NowayMapViewportProbe: UIViewRepresentable {
    let viewport: NowayMapViewport
    let active: Bool
    let sample: () -> Void
    func makeUIView(context: Context) -> NowayMapViewportView {
        let v = NowayMapViewportView()
        v.isUserInteractionEnabled = false
        v.observer = NowayMapPinchObserver(viewport:viewport)
        viewport.view = v
        return v
    }
    func updateUIView(_ uiView: NowayMapViewportView, context: Context) {
        viewport.view = uiView
        uiView.observer?.sample = sample
        if uiView.observer?.isEnabled != active { uiView.observer?.isEnabled = active }
    }
    static func dismantleUIView(_ view: NowayMapViewportView, coordinator: ()) {
        view.observer?.sample = nil
        if let observer = view.observer { view.window?.removeGestureRecognizer(observer) }
    }
}
private struct NowayPinBounds: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

/// The real map, the screen's default surface. Pulling it out past the whole
/// world reveals the globe; the map stays mounted and loading underneath, so
/// coming back is instant. Every place stays compact until tapped.
struct NowayMapPreview: View {
    let stops: [NowayMapStop]
    @Binding var position: MapCameraPosition
    /// False while the globe is over the map, so hidden camera updates cannot open it again.
    var isActive = true
    /// Shared with the map screen so only one location manager asks for
    /// access and both surfaces show the same fix.
    let userLocation: NowayUserLocation
    let viewport: NowayMapViewport
    let onFirstCamera: () -> Void
    let handoff: NowayMapHandoff?
    let onReady: (UUID) -> Void
    let onFocus: (CLLocationCoordinate2D) -> Void
    let onInteraction: () -> Void
    @Namespace private var mapSpace
    @State private var pinBounds: [CGRect] = []
    @State private var lastPinTap: TimeInterval = 0
    let onCameraSettled: (MapCamera) -> Void
    var onShowGlobe: (GlobeFraming, MapCamera) -> Void
    var onOpen: (NowayMemory) -> Void

    /// The furthest camera distance seen, which is the whole-world limit, so
    /// the thresholds follow the screen instead of a fixed number that may
    /// sit past the map's real limit.
    @State private var worldDistance: Double?
    var body: some View {
        MapReader { proxy in
        Map(position: $position, interactionModes: [.pan, .zoom, .rotate]) {
            if !userLocation.isDenied && userLocation.coordinate != nil {
                UserAnnotation()
            }
            ForEach(stops) { stop in
                Annotation(stop.city, coordinate: stop.coordinate, anchor: .bottom) {
                    Button {
                        if let memory = stop.memories.first { lastPinTap = CACurrentMediaTime(); onOpen(memory) }
                    } label: {
                        label(stop)
                    }
                    .background {
                        GeometryReader { g in
                            Color.clear.preference(key: NowayPinBounds.self, value: [g.frame(in: .named(mapSpace))])
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(String(format: NowayLocalized("%@, %d memories"), stop.city, stop.visits))
                    .accessibilityHint(NowayLocalized("Opens the memory"))
                }
                .annotationTitles(.hidden)
            }
        }
        .coordinateSpace(name: mapSpace)
        .onPreferenceChange(NowayPinBounds.self) { pinBounds = $0 }
        .background {
            NowayMapViewportProbe(viewport: viewport, active: isActive) { tryShowGlobe(on: proxy) }
                .allowsHitTesting(false)
        }
        .simultaneousGesture(SpatialTapGesture().onEnded { value in
            guard isActive, !pinBounds.contains(where: { $0.insetBy(dx: -8,dy: -8).contains(value.location) }),
                  let c = proxy.convert(value.location, from: .local) else { return }
            // Map annotations may be hosted outside the SwiftUI preference tree.
            // Give their button the same event first, regardless of recognizer order.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(16))
                guard CACurrentMediaTime() - lastPinTap > 0.12, isActive else { return }
                onFocus(c)
            }
        })
        .task(id: handoff?.id) {
            guard let handoff else { return }
            await align(handoff, on: proxy)
        }
        .mapStyle(.standard(elevation: .realistic, emphasis: .muted))
        .mapControlVisibility(.hidden)
        .onMapCameraChange(frequency: .continuous) { context in
            let firstCamera = viewport.camera == nil
            viewport.camera = context.camera
            if firstCamera { onFirstCamera() }
            guard isActive else { return }
            let distance = context.camera.distance
            // The map cannot go further out than the whole world, so the
            // furthest reading is the limit. It is a running maximum because
            // the opening reading may come before the camera reaches it.
            if distance > (worldDistance ?? 0) { worldDistance = distance }
            guard position.positionedByUser else { return }
            onInteraction()
            tryShowGlobe(on: proxy)
        }
        .onMapCameraChange(frequency: .onEnd) { context in
            viewport.settledCamera = context.camera
            guard isActive, !position.positionedByUser else { return }
            onCameraSettled(context.camera)
        }
        .accessibilityIdentifier("noway.map")
        }
    }

    /// The passive touch sample also arrives when MapKit is at its hard zoom
    /// stop and produces no new camera callbacks. Releasing ends this intent.
    @MainActor private func tryShowGlobe(on proxy: MapProxy) {
        guard isActive, let camera = viewport.camera, let limit = worldDistance,
              viewport.zoomOutIntent.wantsGlobe(distance: camera.distance, worldDistance: limit),
              let v = viewport.view, v.window != nil, !v.bounds.isEmpty,
              let p = viewport.pinchMidpoint, v.bounds.contains(p) else { return }
        let target = proxy.convert(p, from: .local) ?? camera.centerCoordinate
        let anchor = GlobePoint(latitude: target.latitude, longitude: target.longitude)
        let scale = GlobeGestureAnchor.metersPerPoint(at: p, in: v.bounds) { proxy.convert($0, from: .local) }
        // A coordinate near a pole can be impossible to place at this screen
        // pixel on a sphere. Keep the geographic anchor, rather than vetoing entry.
        let matched = GlobeGestureAnchor.matchingCamera(target: anchor, at: p, in: v.bounds,
            metersPerPoint: scale, defaultDistance: 2.4) ??
            GlobeFraming(latitude: anchor.latitude, longitude: anchor.longitude, distance: 2.4)
        viewport.zoomOutIntent.consume()
        onShowGlobe(matched, camera)
    }

    /// Keep the Metal frame visible while MapKit applies a nonanimated camera.
    /// Use the actual MapProxy to measure the residual and stop at sub-point
    /// alignment. Bound the wait when e.g. MapKit clamps a polar latitude.
    @MainActor private func align(_ request: NowayMapHandoff, on proxy: MapProxy) async {
        var lastCamera: MapCamera?
        for frame in 0..<GlobeGestureAnchor.maximumHandoffSamples {
            do { try await Task.sleep(for:.milliseconds(16)) } catch { return }
            guard !Task.isCancelled else { return }
            guard let v = viewport.view, let window = v.window, let camera = viewport.camera,
                  frame >= 4 || abs(camera.distance-request.distance) < max(100,request.distance*0.06) else { continue }
            let pixel = v.convert(request.windowPoint,from:window)
            guard v.bounds.contains(pixel), let actual = proxy.convert(request.target,to:.local),
                  let under = proxy.convert(pixel,from:.local) else { continue }
            let scale = GlobeGestureAnchor.metersPerPoint(at:pixel,in:v.bounds) { proxy.convert($0,from:.local) }
            let ratio = (scale.flatMap { actual in request.metersPerPoint.map { $0/actual } }) ?? 1
            if hypot(actual.x-pixel.x,actual.y-pixel.y) < 0.65 && (abs(log(ratio)) < 0.05 || GlobeGestureAnchor.scaleSettling(at: frame)) {
                onReady(request.id)
                return
            }
            if let lastCamera, camera.centerCoordinate.latitude == lastCamera.centerCoordinate.latitude,
               camera.centerCoordinate.longitude == lastCamera.centerCoordinate.longitude,
               abs(camera.distance-lastCamera.distance) < 1 { continue }
            guard let next = GlobeGestureAnchor.mapCenter(current:camera.centerCoordinate,underFinger:under,
                                                            wanted:request.target) else { break }
            lastCamera = camera
            let factor = GlobeGestureAnchor.scaleSettling(at: frame) || abs(log(ratio)) < 0.03 ? 1 : min(1.3,max(0.75,ratio))
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) {
                position = .camera(MapCamera(centerCoordinate:next,distance:camera.distance*factor,
                                             heading:camera.heading,pitch:camera.pitch))
            }
        }
        // Camera clamps (especially near the poles) and offline tiles are
        // not reasons to trap the user on the globe. Reveal the live map
        // at its best aligned pose, or at the initial target if no correction ran.
        if !Task.isCancelled { onReady(request.id) }
    }

    /// A plain place label. The name is never cut off: it shrinks to fit and,
    /// for very long names, wraps onto a second line instead of ending in an
    /// ellipsis.
    private func label(_ place: NowayMapStop) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "mappin")
                .font(.caption2.weight(.semibold))
            Text(place.city)
                .font(.caption.weight(.semibold))
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            if place.visits > 1 {
                Text("+\(place.visits - 1)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .glassEffect(.regular, in: .capsule)
        .accessibilityHidden(true)
    }


}

#endif
