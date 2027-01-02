import Foundation
import Metal
import MetalKit
import CoreVideo
import simd

/// Reports first-frame readiness: actual presentation on device, successful GPU work on Simulator.
public enum FramePresentation {
    public static func observe(
        _ drawable: any MTLDrawable, on commandBuffer: any MTLCommandBuffer,
        perform: @escaping @Sendable () -> Void
    ) {
        #if targetEnvironment(simulator)
        // The simulator SDK has no drawable presentation callback. Don't signal a failed frame.
        commandBuffer.addCompletedHandler { buffer in
            if buffer.status == .completed { perform() }
        }
        #else
        drawable.addPresentedHandler { _ in perform() }
        #endif
    }
}

public enum RenderPath: String, Sendable, CaseIterable, Codable {
    /// Content placed behind the screen and drawn with the off-axis projection.
    case projectedPlane
    /// Content on the screen with a texture-lookup displacement. The reference path.
    case fragmentWarp
    /// Content on the screen with a heightfield raymarch. Keeps foreground geometry
    /// in front of background at depth edges instead of stretching the texture.
    case rayMarch
}

public enum RenderError: Error, Equatable {
    case noDevice
    case libraryCompilationFailed(String)
    case missingFunction(String)
    case pipelineCreationFailed(String)
    case textureCacheUnavailable
    case frameTextureUnavailable
}

/// How a decoded frame is mapped onto a view whose aspect it does not match.
///
/// The alternative is stretching, which distorts faces and circles; letterboxing
/// would bring back the black bands the app is built to avoid. Centre-cropping
/// keeps the pixel aspect correct and fills the view edge to edge.
public enum AspectFill {
    /// Texture-coordinate scale for sampling `(uv - 0.5) * scale + 0.5`.
    ///
    /// A view wider than the source keeps the full width and crops vertically; a
    /// narrower view keeps the full height and crops horizontally. A scale of 1
    /// leaves the image untouched.
    public static func cropScale(sourceAspect: Float, viewAspect: Float) -> SIMD2<Float> {
        guard sourceAspect > 0, viewAspect > 0 else { return SIMD2<Float>(1, 1) }
        if viewAspect >= sourceAspect {
            return SIMD2<Float>(1, sourceAspect / viewAspect)
        }
        return SIMD2<Float>(viewAspect / sourceAspect, 1)
    }
}

/// Uniform layout must match `WarpUniforms` in the shader source exactly.
private struct WarpUniforms {
    var projection: simd_float4x4
    var head: SIMD4<Float>
    var screen: SIMD4<Float>
    var params: SIMD4<Float>
    var debug: SIMD4<Float>
    var ray: SIMD4<Float>
    var relief: SIMD4<Float>
    var crop: SIMD4<Float>
}

/// The window renderer.
///
/// Two paths share one uniform block and one vertex format. The projected-plane path
/// places the video behind the screen and lets the off-axis projection decide what is
/// visible through it, which is the geometrically honest version. The fragment-warp
/// path keeps the image on the screen and shifts the texture lookup instead; it is
/// cheaper and wrong at large head offsets, and it exists as the reference the thesis
/// compares against.
public final class ParallaxRenderer: NSObject, ParallaxRendering, MTKViewDelegate {

    public let device: MTLDevice
    private var nextPresentation: (@Sendable () -> Void)?

    /// One-shot video frame notification, using the platform's FramePresentation semantics.
    public func onNextFramePresented(_ action: (@Sendable () -> Void)?) {
        lock.lock()
        nextPresentation = action
        lock.unlock()
    }

    public var projection: OffAxisProjection
    public var debugMode: DebugMode = .off
    public var renderPath: RenderPath = .projectedPlane

