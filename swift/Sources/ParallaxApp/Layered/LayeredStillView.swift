#if os(iOS)
import SwiftUI
import ARKit
import AVFoundation
import MetalKit
import ParallaxKit
import QuartzCore

@MainActor
@Observable
final class LayeredStillModel: NSObject, ARSessionDelegate {
    var status = "Camera off · centred preview"
    var eye = SIMD3<Float>(0, 0, 0.4)
    var screen = ScreenMetrics.current()
    var referenceDistance: Float = 0.4
    private let session = ARSession()
    private var sample: SIMD3<Float>?
    private var reference: SIMD2<Float>?
    private var sampleTime: Double = 0
    private var renderTime: Double = 0
    private var active = false

    func start() async {
        active = true
        guard ARFaceTrackingConfiguration.isSupported else {
            active = false
            status = "Face tracking unavailable · centred preview"; return
        }
        let allowed = await AVCaptureDevice.requestAccess(for: .video)
        guard active else { return }
        guard allowed else { active = false; status = "Camera access denied · centred preview"; return }
        session.delegate = self
        let configuration = ARFaceTrackingConfiguration()
        configuration.maximumNumberOfTrackedFaces = 1
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        status = "Looking for your face"
    }

    func stop() {
        active = false
        session.pause()
        sample = nil
        reference = nil
        eye = SIMD3(0, 0, 0.4)
        status = "Camera off · centred preview"
    }

    func centre() {
        guard let sample else { return }
        reference = SIMD2(sample.x, sample.y)
        referenceDistance = min(max(sample.z, 0.2), 0.8)
    }

    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard let face = frame.anchors.compactMap({ $0 as? ARFaceAnchor }).first,
              face.isTracked else { return }
        // Portrait view matrix includes the sensor-to-interface rotation. Do not
        // mirror a selfie preview: these are physical camera-space coordinates.
        let cameraFromFace = frame.camera.viewMatrix(for: .portrait) * face.transform
        let midpoint = (face.leftEyeTransform.columns.3 + face.rightEyeTransform.columns.3) * 0.5
        let p = cameraFromFace * midpoint
        let value = SIMD3(p.x, p.y, -p.z)
        Task { @MainActor [weak self] in
            guard let self, self.active, value.z > 0.15, value.z < 1.5 else { return }
            self.sample = value
            self.sampleTime = CACurrentMediaTime()
            if self.reference == nil { self.centre() }
        }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        Task { @MainActor [weak self] in self?.status = "Tracking failed · returning to centre"; self?.sample = nil }
    }

    nonisolated func sessionWasInterrupted(_ session: ARSession) {
        Task { @MainActor [weak self] in self?.sample = nil; self?.status = "Tracking interrupted" }
    }

    func update() {
        let now = CACurrentMediaTime()
        let dt = min(max(now - renderTime, 0), 0.1)
        renderTime = now
        var target = SIMD3<Float>(0, 0, 0.4)
        if let sample, let reference, now - sampleTime < 0.25 {
            // First-face calibration maps lateral position to the window centre.
            // Distance remains measured; the camera is assumed flush with the glass.
            target = SIMD3(min(max(sample.x - reference.x, -0.03), 0.03),
                           min(max(sample.y - reference.y, -0.03), 0.03),
                           min(max(sample.z, 0.2), 0.8))
            status = "Tracking · move gently left and right"
        } else if now - sampleTime < 0.5, sample != nil {
            target = eye
        } else if active {
            status = "Face lost · returning to centre"
        }
        eye += (target - eye) * Float(1 - exp(-dt / 0.065))
    }
}

struct LayeredStillView: View {
    @State private var model = LayeredStillModel()
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ZStack {
            LayeredMetalView(model: model).ignoresSafeArea()
            VStack {
                Text("A window into depth").font(.title2.bold())
                Text("Two-layer still prototype").font(.caption)
                Spacer()
                Text(model.status).font(.footnote).multilineTextAlignment(.center)
                Text("Move up to 3 cm. Look behind the orange columns.")
                    .font(.caption).multilineTextAlignment(.center)
                Button("Centre view") { model.centre() }.buttonStyle(.glass)
                    .buttonBorderShape(.capsule)
            }
            .padding(24)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 28))
        }
        .task { await model.start() }
        .onDisappear { model.stop() }
        .onChange(of: phase) { _, value in
            if value == .active { Task { await model.start() } } else { model.stop() }
        }
    }
}

private struct LayeredMetalView: UIViewRepresentable {
    let model: LayeredStillModel
    func makeCoordinator() -> LayeredStillRenderer { LayeredStillRenderer(model: model) }
    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.preferredFramesPerSecond = 60
        view.isOpaque = true
        context.coordinator.configure(view)
        view.delegate = context.coordinator
        return view
    }
    func updateUIView(_ view: MTKView, context: Context) {}
}

@MainActor
private final class LayeredStillRenderer: NSObject, MTKViewDelegate {
    let model: LayeredStillModel
    var queue: (any MTLCommandQueue)?
    var pipeline: (any MTLRenderPipelineState)?
    var background: (any MTLTexture)?
    var foreground: (any MTLTexture)?
    init(model: LayeredStillModel) { self.model = model }

