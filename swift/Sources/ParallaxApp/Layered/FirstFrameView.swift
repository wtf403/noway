#if os(iOS)
import SwiftUI
import MetalKit
import ParallaxKit

struct FirstFrameAsset: Decodable, Identifiable {
    var id: String { directory.lastPathComponent }
    let title: String
    let width: Int
    let height: Int
    let color: String
    let depth: String
    let background: String
    let nearMeters: Float
    let farMeters: Float
    var directory = URL(fileURLWithPath: "/")
    enum CodingKeys: String, CodingKey {
        case title, width, height, color, depth, background, nearMeters, farMeters
    }
    static func load() -> [FirstFrameAsset] {
        guard let root = Bundle.main.resourceURL?.appendingPathComponent("FirstFrames"),
              let directories = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return directories.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { directory in
            guard let data = try? Data(contentsOf: directory.appendingPathComponent("manifest.json")),
                  var asset = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
            asset.directory = directory
            return asset
        }
    }
}

@MainActor @Observable
final class FirstFrameControls {
    var original = false
    var manual = false
    var offset: Float = 0
    var error: String?
}

struct FirstFrameView: View {
    @State private var tracker = LayeredStillModel()
    @State private var controls = FirstFrameControls()
    @State private var assets = FirstFrameAsset.load()
    @State private var selection = 0
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if assets.indices.contains(selection) {
                let asset = assets[selection]
                FirstFrameMetalView(asset: asset, tracker: tracker, controls: controls)
                    .aspectRatio(CGFloat(asset.width) / CGFloat(asset.height), contentMode: .fill)
                    .clipped()
                    .id(asset.id)
                    .ignoresSafeArea()
                VStack {
                    HStack {
                        Text("First frames").font(.headline)
                        Spacer()
                        Text("\(selection + 1) / \(assets.count)").monospacedDigit()
                    }
                    Spacer()
                    VStack(spacing: 10) {
                        Text(controls.error ?? (controls.original ? "Original image" : tracker.status))
                            .font(.caption).multilineTextAlignment(.center)
                        HStack {
                            Button("Previous") { selection = (selection + assets.count - 1) % assets.count }
                            Spacer()
                            Button("Centre") { tracker.centre(); controls.offset = 0 }
                            Spacer()
                            Button("Next") { selection = (selection + 1) % assets.count }
                        }.buttonStyle(.glass)
                        Toggle("Compare original", isOn: $controls.original)
                        Toggle("Preview motion", isOn: $controls.manual)
                        if controls.manual {
                            Slider(value: $controls.offset, in: -0.02...0.02)
                                .accessibilityLabel("Horizontal viewpoint, minus to plus two centimetres")
                        }
                    }
                    .padding(14).glassEffect(.regular, in: .rect(cornerRadius: 18))
                }
                .padding(16)
            } else {
                Text("First-frame assets are missing. Run build-first-frames.py and rebuild.")
                    .padding()
            }
        }
        .task { await tracker.start() }
        .onDisappear { tracker.stop() }
        .onChange(of: phase) { _, value in
            if value == .active { Task { await tracker.start() } } else { tracker.stop() }
        }
    }
}

private struct FirstFrameMetalView: UIViewRepresentable {
    let asset: FirstFrameAsset
    let tracker: LayeredStillModel
    let controls: FirstFrameControls
    func makeCoordinator() -> FirstFrameRenderer {
        FirstFrameRenderer(asset: asset, tracker: tracker, controls: controls)
    }
    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.depthStencilPixelFormat = .depth32Float
        view.preferredFramesPerSecond = 60
        context.coordinator.configure(view)
        view.delegate = context.coordinator
        return view
    }
    func updateUIView(_ view: MTKView, context: Context) {}
}

