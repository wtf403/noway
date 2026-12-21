#if os(iOS)
import AVFoundation
import AuthenticationServices
import SwiftUI
import CoreGraphics
import MetalKit

struct NowayWelcome: View {
    @AppStorage(NowayPreferences.Key.haptics) private var hapticsEnabled = true
    @AppStorage(NowayLanguage.preferenceKey) private var languageRaw = NowayLanguage.system.rawValue
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var isLaunching = true
    @State private var policy: NowayLegalPolicy?
    @State private var loaderHaptic = 0
    @ScaledMetric(relativeTo: .largeTitle) private var welcomeTitleSize: CGFloat = 34

    private var mayEnterGallery: Bool {
        NowayAppleAccount.shared.privateLibraryState == .ready
    }

    /// Stored choice resolved against the device language, like Settings.
    private var effectiveLanguage: NowayLanguage {
        let choice = NowayLanguage(rawValue: languageRaw) ?? .system
        return choice == .system ? NowayLanguage.current : choice
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if mayEnterGallery {
                NowayGallery()
                    // Tear down any mounted player, selection or job sheet when
                    // the authenticated private library changes, even on refresh.
                    .id(NowayAppleAccount.shared.privateResultBinding?.epoch)
            } else {
                welcome
            }
            if !isLaunching && !mayEnterGallery {
                languageMenu
                    .padding(.top, 8)
                    .padding(.trailing, 18)
            }
            if isLaunching {
                NowayLoader()
            }
        }
        .animation(.easeOut(duration: 0.25), value: mayEnterGallery)
        .sensoryFeedback(.impact(weight: .light), trigger: loaderHaptic) { _, _ in
            hapticsEnabled
        }
        .task(id: scenePhase) {
            if scenePhase == .active { await NowayAppleAccount.shared.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: ASAuthorizationAppleIDProvider.credentialRevokedNotification)) { _ in
            Task { await NowayAppleAccount.shared.refresh() }
        }
        .task {
            guard isLaunching else { return }
            NowaySplashGate.shared.isShowing = true
            defer { NowaySplashGate.shared.isShowing = false }
            loaderHaptic += 1
            NowayLaunchSound.shared.play()
            try? await Task.sleep(for: .seconds(2.7))
            guard !Task.isCancelled else { return }
            loaderHaptic += 1
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            isLaunching = false
        }
    }

    private var ink: Color { scheme == .dark ? .white : .black }
    private var paper: Color { scheme == .dark ? .black : .white }

    /// Switches the interface language before signing in.
    private var languageMenu: some View {
        Menu {
            Picker(selection: $languageRaw) {
                ForEach(NowayLanguage.available) { language in
                    Text(language.nativeName).tag(language.rawValue)
                }
            } label: {
                Text(NowayLocalized("Language"))
            }
        } label: {
            Text(effectiveLanguage.rawValue.uppercased())
                .font(.system(.caption, design: .monospaced, weight: .semibold))
                .frame(minWidth: 20, minHeight: 24)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.capsule)
        .accessibilityLabel(NowayLocalized("Language"))
        .accessibilityIdentifier("noway.welcome.language")
    }

    private var welcome: some View {
        VStack(spacing: 16) {
            GeometryReader { area in
                let layout = WelcomeArtworkLayout(size: area.size,
                                                  wordmarkHeight: welcomeTitleSize * 1.55)
                ZStack {
                    WelcomeArtwork(layout: layout, inverted: scheme == .light)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                    Text("Noway")
                        .font(.system(.largeTitle, design: .monospaced, weight: .black))
                        .scaleEffect(1.55)
                        .tracking(-3)
                        .accessibilityAddTraits(.isHeader)
                        .position(x: area.size.width / 2, y: layout.wordmarkY)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            legalControls
            NowayAppleSignIn()
                .padding(.horizontal, 22)
                .frame(maxWidth: 420)
        }
        .foregroundStyle(ink)
        .padding(.bottom, 22)
        // The welcome scene itself spans the screen so the vector sky
        // can keep its own fixed black top margin beneath system chrome.
        .ignoresSafeArea(.container, edges: [.top, .bottom])
        .background(paper.ignoresSafeArea())
        .sheet(item: $policy) { selected in
            NowayLegalSheet(policy: selected)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(.thinMaterial)
                .preferredColorScheme(.dark)
        }
    }

    private var legalControls: some View {
        VStack(spacing: 2) {
            HStack(spacing: 4) {
                NowayText("By continuing, you agree to our")
                policyLink(.terms)
            }
            HStack(spacing: 4) {
                NowayText("and acknowledge our")
                policyLink(.privacy)
            }
        }
        .font(.caption)
        .foregroundStyle(ink.opacity(0.72))
        .multilineTextAlignment(.center)
        .frame(maxWidth: 420)
        .padding(.horizontal, 22)
    }

    private func policyLink(_ selected: NowayLegalPolicy) -> some View {
        Button {
            policy = selected
        } label: {
            Text(selected.title)
                .underline()
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(ink.opacity(0.72))
        .accessibilityIdentifier("noway.welcome.\(selected.rawValue)")
    }
}

private struct NowayLoader: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The curtain matches the star tunnel's own opening, so it lifts exactly
    /// as the stars start to show through instead of uncovering the screen
    /// in a separate step.
    @State private var curtain = 1.0

    var body: some View {
        ZStack {
            StarTunnel(reduceMotion: reduceMotion)
            Color.black.opacity(curtain)
        }
        .ignoresSafeArea()
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .accessibilityElement()
        .accessibilityLabel(NowayLocalized("Loading Noway"))
        .task {
            // Until the first frame, the tunnel is transparent; the curtain
            // covers that moment. It lifts quickly so the opening aperture
            // later reveals the app behind the splash, not a black layer.
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: reduceMotion ? 0.3 : 0.55)) {
                curtain = 0
            }
        }
    }
}

