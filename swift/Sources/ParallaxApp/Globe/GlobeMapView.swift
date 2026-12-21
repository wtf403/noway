#if os(iOS)
import MetalKit
import ParallaxKit
import QuartzCore
import SwiftUI
import UIKit

private struct GlobeUniforms {
    var eye: SIMD3<Float>
    var resolution: SIMD2<Float>
    var tanHalfFov: Float
    var theme: Float
    var background: SIMD3<Float>
    var ocean: SIMD3<Float>
    var time: Float
    /// 0 when the star field should hold still (reduced motion).
    var motion: Float
}

/// Ray-casts a sphere against globally registered equirectangular atlases.
final class GlobeRenderer: NSObject, MTKViewDelegate, @unchecked Sendable {
    static let shared = GlobeRenderer(device: MTLCreateSystemDefaultDevice())
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private var pipeline: MTLRenderPipelineState?
    // Only complete, equally georeferenced world maps can occupy this slot.
    // A MapKit camera snapshot is a viewport, not a global texture.
    private var earth: MTLTexture?
    private var loadedStyle: UIUserInterfaceStyle?
    private var textureGeneration: UInt = 0
    private let textureQueue = DispatchQueue(label: "noway.globe.atlas", qos: .userInitiated)
    private var colors = GlobeColors()
    /// Called when a new map texture is ready, so the view can redraw.
    var onNeedsDisplay: (() -> Void)?
    /// Seconds since the renderer was made, so the star twinkle stays smooth
    /// instead of losing float precision to the system uptime.
    private let startedAt = CACurrentMediaTime()

    /// Distance from the sphere center in radii. 1 is the surface.
    var distance: Float = 5
    /// Degrees around the vertical axis and degrees above/below the equator.
    var longitude: Float = 0
    var latitude: Float = 0
    /// Set from the accessibility setting; pauses the star twinkle.
    var reduceMotion = false
    /// Set when the interface appearance changes.
    func refreshColors(traits: UITraitCollection) {
        colors = GlobeColors(traits: traits)
        let style: UIUserInterfaceStyle = traits.userInterfaceStyle == .dark ? .dark : .light
        if style != loadedStyle {
            loadedStyle = style
            loadWorld(style: style)
        }
    }

    init?(device: MTLDevice?) {
        guard let device, let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
        super.init()
        do {
            let library = try device.makeLibrary(source: GlobeShader.source, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "globeVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "globeFragment")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            return nil
        }
    }

    /// Bootstrap from a tiny bundled world; swap to finer cartography only
    /// after it is completely uploaded. No network, partial tiles or stalls.
    private func loadWorld(style: UIUserInterfaceStyle) {
        let suffix = style == .dark ? "" : "_light"
        textureGeneration &+= 1
        let generation = textureGeneration
        func url(_ name: String) -> URL? {
            Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "NowayGlobe")
                ?? Bundle.main.url(forResource: name, withExtension: "png")
        }
        let device = self.device
        let read = { @Sendable (url: URL) -> MTLTexture? in
            let loader = MTKTextureLoader(device: device)
            return try? loader.newTexture(URL: url, options: [
                .origin: MTKTextureLoader.Origin.topLeft.rawValue,
                .SRGB: true,
                .textureUsage: NSNumber(value: MTLTextureUsage.shaderRead.rawValue),
                .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue),
            ])
        }
        // The small same-theme image replaces the old atlas immediately, even
        // if a tap switches the appearance twice during the 4K decode.
        earth = url("earth_preview" + suffix).flatMap(read)
        onNeedsDisplay?()
        guard let detail = url("earth_detail" + suffix) else { return }
        textureQueue.async { [weak self] in
            guard let texture = read(detail) else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.textureGeneration == generation else { return }
                self.earth = texture
                self.onNeedsDisplay?()
            }
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let pipeline,
              let surface = earth,
              let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let buffer = queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: descriptor) else { return }
        let size = view.drawableSize
        let tanHalfFov: Float = 0.4142

        let lon = longitude * .pi / 180
        let lat = latitude * .pi / 180
        let eye = SIMD3<Float>(
            cos(lat) * sin(lon),
            sin(lat),
            cos(lat) * cos(lon)
        ) * distance

        var uniforms = GlobeUniforms(
            eye: eye,
            resolution: SIMD2(Float(size.width), Float(size.height)),
            tanHalfFov: tanHalfFov,
            theme: colors.theme,
            background: colors.background,
            ocean: colors.ocean,
            time: Float(CACurrentMediaTime() - startedAt),
            motion: reduceMotion ? 0 : 1
        )
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<GlobeUniforms>.stride, index: 0)
        encoder.setFragmentTexture(surface, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        if let interaction = view as? GlobeInteractionView {
            let frameLatitude = latitude, frameLongitude = longitude
            buffer.addCompletedHandler { [weak interaction] command in
                guard command.status == .completed else { return }
                DispatchQueue.main.async { interaction?.didRenderFrame(latitude:frameLatitude,longitude:frameLongitude) }
            }
        }
        buffer.commit()
    }
}

