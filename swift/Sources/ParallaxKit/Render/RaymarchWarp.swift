import Foundation
import simd

/// CPU mirror of the heightfield raymarch in `WarpShader`.
///
/// The shader is the implementation that ships, but it cannot run in a unit test.
/// Keeping the same walk here pins down the properties the effect relies on: the
/// image is untouched at the resting pose, and a near surface stops the ray before a
/// far one, which is what an offset warp cannot do at a depth discontinuity.
public enum RaymarchWarp {

    /// Result of walking one view ray.
    public struct Hit: Equatable, Sendable {
        /// Texture coordinate of the visible surface point.
        public var uv: SIMD2<Float>
        /// Normalised depth of the hit, 1 at the near plane.
        public var sample: Float
        /// False when the ray left the image before meeting a surface.
        public var found: Bool

        public init(uv: SIMD2<Float>, sample: Float, found: Bool) {
            self.uv = uv
            self.sample = sample
            self.found = found
        }
    }

    /// Texture coordinate of the surface point at a normalised depth sample.
    public static func rayPoint(
        screenUV: SIMD2<Float>,
        headOffset: SIMD2<Float>,
        scale: Float,
        sample: Float,
        near: Float,
        far: Float
    ) -> SIMD2<Float> {
        let z = max(ParallaxWarp.distance(depthSample: sample, near: near, far: far), 0.001)
        return screenUV - (headOffset * scale) / z
    }

    /// First surface along the view ray for one screen pixel.
    ///
    /// `depth` returns the normalised depth at a texture coordinate, or nil when the
    /// coordinate is outside the image. Walking from the near plane to the far plane
    /// makes the first positive test the closest visible surface.
    public static func hit(
        screenUV: SIMD2<Float>,
        headOffset: SIMD2<Float>,
        scale: Float,
        near: Float,
        far: Float,
        steps: Int = 32,
        refinements: Int = 6,
        depth: (SIMD2<Float>) -> Float?
    ) -> Hit {
        let stepCount = max(steps, 1)
        var previous: Float = 1

        for index in 1...stepCount {
            let sample = 1 - Float(index) / Float(stepCount)
            let uv = rayPoint(
                screenUV: screenUV,
                headOffset: headOffset,
                scale: scale,
                sample: sample,
                near: near,
                far: far
            )

            guard let value = depth(uv) else {
                previous = sample
                continue
            }

            if value >= sample {
                var inside = sample
                var outside = previous
                for _ in 0..<max(refinements, 0) {
                    let mid = (inside + outside) * 0.5
                    let midUV = rayPoint(
                        screenUV: screenUV,
                        headOffset: headOffset,
                        scale: scale,
                        sample: mid,
                        near: near,
                        far: far
                    )
                    guard let midValue = depth(midUV) else {
                        outside = mid
                        continue
                    }
                    if midValue >= mid {
                        inside = mid
                    } else {
                        outside = mid
                    }
                }
                let hitUV = rayPoint(
                    screenUV: screenUV,
                    headOffset: headOffset,
                    scale: scale,
                    sample: inside,
                    near: near,
                    far: far
                )
                return Hit(uv: hitUV, sample: inside, found: true)
            }

            previous = sample
        }

        // Nothing was met: keep the screen pixel itself. Following the ray to its far
        // end can land outside the picture, and there is no surface there to show.
        return Hit(uv: screenUV, sample: 0, found: false)
    }
}