@MainActor
private final class NowayLaunchSound {
    static let shared = NowayLaunchSound()

    private let player: AVAudioPlayer?

    private init() {
        player = Bundle.main.url(forResource: "star-flyby", withExtension: "m4a", subdirectory: "LaunchSounds")
            .flatMap { try? AVAudioPlayer(contentsOf: $0) }
        player?.volume = 0.7
        player?.prepareToPlay()
    }

    func play() {
        player?.currentTime = 0
        player?.play()
    }
}

private struct StarTunnel: UIViewRepresentable {
    let reduceMotion: Bool

    func makeCoordinator() -> Renderer { Renderer() }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.backgroundColor = .clear
        view.isOpaque = false
        view.preferredFramesPerSecond = 60
        if let device = view.device {
            context.coordinator.prepare(device)
            view.delegate = context.coordinator
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        view.isPaused = reduceMotion
        view.enableSetNeedsDisplay = reduceMotion
        if reduceMotion { view.setNeedsDisplay() }
    }

    final class Renderer: NSObject, MTKViewDelegate {
        private var queue: MTLCommandQueue?
        private var pipeline: MTLRenderPipelineState?
        private var veilPipeline: MTLRenderPipelineState?
        private let start = CACurrentMediaTime()

        func prepare(_ device: MTLDevice) {
            queue = device.makeCommandQueue()
            do {
                let library = try device.makeLibrary(source: Self.shader, options: nil)
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: "starVertex")
                descriptor.fragmentFunction = library.makeFunction(name: "starFragment")
                let color = descriptor.colorAttachments[0]!
                color.pixelFormat = .bgra8Unorm
                color.isBlendingEnabled = true
                color.destinationRGBBlendFactor = .one
                pipeline = try device.makeRenderPipelineState(descriptor: descriptor)

                descriptor.vertexFunction = library.makeFunction(name: "veilVertex")
                descriptor.fragmentFunction = library.makeFunction(name: "veilFragment")
                color.sourceRGBBlendFactor = .sourceAlpha
                color.destinationRGBBlendFactor = .oneMinusSourceAlpha
                color.sourceAlphaBlendFactor = .one
                color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                veilPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            } catch {
                print("Star tunnel unavailable: \(error)")
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            if view.isPaused { view.setNeedsDisplay() }
        }