    func configure(_ view: MTKView) {
        do {
            guard let device = view.device else { throw RenderError.unavailable }
            queue = device.makeCommandQueue()
            let library = try device.makeLibrary(source: Self.shader, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "windowVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "windowFragment")
            descriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            let loader = MTKTextureLoader(device: device)
            let options: [MTKTextureLoader.Option: Any] = [.SRGB: false, .origin: MTKTextureLoader.Origin.topLeft.rawValue]
            background = try loader.newTexture(cgImage: Self.image(foreground: false), options: options)
            foreground = try loader.newTexture(cgImage: Self.image(foreground: true), options: options)
        } catch { model.status = "Unable to create Metal scene: \(error.localizedDescription)" }
    }
    enum RenderError: Error { case unavailable }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        guard let pipeline, let background, let foreground,
              let drawable = view.currentDrawable, let pass = view.currentRenderPassDescriptor,
              let command = queue?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        model.update()
        var eye = SIMD4(model.eye, 0)
        var geometry = SIMD4<Float>(model.screen.width, model.screen.height, model.referenceDistance, 0)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&eye, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.setFragmentBytes(&geometry, length: MemoryLayout<SIMD4<Float>>.stride, index: 1)
        encoder.setFragmentTexture(background, index: 0)
        encoder.setFragmentTexture(foreground, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        command.present(drawable)
        command.commit()
    }

    /// Manually authored RGBA layers. The background is complete even behind the
    /// columns; no hole filling or ML model runs during playback.
    static func image(foreground: Bool) -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = !foreground
        return UIGraphicsImageRenderer(size: CGSize(width: 768, height: 1536), format: format).image { context in
            let c = context.cgContext
            if foreground {
                UIColor(red: 0.93, green: 0.38, blue: 0.16, alpha: 1).setFill()
                for x in [110, 530] {
                    c.fill(CGRect(x: x, y: 360, width: 110, height: 850))
                    c.fill(CGRect(x: x - 20, y: 345, width: 150, height: 35))
                    c.fill(CGRect(x: x - 20, y: 1190, width: 150, height: 40))
                    UIColor.white.withAlphaComponent(0.2).setFill()
                    c.fill(CGRect(x: x + 8, y: 390, width: 10, height: 780))
                    UIColor(red: 0.93, green: 0.38, blue: 0.16, alpha: 1).setFill()
                }
            } else {
                UIColor(red: 0.04, green: 0.13, blue: 0.18, alpha: 1).setFill()
                c.fill(CGRect(x: 0, y: 0, width: 768, height: 1536))
                for row in 0..<16 {
                    for column in 0..<8 where (row + column).isMultiple(of: 2) {
                        UIColor(red: 0.08, green: 0.25, blue: 0.29, alpha: 1).setFill()
                        c.fill(CGRect(x: column * 96, y: row * 96, width: 96, height: 96))
                    }
                }
                UIColor(red: 0.98, green: 0.83, blue: 0.46, alpha: 1).setFill()
                c.fillEllipse(in: CGRect(x: 235, y: 600, width: 300, height: 300))
                c.setStrokeColor(UIColor.white.withAlphaComponent(0.6).cgColor)
                c.setLineWidth(3)
                c.stroke(CGRect(x: 65, y: 300, width: 638, height: 960))
            }
        }.cgImage!
    }

    static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Vertex { float4 position [[position]]; float2 uv; };
    vertex Vertex windowVertex(uint id [[vertex_id]]) {
        float2 p = id == 0 ? float2(-1,-1) : (id == 1 ? float2(3,-1) : float2(-1,3));
        return {float4(p,0,1), float2(p.x*0.5+0.5,0.5-p.y*0.5)};
    }
    float2 planeUV(float2 screen, float3 eye, float depth, float2 size, float reference) {
        float2 point = screen + (screen-eye.xy)*depth/eye.z;
        float2 extent = size*(reference+depth)/reference;
        return float2(point.x/extent.x+0.5,0.5-point.y/extent.y);
    }
    fragment float4 windowFragment(Vertex in [[stage_in]],
        constant float4 &eye [[buffer(0)]], constant float4 &geometry [[buffer(1)]],
        texture2d<float> background [[texture(0)]], texture2d<float> foreground [[texture(1)]]) {
        constexpr sampler sampleFilter(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 screen = (in.uv-float2(0.5))*geometry.xy*float2(1,-1);
        // A shallow foreground plane and a deeper, fully completed backdrop.
        float2 bgUV = planeUV(screen,eye.xyz,0.18,geometry.xy,geometry.z);
        float2 fgUV = planeUV(screen,eye.xyz,0.035,geometry.xy,geometry.z);
        // The authored backdrop extends 50% beyond the neutral window.
        bgUV = 0.5 + (bgUV-0.5)/1.5;
        float4 bg = background.sample(sampleFilter,bgUV);
        float4 fg = foreground.sample(sampleFilter,fgUV);
        if (any(fgUV < 0) || any(fgUV > 1)) fg = float4(0);
        // UIKit textures contain premultiplied alpha.
        return float4(fg.rgb + bg.rgb*(1-fg.a),1);
    }
    """
}
#endif
