#if os(iOS)
import SwiftUI
import MetalKit
import ParallaxKit

/// Deterministic geometry baseline: no reconstructed depth or generated pixels.
struct SyntheticWindowView: View {
    @State private var eyeX: Float = 0
    @State private var eyeY: Float = 0
    @State private var distance: Float = 0.4
    @State private var failure: String?
    var body: some View {
        ZStack(alignment: .bottom) {
            SyntheticWindowCanvas(eye: SIMD3(eyeX, eyeY, distance), failure: $failure)
                .ignoresSafeArea()
            VStack {
                Text(failure ?? "Two layers · eye position in metres").font(.caption)
                Text("X \(eyeX, specifier: "%.3f") · Y \(eyeY, specifier: "%.3f") · Z \(distance, specifier: "%.3f")")
                    .font(.caption.monospacedDigit())
                Slider(value: $eyeX, in: -0.04...0.04).accessibilityLabel("Eye horizontal position")
                Slider(value: $eyeY, in: -0.04...0.04).accessibilityLabel("Eye vertical position")
                Slider(value: $distance, in: 0.25...0.65).accessibilityLabel("Eye distance")
                Button("Centre") { eyeX = 0; eyeY = 0; distance = 0.4 }.buttonStyle(.glass)
            }
            .padding().glassEffect(.regular, in: .rect(cornerRadius: 20)).padding()
        }
    }
}

private struct SyntheticWindowCanvas: UIViewRepresentable {
    let eye: SIMD3<Float>
    @Binding var failure: String?
    func makeCoordinator() -> SyntheticWindowRenderer { SyntheticWindowRenderer() }
    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.preferredFramesPerSecond = 60
        view.isUserInteractionEnabled = false
        do { try context.coordinator.configure(view) }
        catch { Task { @MainActor in failure = error.localizedDescription } }
        view.delegate = context.coordinator
        return view
    }
    func updateUIView(_ view: MTKView, context: Context) { context.coordinator.eye = eye }
}

@MainActor
private final class SyntheticWindowRenderer: NSObject, MTKViewDelegate {
    var eye = SIMD3<Float>(0, 0, 0.4)
    private var queue: (any MTLCommandQueue)?
    private var pipeline: (any MTLRenderPipelineState)?
    func configure(_ view: MTKView) throws {
        guard let device = view.device, let queue = device.makeCommandQueue() else {
            throw CocoaError(.featureUnsupported)
        }
        self.queue = queue
        let library = try device.makeLibrary(source: Self.shader, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "vertexMain")
        descriptor.fragmentFunction = library.makeFunction(name: "fragmentMain")
        descriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
        pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        guard let pipeline, let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable, let command = queue?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        let width = ScreenMetrics.current().width
        var panel = SIMD4<Float>(width, width * Float(view.bounds.height / max(view.bounds.width, 1)), 0, 0)
        var position = SIMD4(eye, 0)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&position, length: 16, index: 0)
        encoder.setFragmentBytes(&panel, length: 16, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        command.present(drawable)
        command.commit()
    }
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Raster { float4 position [[position]]; float2 panel; };
    vertex Raster vertexMain(uint id [[vertex_id]]) {
        float2 p = id == 0 ? float2(-1,-1) : (id == 1 ? float2(3,-1) : float2(-1,3));
        return {float4(p,0,1),p};
    }
    fragment float4 fragmentMain(Raster in [[stage_in]],
        constant float4 &eye [[buffer(0)]], constant float4 &panel [[buffer(1)]]) {
        float2 screen = in.panel * panel.xy * 0.5;
        // Intersect the eye-to-screen ray with two fixed planes behind the display.
        float2 background = screen + (screen-eye.xy) * 0.18 / eye.z;
        float2 foreground = screen + (screen-eye.xy) * 0.035 / eye.z;
        float2 grid = abs(fract(background/0.012 + 0.5)-0.5);
        float line = 1.0-smoothstep(0.025,0.065,min(grid.x,grid.y));
        float3 color = mix(float3(0.035,0.06,0.10),float3(0.28,0.65,0.8),line);
        // A solid foreground card occludes the complete grid. Changing viewpoint
        // reveals real grid content on one edge and hides it on the other.
        if (abs(foreground.x)<0.012 && abs(foreground.y)<0.022) {
            color = float3(0.95,0.37,0.12);
            if (abs(foreground.x)<0.0005 || abs(foreground.y)<0.0005) color = float3(1);
        }
        return float4(color,1);
    }
    """
}
#endif