/// Colors resolved for the current appearance, in display sRGB.
struct GlobeColors {
    var background: SIMD3<Float> = .zero
    var ocean: SIMD3<Float> = SIMD3(188, 234, 253) / 255
    /// 0 for the light theme, 1 for the dark one, used by the shader.
    var theme: Float = 0

    init(traits: UITraitCollection = .current) {
        func resolve(_ color: UIColor) -> SIMD3<Float> {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            color.resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            return SIMD3(Float(red), Float(green), Float(blue))
        }
        background = resolve(.systemBackground)
        if traits.userInterfaceStyle == .dark {
            theme = 1
            ocean = SIMD3(13, 35, 83) / 255
        }
    }
}

class GlobeMetalView: MTKView {
    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = min(2, traitCollection.displayScale)
        drawableSize = CGSize(width: max(1, bounds.width * scale), height: max(1, bounds.height * scale))
        // The view is paused and draws on demand, so a resize needs a new frame.
        setNeedsDisplay()
    }
}

@MainActor struct GlobeCameraFlight {
    let id: UUID
    let destination: GlobePoint
    let reduceMotion: Bool
    var onStarted: (() -> Void)? = nil
    var completion: (() -> Void)? = nil
}

/// The UI sends commands to the concrete view that draws the visible globe.
@MainActor final class NowayGlobeCameraLink {
    private weak var view: GlobeInteractionView?
    private var waiting: GlobeCameraFlight?

    func bind(_ v: GlobeInteractionView) {
        view = v
        v.onCameraReady = { [weak self] in self?.deliver() }
        deliver()
    }
    func unbind(_ v: GlobeInteractionView) {
        guard view === v else { return }
        view = nil
        v.onCameraReady = nil
        v.cancelCameraCommand(publishPose:false)
    }
    func send(_ flight: GlobeCameraFlight) {
        waiting = flight
        deliver()
    }
    func cancel() {
        waiting = nil
        view?.cancelCameraCommand(publishPose:true)
    }
    private func deliver() {
        guard let waiting, let view, view.beginCameraCommand(waiting) else { return }
        self.waiting = nil
    }
}

