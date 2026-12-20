import simd

/// A screen at z=0, with the viewer at positive z and scene surfaces behind it.
public enum LayeredWindow {
    public static let referenceDistance: Float = 0.4

    public static func screenPoint(scene: SIMD3<Float>, eye: SIMD3<Float>) -> SIMD2<Float> {
        (eye.z * SIMD2(scene.x, scene.y) - scene.z * SIMD2(eye.x, eye.y)) / (eye.z - scene.z)
    }

    /// Inverse ray intersection with a plane, expressed as its neutral-view image UV.
    /// Baking this reference scale makes both authored layers align at the centre view.
    public static func textureUV(screen: SIMD2<Float>, eye: SIMD3<Float>,
                                 depth: Float, size: SIMD2<Float>) -> SIMD2<Float> {
        let point = screen + (screen - SIMD2(eye.x, eye.y)) * depth / eye.z
        let extent = size * (referenceDistance + depth) / referenceDistance
        return SIMD2(point.x / extent.x + 0.5, 0.5 - point.y / extent.y)
    }
}