        func draw(in view: MTKView) {
            guard let pipeline, let buffer = queue?.makeCommandBuffer(),
                  let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
                  let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
            let elapsed = view.isPaused ? 0 : CACurrentMediaTime() - start
            var frame = Self.uniforms(size: view.drawableSize, time: Float(elapsed))
            var veil = SIMD4<Float>(
                Float(view.drawableSize.width),
                Float(view.drawableSize.height),
                Self.aperture(time: Float(elapsed)),
                0
            )
            if let veilPipeline {
                encoder.setRenderPipelineState(veilPipeline)
                encoder.setVertexBytes(&veil, length: MemoryLayout.size(ofValue: veil), index: 0)
                encoder.setFragmentBytes(&veil, length: MemoryLayout.size(ofValue: veil), index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBytes(&frame, length: MemoryLayout.size(ofValue: frame), index: 0)
            encoder.setFragmentBytes(&veil, length: MemoryLayout.size(ofValue: veil), index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: 21500)
            encoder.endEncoding()
            buffer.present(drawable)
            buffer.commit()
        }

        // The opening holds still, then a smooth ramp reaches a fast plateau.
        // Travel is the integral of speed, so stars never jump between phases.
        static func uniforms(size: CGSize, time: Float) -> SIMD4<Float> {
            let holdDuration: Float = 0.25
            let accelerationDuration: Float = 1.85
            let launchDuration: Float = 3
            let ramp = min(max((time - holdDuration) / accelerationDuration, 0), 1)
            let peakSpeed: Float = 4.5
            let speed = peakSpeed * ramp * ramp * (3 - 2 * ramp)
            var travel = peakSpeed * accelerationDuration * (pow(ramp, 3) - 0.5 * pow(ramp, 4))
            travel += speed * max(0, min(time, launchDuration) - holdDuration - accelerationDuration)
            return SIMD4(Float(size.width), Float(size.height), travel, speed)
        }

        static func aperture(time: Float) -> Float {
            let opening = min(max((time - 2.7) / 0.3, 0), 1)
            return opening * opening * opening
        }

        static let shader = """
        #include <metal_stdlib>
        using namespace metal;

        struct Star {
            float4 position [[position]];
            float2 uv;
            float light;
            float distance;
        };

        struct Fullscreen {
            float4 position [[position]];
        };

        float randomUnit(uint n) {
            n ^= n >> 16;
            n *= 0x7feb352du;
            n ^= n >> 15;
            n *= 0x846ca68bu;
            n ^= n >> 16;
            return float(n) * 2.3283064e-10f;
        }

        vertex Star starVertex(uint corner [[vertex_id]], uint id [[instance_id]],
                               constant float4 &frame [[buffer(0)]]) {
            float2 size = frame.xy;
            float unit = min(size.x, size.y);
            float outer = length(size) * 0.55 / unit;
            float inner = 0.0005;
            float span = log(outer / inner);
            // Uniform log depth gives constant fractional expansion. Keeping the
            // ray tied to the star avoids a visible reset ring at the center.
            float phase = randomUnit(id) + frame.z * (0.75 + 0.5 * randomUnit(id+24000)) / span;
            float radius = inner * exp(fract(phase) * span);
            uint seed = id;
            float angle = randomUnit(seed + 32000) * 6.2831853;
            float2 ray = float2(cos(angle), sin(angle));
            float2 normal = float2(-ray.y, ray.x);
            float weight = randomUnit(seed + 240000);
            float width = (0.002 + 0.003 * weight) * pow(radius, 0.74);
            float trail = radius * (0.0005 + 0.027 * frame.w + 0.009 * frame.w * frame.w) * (0.55 + randomUnit(seed + 320000));
            float2 uv = float2(corner & 1, corner >> 1) * 2.0 - 1.0;
            float2 point = ray * (radius + uv.x * trail) + normal * uv.y * width;
            float light = smoothstep(0.001, 0.09, radius) * (0.20 + 1.1 * weight * weight);
            return {float4(point * (2.0 * unit / size), 0, 1), uv, light, length(point) * unit};
        }

        fragment half4 starFragment(Star star [[stage_in]],
                                    constant float4 &veil [[buffer(1)]]) {
            float2 uv = star.uv;
            float glow = exp(-3.8 * uv.y * uv.y) * (1.0 - smoothstep(0.1, 1.0, abs(uv.x)));
            float radius = veil.z * length(veil.xy) * 0.62;
            float visible = smoothstep(radius - 40, radius, star.distance);
            if (visible <= 0) discard_fragment();
            return half4(half3(star.light * glow * visible), 1);
        }

        vertex Fullscreen veilVertex(uint corner [[vertex_id]]) {
            float2 position = float2(corner & 1, corner >> 1) * 2 - 1;
            return {float4(position, 0, 1)};
        }

        fragment half4 veilFragment(Fullscreen in [[stage_in]],
                                    constant float4 &frame [[buffer(0)]]) {
            float2 size = frame.xy;
            float edge = length(size);
            float radius = frame.z * edge * 0.62;
            float distance = length(in.position.xy - size * 0.5);
            float alpha = distance < radius ? 0 : 1;
            return half4(half3(0), half(alpha));
        }
        """
    }
}

/// Coordinates of the two ink scenes from WelcomeInk.svg. They are mapped to the
/// vector PDF's media box; they do not depend on its export DPI.
private struct WelcomeArtworkLayout {
    // Source coordinates match the editable SVG, including the new elbow
    // room around the sky's finished tips. The lower scene is unchanged.
    static let page = CGRect(x: -39, y: -23, width: 612, height: 907)
    static let skySource = CGRect(x: -39, y: -23, width: 612, height: 310)
    static let landscapeSource = CGRect(x: 0, y: 526.5, width: 540, height: 357.5)