    /// Scales the parallax. 1 is the authored amount, 0 flattens the effect entirely,
    /// which is the setting used to demonstrate the difference during evaluation.
    public var parallaxScale: Float = 1
    /// Maximum displacement as a fraction of the screen, in texture coordinates.
    ///
    /// The warp reads depth, so without a clamp a wrong depth sample near an
    /// occlusion edge pulls texture from outside the image and tears the border.
    /// This is the value the shader reads as params.z.
    public var parallaxClamp: Float = 0.03
    /// Pixel format of the decoded depth buffer. A frame-locked 10-bit depth video
    /// uses `.r16Unorm`, which exposes its luma plane as a normalised sample. The
    /// older CPU block matcher stores grey BGRA and keeps the default.
    public var depthPixelFormat: MTLPixelFormat = .bgra8Unorm
    /// Distance in metres between the screen and the content plane.
    public var planeDistance: Float = 0.35
    /// Samples along each view ray in the raymarch path.
    public var raymarchSteps: Int = 32
    /// Bisection passes used to sharpen the hit found by the coarse march.
    public var raymarchRefinements: Int = 6

    /// Authored distances behind the screen, independent of camera clipping planes.
    public var videoRelief: SIMD3<Float>? // near, far, reference eye distance

    /// Aspect of the newest frame, width over height, used to centre-crop it to the
    /// view instead of stretching it. Nil until the first frame arrives.
    private var sourceAspect: Float?

    private let commandQueue: MTLCommandQueue
    private let planePipeline: MTLRenderPipelineState
    private let warpPipeline: MTLRenderPipelineState
    private let raymarchPipeline: MTLRenderPipelineState
    private let layeredRaymarchPipeline: MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache
    private let placeholderDepth: MTLTexture

    private let lock = NSLock()
    private var pendingFrame: VideoFrame?
    private var shownFrame: VideoFrame?
    private var headPosition = OneEuroFilter3(minimumCutoff: 1.0, beta: 0.01)
    private var filteredHead: SIMD3<Float>?
    private var lastPoseTimestamp: TimeInterval?