/// The interactive globe, shown when the map is pulled out past the whole
/// world: drag to rotate, pinch to zoom the camera towards the surface.
/// Pinching in hands back to the flat map underneath.
struct GlobeCanvas: UIViewRepresentable {
    @Binding var distance: Double
    @Binding var longitude: Double
    @Binding var latitude: Double
    /// The system's Reduce Motion setting, so the sky can hold still.
    var reduceMotion = false
    /// Called when the person pinches back in, to return to the map.
    var onPinchIn: ((GlobePoint, Double, CGPoint, Double?) -> Void)? = nil
    var onInteraction: (() -> Void)?
    var onFocusPoint: ((GlobePoint) -> Void)?
    var onFirstFrame: (() -> Void)? = nil
    let cameraLink: NowayGlobeCameraLink
    var userPoint: GlobePoint?
    var places: [NowayMapStop] = []
    /// The memory to open and the centre of the card that was tapped, in this
    /// view's coordinates, so the zoom can start from the card.
    var onOpen: ((NowayMemory, CGPoint?) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(distance: $distance, longitude: $longitude, latitude: $latitude,
                    onPinchIn: onPinchIn, places: places, onOpen: onOpen)
    }

    func makeUIView(context: Context) -> GlobeInteractionView {
        let view = GlobeInteractionView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.renderer = GlobeRenderer.shared
        view.renderer?.onNeedsDisplay = { [weak view] in view?.setNeedsDisplay() }
        view.autoResizeDrawable = false
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = view.renderer
        view.applyMapAppearance(context.environment.colorScheme)
        view.renderer?.distance = Float(distance)
        view.renderer?.longitude = Float(longitude)
        view.renderer?.latitude = Float(latitude)
        view.renderer?.reduceMotion = reduceMotion
        view.coordinator = context.coordinator
        context.coordinator.cameraLink = cameraLink
        view.userPoint = userPoint
        let pan = UIPanGestureRecognizer(target: view, action: #selector(GlobeInteractionView.handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)
        view.onInteraction = onInteraction
        view.onFocusPoint = onFocusPoint
        view.onFirstFrame = onFirstFrame
        cameraLink.bind(view)
        let tap = UITapGestureRecognizer(target: view, action: #selector(GlobeInteractionView.handleSurfaceTap(_:)))
        tap.delegate = view
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: view, action: #selector(GlobeInteractionView.handlePinch(_:))))
        view.updateOverlay()
        return view
    }

    func updateUIView(_ view: GlobeInteractionView, context: Context) {
        view.applyMapAppearance(context.environment.colorScheme)
        view.onInteraction = onInteraction
        view.onFocusPoint = onFocusPoint
        context.coordinator.onPinchIn = onPinchIn
        context.coordinator.places = places
        view.userPoint = userPoint
        context.coordinator.onOpen = onOpen
        if !view.isFlying && context.coordinator.panStart == nil && context.coordinator.pinchBase == nil {
            view.renderer?.distance = Float(distance)
            view.renderer?.longitude = Float(longitude)
            view.renderer?.latitude = Float(latitude)
        }
        if view.renderer?.reduceMotion != reduceMotion {
            view.renderer?.reduceMotion = reduceMotion
            view.updateStarTimer()
        }
        view.updateOverlay()
        view.setNeedsDisplay()
    }

    static func dismantleUIView(_ uiView: GlobeInteractionView, coordinator: Coordinator) {
        coordinator.cameraLink?.unbind(uiView)
    }

    final class Coordinator {
        weak var cameraLink: NowayGlobeCameraLink?
        var distance: Binding<Double>
        var longitude: Binding<Double>
        var latitude: Binding<Double>
        var onPinchIn: ((GlobePoint, Double, CGPoint, Double?) -> Void)?
        var places: [NowayMapStop]
        var onOpen: ((NowayMemory, CGPoint?) -> Void)?
        var pinchBase: Double?
        var panStart: (longitude: Double, latitude: Double)?

        init(distance: Binding<Double>, longitude: Binding<Double>, latitude: Binding<Double>,
             onPinchIn: ((GlobePoint, Double, CGPoint, Double?) -> Void)?, places: [NowayMapStop],
             onOpen: ((NowayMemory, CGPoint?) -> Void)?) {
            self.distance = distance
            self.longitude = longitude
            self.latitude = latitude
            self.onPinchIn = onPinchIn
            self.places = places
            self.onOpen = onOpen
        }
    }
}

/// An interactive Metal globe with stable, compact place labels.
final class GlobeInteractionView: GlobeMetalView, UIGestureRecognizerDelegate {
    var renderer: GlobeRenderer?
    weak var coordinator: GlobeCanvas.Coordinator?
    /// Set once a pinch-in has handed back to the map, so it fires once.
    private var handedOver = false
    var onCameraReady: (() -> Void)?
    private var awaitingTargetFrame = false
    private var animator: CADisplayLink?
    private var activeFlight: GlobeCameraFlight?
    private var flightStart = CACurrentMediaTime()
    private var startPoint = GlobePoint(latitude:0,longitude:0)
    private var flightDuration = 0.34
    var isFlying: Bool { activeFlight != nil }

    @MainActor private final class FlightTicker: NSObject {
        weak var owner: GlobeInteractionView?
        init(_ owner: GlobeInteractionView) { self.owner = owner; super.init() }
        @objc func tick(_ link: CADisplayLink) {
            guard let owner else { link.invalidate(); return }
            owner.advanceFlight(at:link.timestamp)
        }
    }

    /// Drive the renderer itself, not the entire SwiftUI map/gallery tree at
    /// 60 Hz. Replacement flights always start from the last visible pose.
    func beginCameraCommand(_ requested: GlobeCameraFlight) -> Bool {
        guard window != nil, let renderer else { return false }
        let dragging = gestureRecognizers?.contains(where: {
            ($0 is UIPanGestureRecognizer || $0 is UIPinchGestureRecognizer) &&
                ($0.state == .began || $0.state == .changed)
        }) ?? false
        guard !dragging else { return false }
        // UIKit can fail a recognizer before firing its normal end callback.
        // Never let an old bookkeeping value suppress an explicit button tap.
        coordinator?.panStart = nil
        coordinator?.pinchBase = nil
        cancelFlight(updateBindings:false)
        startPoint = GlobePoint(latitude:Double(renderer.latitude),longitude:Double(renderer.longitude))
        let degrees = GlobeFramingCalculator.angularDistance(startPoint,requested.destination) * 180 / .pi
        flightDuration = min(0.52,max(0.30,0.28+degrees*0.0015))
        activeFlight = requested
        flightStart = CACurrentMediaTime()
        requested.onStarted?()
        if requested.reduceMotion || degrees < 1e-5 {
            awaitingTargetFrame = true
            renderFlightPoint(requested.destination)
            return true
        }
        let ticker = FlightTicker(self)
        let link = CADisplayLink(target:ticker,selector:#selector(FlightTicker.tick(_:)))
        link.add(to:.main,forMode:.common)
        animator = link
        return true
    }

    func cancelCameraCommand(publishPose: Bool) { cancelFlight(updateBindings:publishPose) }

    private func advanceFlight(at time: CFTimeInterval) {
        guard let activeFlight else { return }
        let t = min(1,max(0,(time-flightStart)/flightDuration))
        renderFlightPoint(GlobeGestureAnchor.flight(from:startPoint,to:activeFlight.destination,progress:t*t*(3-2*t)))
        if t >= 1 {
            awaitingTargetFrame = true
            animator?.invalidate(); animator = nil
        }
    }

    private func renderFlightPoint(_ p: GlobePoint) {
        renderer?.latitude = Float(min(max(p.latitude,-89.99),89.99))
        renderer?.longitude = Float(p.longitude)
        positionOverlay()
        setNeedsDisplay()
    }

    private func finishFlight() {
        let completion = activeFlight?.completion
        cancelFlight(updateBindings:true)
        completion?()
    }

    private func cancelFlight(updateBindings: Bool) {
        guard activeFlight != nil else { return }
        animator?.invalidate(); animator = nil
        activeFlight = nil; awaitingTargetFrame = false
        if updateBindings, let renderer {
            coordinator?.latitude.wrappedValue = Double(renderer.latitude)
            coordinator?.longitude.wrappedValue = Double(renderer.longitude)
        }
    }

    private var pinchFocus: GlobePoint?
    var onInteraction: (() -> Void)?
    var onFocusPoint: ((GlobePoint) -> Void)?
    var onFirstFrame: (() -> Void)?
    func didRenderFrame(latitude: Float, longitude: Float) {
        let callback = onFirstFrame
        onFirstFrame = nil
        callback?()
        if awaitingTargetFrame, let target = activeFlight?.destination,
           abs(Double(latitude)-target.latitude) < 0.0001,
           abs(GlobeProjection.wrappedLongitude(Double(longitude)-target.longitude)) < 0.0001 {
            finishFlight()
        }
    }
    var userPoint: GlobePoint?
    private lazy var locationDot: UIView = {
        let dot = UIView(frame: CGRect(x: 0, y: 0, width: 14, height: 14))
        dot.isUserInteractionEnabled = false
        dot.backgroundColor = .systemBlue
        dot.layer.cornerRadius = 7
        dot.layer.borderWidth = 2
        dot.layer.borderColor = UIColor.white.cgColor
        dot.isHidden = true
        addSubview(dot)
        return dot
    }()
    private var pinned: [String: UIButton] = [:]
    private var pinnedPlaces: [String: NowayMapStop] = [:]
    /// The appearance the renderer's colors were resolved for.
    private var resolvedStyle: UIUserInterfaceStyle?
    /// Redraws the twinkling sky while the dark theme is on screen.
    private var starTimer: Timer?

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        // Buttons have their own focus-then-open action. A bare surface tap
        // must never replace it or interfere with a pinch or drag.
        var node = touch.view
        while let v = node, v !== self {
            if v is UIControl { return false }
            node = v.superview
        }
        return true
    }

    @objc func handleSurfaceTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, let renderer else { return }
        let camera = GlobeFraming(latitude: Double(renderer.latitude),longitude: Double(renderer.longitude),
                                  distance: Double(renderer.distance))
        if let focus = GlobeGestureAnchor.tapSurface(at: gesture.location(in: self),in: bounds,camera: camera) {
            cancelFlight(updateBindings:true)
            onFocusPoint?(focus)
        }
    }

    @objc func handlePan(_ gesture: UIPanGestureRecognizer) {
        guard let renderer, let coordinator else { return }
        switch gesture.state {
        case .began:
            cancelFlight(updateBindings:true)
            onInteraction?()
            coordinator.panStart = (Double(renderer.longitude), Double(renderer.latitude))
        case .changed:
            guard let start = coordinator.panStart else { return }
            let translation = gesture.translation(in: self)
            // Near the surface the visible patch is tiny, so a full-width drag
            // rotates a fraction of what it does on the whole globe. The speed
            // follows the camera distance, or dragging would fling the view.
            let scale = rotationSpeed(distance: Double(renderer.distance)) / Double(max(bounds.width, 1))
            renderer.longitude = Float(GlobeProjection.wrappedLongitude(start.longitude - Double(translation.x) * scale))
            renderer.latitude = Float(min(max(start.latitude + Double(translation.y) * scale, -89), 89))
            positionOverlay()
            setNeedsDisplay()
        case .ended, .cancelled, .failed:
            coordinator.panStart = nil
            coordinator.longitude.wrappedValue = Double(renderer.longitude)
            coordinator.latitude.wrappedValue = Double(renderer.latitude)
            onCameraReady?()
        default:
            break
        }
    }

    @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard let renderer, let coordinator else { return }
        switch gesture.state {
        case .began:
            cancelFlight(updateBindings:true)
            onInteraction?()
            handedOver = false
            coordinator.pinchBase = Double(renderer.distance)
            // Anchor the coordinate under both fingers on the original
            // rendered globe before changing its scale.
            let p = gesture.location(in: self)
            let camera = GlobeFraming(latitude: Double(renderer.latitude), longitude: Double(renderer.longitude),
                                      distance: Double(renderer.distance))
            pinchFocus = GlobeGestureAnchor.surface(at: p, in: bounds, camera: camera)
        case .changed:
            guard !handedOver, let base = coordinator.pinchBase else { return }
            let p = gesture.location(in: self)
            let detailLimit = GlobeGestureAnchor.minimumAtlasDistance(height: bounds.height)
            let next = min(max(base / Double(gesture.scale), detailLimit), 8)
            var camera = GlobeFraming(latitude: Double(renderer.latitude), longitude: Double(renderer.longitude), distance: next)
            if let pinchFocus {
                let anchored = GlobeGestureAnchor.pinchCamera(holding: pinchFocus,
                    at: p, in: bounds, distance: next, previous: camera)
                camera = anchored
                renderer.latitude = Float(camera.latitude)
                renderer.longitude = Float(camera.longitude)
            }
            renderer.distance = Float(next)
            positionOverlay()
            setNeedsDisplay()
            // The analytic atlas has reached its usable detail; continue on MapKit.
            if gesture.scale > 1.01, next <= detailLimit, !handedOver {
                handedOver = true
                coordinator.distance.wrappedValue = next
                // Project the last actually rendered view, including when a polar
                // camera constraint made the original anchor unreachable.
                let visible = GlobeGestureAnchor.surface(at: p, in: bounds, camera: camera)
                let focus = visible ?? GlobePoint(latitude: camera.latitude, longitude: camera.longitude)
                let screen = visible == nil ? CGPoint(x: bounds.midX,y: bounds.midY) : p
                coordinator.longitude.wrappedValue = camera.longitude
                coordinator.latitude.wrappedValue = camera.latitude
                coordinator.onPinchIn?(focus, next, convert(screen, to: window),
                    GlobeGestureAnchor.metersPerPoint(at: screen,in: bounds,camera: camera))
            }
        case .ended, .cancelled, .failed:
            pinchFocus = nil
            coordinator.pinchBase = nil
            coordinator.latitude.wrappedValue = Double(renderer.latitude)
            coordinator.longitude.wrappedValue = Double(renderer.longitude)
            coordinator.distance.wrappedValue = Double(renderer.distance)
            handedOver = false
            onCameraReady?()
        default:
            break
        }
    }

