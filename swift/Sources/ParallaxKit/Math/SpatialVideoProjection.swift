import simd

/// CPU reference for the layered-video Metal ray. Distances are an authored
/// relief behind the screen, not the projection camera's clipping planes.
public enum SpatialVideoProjection {
    public static func sourceUV(
        screenUV: SIMD2<Float>, eye: SIMD3<Float>, screenSize: SIMD2<Float>,
        distance: Float, referenceDistance: Float
    ) -> SIMD2<Float> {
        let z = max(eye.z, 0.2)
        let reference = max(referenceDistance, 0.2)
        let panel = simd_max(screenSize, SIMD2(repeating: 0.001))
        let flip = SIMD2<Float>(1, -1)
        let point = (screenUV - 0.5) * panel * flip
        let surface = point * (1 + distance / z) - SIMD2(eye.x, eye.y) * distance / z
        return 0.5 + surface / (panel * (1 + distance / reference)) * flip
    }
}