@MainActor
private final class FirstFrameRenderer: NSObject, MTKViewDelegate {
    let asset: FirstFrameAsset
    let tracker: LayeredStillModel
    let controls: FirstFrameControls
    var queue: (any MTLCommandQueue)?
    var flatPipeline: (any MTLRenderPipelineState)?
    var meshPipeline: (any MTLRenderPipelineState)?
    var depthState: (any MTLDepthStencilState)?
    var color: (any MTLTexture)?
    var background: (any MTLTexture)?
    var depth: (any MTLTexture)?
    init(asset: FirstFrameAsset, tracker: LayeredStillModel, controls: FirstFrameControls) {
        self.asset = asset; self.tracker = tracker; self.controls = controls
    }
    func configure(_ view: MTKView) {
        do {
            guard let device = view.device else { throw Failure.invalidAsset }
            queue = device.makeCommandQueue()
            let library = try device.makeLibrary(source: FirstFrameShader.source, options: nil)
            func pipeline(vertex: String, fragment: String) throws -> any MTLRenderPipelineState {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = library.makeFunction(name: vertex)
                descriptor.fragmentFunction = library.makeFunction(name: fragment)
                descriptor.colorAttachments[0].pixelFormat = view.colorPixelFormat
                descriptor.depthAttachmentPixelFormat = view.depthStencilPixelFormat
                return try device.makeRenderPipelineState(descriptor: descriptor)
            }
            flatPipeline = try pipeline(vertex: "flatVertex", fragment: "flatFragment")
            meshPipeline = try pipeline(vertex: "meshVertex", fragment: "meshFragment")
            let descriptor = MTLDepthStencilDescriptor()
            descriptor.depthCompareFunction = .lessEqual
            descriptor.isDepthWriteEnabled = true
            depthState = device.makeDepthStencilState(descriptor: descriptor)
            let loader = MTKTextureLoader(device: device)
            let options: [MTKTextureLoader.Option: Any] = [.SRGB: true, .origin: MTKTextureLoader.Origin.topLeft.rawValue]
            color = try loader.newTexture(URL: asset.directory.appendingPathComponent(asset.color), options: options)
            background = try loader.newTexture(URL: asset.directory.appendingPathComponent(asset.background), options: options)
            let data = try Data(contentsOf: asset.directory.appendingPathComponent(asset.depth))
            guard asset.width > 1, asset.height > 1, data.count == asset.width * asset.height * 2,
                  color?.width == asset.width, color?.height == asset.height else { throw Failure.invalidAsset }
            let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Unorm,
                    width: asset.width, height: asset.height, mipmapped: false)
            textureDescriptor.usage = .shaderRead
            depth = device.makeTexture(descriptor: textureDescriptor)
            data.withUnsafeBytes { bytes in
                if let base = bytes.baseAddress {
                    depth?.replace(region: MTLRegionMake2D(0, 0, asset.width, asset.height),
                                   mipmapLevel: 0, withBytes: base, bytesPerRow: asset.width * 2)
                }
            }
            controls.error = nil
        } catch { controls.error = "Could not load frame: \(error.localizedDescription)" }
    }
    enum Failure: Error { case invalidAsset }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
    func draw(in view: MTKView) {
        guard let flatPipeline, let meshPipeline, let color, let background, let depth,
              let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let command = queue?.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        tracker.update()
        var eye = SIMD4(tracker.eye, tracker.referenceDistance)
        if controls.manual { eye = SIMD4(controls.offset, 0, tracker.referenceDistance, tracker.referenceDistance) }
        eye.x = min(max(eye.x, -0.02), 0.02)
        eye.y = min(max(eye.y, -0.02), 0.02)
        let screenWidth = Float(view.window?.windowScene?.screen.bounds.width ?? view.bounds.width)
        let physicalWidth = tracker.screen.width * Float(view.bounds.width) / max(screenWidth, 1)
        var geometry = SIMD4<Float>(physicalWidth, physicalWidth * Float(view.drawableSize.height / max(view.drawableSize.width, 1)), asset.nearMeters, asset.farMeters)
        var original: UInt32 = controls.original || (abs(eye.x) < 0.00001 && abs(eye.y) < 0.00001 && abs(eye.z-eye.w) < 0.00001) ? 1 : 0
        encoder.setVertexBytes(&eye, length: 16, index: 0)
        encoder.setVertexBytes(&geometry, length: 16, index: 1)
        encoder.setFragmentBytes(&eye, length: 16, index: 0)
        encoder.setFragmentBytes(&geometry, length: 16, index: 1)
        encoder.setFragmentBytes(&original, length: 4, index: 2)
        encoder.setVertexTexture(depth, index: 0)
        encoder.setFragmentTexture(color, index: 0)
        encoder.setFragmentTexture(background, index: 1)
        encoder.setRenderPipelineState(flatPipeline)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        if original == 0 {
            encoder.setDepthStencilState(depthState)
            encoder.setRenderPipelineState(meshPipeline)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6,
                                   instanceCount: (asset.width - 1) * (asset.height - 1))
        }
        encoder.endEncoding()
        command.present(drawable)
        command.commit()
    }
}
#endif