    // Resolve from the same SwiftUI environment as the adjacent Map. This
    // also sees Noway's Settings override when it differs from iOS appearance.
    func applyMapAppearance(_ scheme: ColorScheme) {
        let style: UIUserInterfaceStyle = scheme == .dark ? .dark : .light
        guard resolvedStyle != style else { return }
        resolvedStyle = style
        overrideUserInterfaceStyle = style
        renderer?.refreshColors(traits: UITraitCollection(traitsFrom: [traitCollection,
            UITraitCollection(userInterfaceStyle: style)]))
        let clear: Double = style == .dark ? 0 : 1
        clearColor = MTLClearColor(red: clear, green: clear, blue: clear, alpha: 1)
        updateStarTimer()
        setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateStarTimer()
        updateOverlay()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { cancelFlight(updateBindings:false) }
        else { onCameraReady?() }
        updateStarTimer()
    }

    /// The view draws on demand, so the twinkle needs a slow timer of its
    /// own. It only runs for the dark theme while the view is on screen.
    /// Leaving the window invalidates it, so no deinit cleanup is needed.
    func updateStarTimer() {
        let wantsStars = window != nil
            && resolvedStyle == .dark
            && !(renderer?.reduceMotion ?? false)
        if wantsStars, starTimer == nil {
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                // The timer runs on the main run loop, so redrawing is safe
                // to claim main-actor isolation here.
                MainActor.assumeIsolated { self?.setNeedsDisplay() }
            }
            RunLoop.main.add(timer, forMode: .common)
            starTimer = timer
        } else if !wantsStars {
            starTimer?.invalidate()
            starTimer = nil
        }
    }

    /// Reuse one compact, accessible button per city and project its position.
    func updateOverlay() {
        guard let places = coordinator?.places else { return }
        let cities = Set(places.map(\.city))
        for (city, button) in pinned where !cities.contains(city) {
            button.removeFromSuperview()
            pinned[city] = nil
            pinnedPlaces[city] = nil
        }
        for place in places {
            let previousCount = pinnedPlaces[place.city]?.visits
            pinnedPlaces[place.city] = place
            if pinned[place.city] == nil {
                var config = UIButton.Configuration.glass()
                config.image = UIImage(systemName: "mappin", withConfiguration:
                    UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold))
                config.imagePadding = 4
                config.baseForegroundColor = .label
                config.contentInsets = .init(top: 4, leading: 8, bottom: 4, trailing: 8)
                config.titleTextAttributesTransformer = .init { input in
                    var attrs = input
                    attrs.font = UIFont.preferredFont(forTextStyle: .caption1)
                    return attrs
                }
                let button = UIButton(configuration: config)
                let city = place.city
                button.addAction(UIAction { [weak self, weak button] _ in
                    guard let self, let button, let memory = self.pinnedPlaces[city]?.memories.first else { return }
                    self.coordinator?.onOpen?(memory, self.windowCenter(of: button))
                }, for: .touchUpInside)
                button.accessibilityHint = NowayLocalized("Opens the memory")
                addSubview(button)
                pinned[city] = button
            }
            if previousCount != place.visits, let button = pinned[place.city] {
                button.configuration?.title = place.visits > 1 ? "\(place.city) +\(place.visits - 1)" : place.city
                button.accessibilityLabel = String(format: NowayLocalized("%@, %d memories"), place.city, place.visits)
                button.sizeToFit()
            }
        }
        positionOverlay()
    }

    /// Motion changes positions, never the marker's contents or its player
    /// lifecycle. Offscreen anchors are culled rather than pinned to a false city.
    private func positionOverlay() {
        guard let renderer, bounds.width > 0, bounds.height > 0 else { return }
        let latitude = Double(renderer.latitude), longitude = Double(renderer.longitude)
        let distance = Double(renderer.distance), aspect = Double(bounds.width / bounds.height)
        if let userPoint, let p = GlobeProjection.project(userPoint, cameraLatitude: latitude,
            cameraLongitude: longitude, distance: distance, aspect: aspect),
           abs(p.x) <= 1, abs(p.y) <= 1 {
            locationDot.center = CGPoint(x: bounds.midX + CGFloat(p.x) * bounds.width / 2,
                                         y: bounds.midY - CGFloat(p.y) * bounds.height / 2)
            locationDot.isHidden = false
        } else {
            locationDot.isHidden = true
        }
        for (city, button) in pinned {
            guard let place = pinnedPlaces[city], let projected = GlobeProjection.project(
                GlobePoint(latitude: place.coordinate.latitude, longitude: place.coordinate.longitude),
                cameraLatitude: latitude, cameraLongitude: longitude, distance: distance, aspect: aspect
            ), let center = GlobeProjection.markerCenter(x: projected.x, y: projected.y,
                viewport: bounds, size: button.bounds.size)
            else { button.isHidden = true; continue }
            button.center = center
            button.isHidden = false
        }
    }

    /// A subview's centre in screen coordinates, so the SwiftUI zoom overlay
    /// can start exactly where the card is, safe area included.
    private func windowCenter(of view: UIView) -> CGPoint {
        view.superview?.convert(view.center, to: nil) ?? view.center
    }
}

/// Degrees a full-width drag rotates at a given camera distance. Far out it
/// caps below a full turn so the globe never spins too fast.
func rotationSpeed(distance: Double) -> Double {
    min(90.0, 70.0 * pow(max(distance - 1, 0.02), 1.25))
}
#endif