    public init(device: MTLDevice? = nil, projection: OffAxisProjection) throws {
        guard let device = device ?? MTLCreateSystemDefaultDevice() else {
            throw RenderError.noDevice
        }
        guard let queue = device.makeCommandQueue() else {
            throw RenderError.noDevice
        }

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: WarpShader.source, options: nil)
        } catch {
            throw RenderError.libraryCompilationFailed("\(error)")
        }

        func function(_ name: String) throws -> MTLFunction {
            guard let function = library.makeFunction(name: name) else {
                throw RenderError.missingFunction(name)
            }
            return function
        }

        func pipeline(vertex: String, fragment: String) throws -> MTLRenderPipelineState {
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = try function(vertex)
            descriptor.fragmentFunction = try function(fragment)
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            do {
                return try device.makeRenderPipelineState(descriptor: descriptor)
            } catch {
                throw RenderError.pipelineCreationFailed("\(error)")
            }
        }

        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard status == kCVReturnSuccess, let cache else {
            throw RenderError.textureCacheUnavailable
        }

        let placeholderDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false
        )
        placeholderDescriptor.usage = .shaderRead
        guard let placeholder = device.makeTexture(descriptor: placeholderDescriptor) else {
            throw RenderError.textureCacheUnavailable
        }

        self.device = device
        self.commandQueue = queue
        self.planePipeline = try pipeline(vertex: "planeVertex", fragment: "planeFragment")
        self.warpPipeline = try pipeline(vertex: "warpVertex", fragment: "warpFragment")
        self.raymarchPipeline = try pipeline(vertex: "warpVertex", fragment: "raymarchFragment")
        self.layeredRaymarchPipeline = try pipeline(
            vertex: "warpVertex", fragment: "layeredRaymarchFragment"
        )
        self.textureCache = cache
        self.placeholderDepth = placeholder
        self.projection = projection
        super.init()
    }

    // MARK: - ParallaxRendering

    @MainActor
    public func attach(to view: MTKView) {
        view.device = device
        view.delegate = self
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .invalid
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.preferredFramesPerSecond = 60
        view.isPaused = false
        view.enableSetNeedsDisplay = false
    }

    public func update(headPose: HeadPose?) {
        guard let headPose else { return }
        let target = headPose.screenFramePosition

        lock.lock()
        defer { lock.unlock() }

        // Delta time comes from the pose clock, not the wall clock, so a stall in
        // delivery does not read as a very slow head movement.
        let delta: Float
        if let last = lastPoseTimestamp {
            delta = Float(max(min(headPose.timestamp - last, 0.1), 1.0 / 240.0))
        } else {
            delta = 1.0 / 60.0
        }
        lastPoseTimestamp = headPose.timestamp

        filteredHead = headPosition.filter(target, deltaTime: delta)
    }

    public func enqueue(frame: VideoFrame) {
        lock.lock()
        pendingFrame = frame
        lock.unlock()
    }

    // MARK: - MTKViewDelegate

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    public func draw(in view: MTKView) {
        lock.lock()
        if let pending = pendingFrame {
            shownFrame = pending
            pendingFrame = nil
        }
        let frame = shownFrame
        let head = filteredHead ?? SIMD3<Float>(0, 0, 0.5)
        lock.unlock()

        guard
            let frame,
            let colourTexture = texture(from: frame.colour, pixelFormat: .bgra8Unorm),
            let drawable = view.currentDrawable,
            let descriptor = view.currentRenderPassDescriptor,
            let commandBuffer = commandQueue.makeCommandBuffer(),
            let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
        else { return }

        let depth = frame.depth.flatMap { depthTexture(from: $0) }
            ?? placeholderDepth
        let backgroundColour = frame.backgroundColour.flatMap {
            texture(from: $0, pixelFormat: .bgra8Unorm)
        }
        let backgroundDepth = frame.backgroundDepth.flatMap { depthTexture(from: $0) }
        let foregroundAlpha = frame.foregroundAlpha.flatMap {
            texture(from: $0, pixelFormat: .bgra8Unorm)
        }
        let usesLayers = frame.hasBackgroundLayers && backgroundColour != nil
            && backgroundDepth != nil && foregroundAlpha != nil
            && renderPath == .rayMarch

        let scale = max(parallaxScale, 0)
        sourceAspect = Float(CVPixelBufferGetWidth(frame.colour))
            / Float(max(1, CVPixelBufferGetHeight(frame.colour)))
        let crop = cropScale(for: view.drawableSize)
        let uniforms = WarpUniforms(
            projection: projection.projectionMatrix(head: head),
            head: SIMD4<Float>(head.x, head.y, head.z, 0),
            screen: SIMD4<Float>(
                projection.screen.width * 0.5,
                projection.screen.height * 0.5,
                projection.nearPlane,
                projection.farPlane
            ),
            params: SIMD4<Float>(
                max(planeDistance * scale, 0.0001),
                scale,
                max(parallaxClamp, 0),
                frame.depth == nil ? 0 : 1
            ),
            debug: SIMD4<Float>(Float(debugCode(debugMode)), 0, 0, 0),
            ray: SIMD4<Float>(
                Float(raymarchSteps), Float(raymarchRefinements), usesLayers ? 1 : 0, 0
            ),
            relief: videoRelief.map { SIMD4<Float>($0.x, $0.y, $0.z, 1) } ?? .zero,
            crop: SIMD4<Float>(crop.x, crop.y, 0, 0)
        )

        encoder.setRenderPipelineState(usesLayers ? layeredRaymarchPipeline : pipeline(for: renderPath))
        encoder.setVertexBytes([uniforms], length: MemoryLayout<WarpUniforms>.stride, index: 0)
        encoder.setFragmentBytes([uniforms], length: MemoryLayout<WarpUniforms>.stride, index: 0)
        encoder.setFragmentTexture(colourTexture, index: 0)
        encoder.setFragmentTexture(depth, index: 1)
        if usesLayers, let backgroundColour, let backgroundDepth, let foregroundAlpha {
            encoder.setFragmentTexture(backgroundColour, index: 2)
            encoder.setFragmentTexture(backgroundDepth, index: 3)
            encoder.setFragmentTexture(foregroundAlpha, index: 4)
        }
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        lock.lock()
        let onPresented = nextPresentation
        nextPresentation = nil
        lock.unlock()
        if let onPresented {
            FramePresentation.observe(drawable, on: commandBuffer, perform: onPresented)
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    /// Texture-coordinate scale that centre-crops the source to the view's aspect.
    ///
    /// Sampling `(uv - 0.5) * scale + 0.5` shows the middle `1 / scale` of the
    /// source. A view wider than the source keeps full width and crops vertically;
    /// a narrower one (a portrait phone showing a portrait clip) keeps full height.
    /// Scale 1 leaves the image untouched.
    private func cropScale(for viewSize: CGSize) -> SIMD2<Float> {
        guard viewSize.width > 0, viewSize.height > 0, let sourceAspect, sourceAspect > 0 else {
            return SIMD2<Float>(1, 1)
        }
        return AspectFill.cropScale(
            sourceAspect: sourceAspect,
            viewAspect: Float(viewSize.width / viewSize.height)
        )
    }

    // MARK: - Helpers

    private func pipeline(for path: RenderPath) -> MTLRenderPipelineState {
        switch path {
        case .projectedPlane: planePipeline
        case .fragmentWarp: warpPipeline
        case .rayMarch: raymarchPipeline
        }
    }

    private func debugCode(_ mode: DebugMode) -> Int {
        switch mode {
        case .off: 0
        case .wireframe: 1
        case .depth: 2
        case .fullScreen: 3
        }
    }

    private func texture(
        from buffer: CVPixelBuffer,
        pixelFormat: MTLPixelFormat,
        planeIndex: Int = 0
    ) -> MTLTexture? {
        let planar = CVPixelBufferIsPlanar(buffer)
        let width = planar ? CVPixelBufferGetWidthOfPlane(buffer, planeIndex) : CVPixelBufferGetWidth(buffer)
        let height = planar ? CVPixelBufferGetHeightOfPlane(buffer, planeIndex) : CVPixelBufferGetHeight(buffer)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, buffer, nil, pixelFormat, width, height,
            planeIndex, &cvTexture
        )
        guard status == kCVReturnSuccess, let cvTexture else { return nil }
        return CVMetalTextureGetTexture(cvTexture)
    }

    /// 10-bit bi-planar buffers normally wrap directly as a single-channel texture.
    /// If the texture cache refuses the surface, copy its luma plane into an r16
    /// texture. P010 samples are left-aligned; accepting either representation keeps
    /// the fallback usable across capture and decoder pools.
    private func depthTexture(from buffer: CVPixelBuffer) -> MTLTexture? {
        if let texture = texture(from: buffer, pixelFormat: depthPixelFormat),
           depthPixelFormat != .r16Unorm || CVPixelBufferIsPlanar(buffer) {
            return texture
        }
        guard depthPixelFormat == .r16Unorm,
              CVPixelBufferIsPlanar(buffer),
              CVPixelBufferGetPlaneCount(buffer) > 0 else { return nil }

        let format = CVPixelBufferGetPixelFormatType(buffer)
        let fullRange = format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let videoRange = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        guard fullRange || videoRange else { return nil }

        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .r16Unorm, width: width, height: height, mipmapped: false
        )
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }

        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return nil }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        var expanded = [UInt16](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)
            for x in 0..<width {
                let raw = row[x]
                let code = raw > 1023 ? raw >> 6 : raw
                let normalised: Float
                if fullRange {
                    normalised = Float(min(code, 1023)) / 1023
                } else {
                    normalised = Float(max(0, min(code, 940)) - 64) / (940 - 64)
                }
                expanded[y * width + x] = UInt16((normalised * 65535).rounded())
            }
        }
        expanded.withUnsafeBytes { bytes in
            if let address = bytes.baseAddress {
                texture.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0, withBytes: address, bytesPerRow: width * 2
                )
            }
        }
        return texture
    }
}