    let sky: CGRect
    let landscape: CGRect
    let wordmarkY: CGFloat

    init(size: CGSize, wordmarkHeight: CGFloat) {
        let width = max(0, size.width)
        let height = max(0, size.height)
        let ratio = height / max(width, 1)
        let lift = min(height, max(0, min(14, (1.72 - ratio) * 42)))
        let room = height - lift
        let spaceAboveLandscape = min(room * 0.68, max(100, wordmarkHeight + 52))
        let land = Self.landscapeSource
        let fit = min(width / land.width, (room - spaceAboveLandscape) / land.height)
        let landscapeWidth = land.width * fit
        let landscapeHeight = land.height * fit
        let lower = CGRect(x: (width - landscapeWidth) / 2,
                           y: room - landscapeHeight,
                           width: landscapeWidth, height: landscapeHeight)

        // Aspect-fit each original scene independently. The sky starts
        // inside black corner margins; no cloud path meets a screen edge.
        let inset = max(12, min(17, width * 0.04))
        let skyTop = min(height, 20)
        let upper = Self.skySource
        let skyScale = min(max(0, width - 2 * inset) / upper.width,
                           max(0, lower.minY - skyTop) / upper.height)
        let skyWidth = upper.width * skyScale
        let pad = wordmarkHeight / 2 + 14
        // Measured ink extents inside each band, in source units: the sky's
        // lowest path is 278.7 below the band top, and the hills' first stroke
        // is 18.2 into the landscape band.
        let lastSkyInk = skyTop + 278.7 * skyScale
        let firstHillInk = lower.minY + 18.2 * fit
        let lowerMark = lastSkyInk + pad
        let upperMark = firstHillInk - pad

        sky = CGRect(x: (width - skyWidth) / 2, y: skyTop,
                     width: skyWidth, height: upper.height * skyScale)
        landscape = lower
        wordmarkY = lowerMark <= upperMark
            ? max(lowerMark, min(height / 2 - 12, upperMark))
            : (lastSkyInk + firstHillInk) / 2
    }

    func draw(_ page: CGPDFPage, in graphics: CGContext) {
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { return }
        draw(page, in: graphics, box: box, band: sky, source: Self.skySource)
        draw(page, in: graphics, box: box, band: landscape, source: Self.landscapeSource)
    }

    private func draw(_ page: CGPDFPage, in graphics: CGContext, box: CGRect,
                      band: CGRect, source: CGRect) {
        guard band.width > 0, band.height > 0 else { return }
        let xScale = (band.width / source.width) * Self.page.width / box.width
        let yScale = (band.height / source.height) * Self.page.height / box.height
        let sourcePDFLeft = box.minX + box.width * (source.minX - Self.page.minX) / Self.page.width
        let sourcePDFTop = box.maxY - box.height * (source.minY - Self.page.minY) / Self.page.height
        graphics.saveGState()
        graphics.clip(to: band)
        graphics.translateBy(x: band.minX, y: band.minY)
        graphics.scaleBy(x: xScale, y: -yScale)
        graphics.translateBy(x: -sourcePDFLeft, y: -sourcePDFTop)
        graphics.drawPDFPage(page)
        graphics.restoreGState()
    }
}

private struct WelcomeArtwork: View {
    let layout: WelcomeArtworkLayout
    let inverted: Bool
    private static let document = Bundle.main.url(forResource: "WelcomeInk", withExtension: "pdf")
        .flatMap { CGPDFDocument($0 as CFURL) }

    var body: some View {
        Canvas(opaque: false, rendersAsynchronously: true) { context, _ in
            guard let page = Self.document?.page(at: 1) else { return }
            context.withCGContext { graphics in
                layout.draw(page, in: graphics)
            }
        }
        .colorInvert(inverted)
    }
}

private extension View {
    @ViewBuilder func colorInvert(_ inverted: Bool) -> some View {
        if inverted { self.colorInvert() } else { self }
    }
}
#endif

#if os(iOS) || os(macOS)
import SwiftUI
import ParallaxKit

/// The same compact, permission-free panel can be rendered by the Mac snapshot
/// fixture as well as by the gallery. Only the host opens the recorder.
struct NowayFirstVideoPanel: View {
    @Environment(\.colorScheme) private var scheme
    private var ink: Color { scheme == .dark ? .white : .black }

    let state: FirstVideoHome
    let onPrimary: () -> Void
    let onSkip: () -> Void
    var allowsSkipping = true

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: state == .savedOnDevice ? "film.stack" : "viewfinder")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(ink)
                .accessibilityHidden(true)
            Text(NowayLocalized(state == .savedOnDevice ? "Your clip is saved" :
                      (state == .empty ? "No memories here yet" : "Record your first memory")))
                .font(.title.bold())
                .foregroundStyle(ink)
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(NowayLocalized(state == .savedOnDevice
                      ? "Choose where you filmed it when you’re ready to prepare it."
                      : "Find a view you want to keep. Hold your phone still and film it for a few seconds."))
                .font(.body)
                .foregroundStyle(ink.opacity(0.78))
                .lineLimit(nil)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.center)
            Button(action: onPrimary) {
                Label(NowayLocalized(state == .savedOnDevice ? "Choose a place" : "Open camera"),
                      systemImage: state == .savedOnDevice ? "mappin" : "camera.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(ink)
                    .font(.headline)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.capsule)
            .guideTarget(.draft, shape: .capsule)
            .accessibilityIdentifier(state == .savedOnDevice ? "noway.firstVideo.place" : "noway.firstVideo.camera")
            if state == .invitation && allowsSkipping {
                Button(action: onSkip) { Text(NowayLocalized("Not now")).foregroundStyle(ink) }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .accessibilityIdentifier("noway.firstVideo.skip")
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .accessibilityElement(children: .contain)
    }
}
#endif
