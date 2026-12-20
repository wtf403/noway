import Foundation

/// Metal Shading Language source for the window warp.
///
/// The shader is compiled at runtime rather than bundled as a `.metal` file. The
/// reason is practical: a bundled library is compiled by the build system, which
/// needs the Metal toolchain component installed, and it makes the shader impossible
/// to build on a machine that has Xcode but not that component. Compiling from source
/// keeps one copy of the shader, needs no build-system support, and costs a few
/// milliseconds once at startup. Moving it back to a bundled library is a small change
/// once the toolchain is guaranteed present.
enum WarpShader {
    static let source = #"""
    #include <metal_stdlib>
    using namespace metal;

    // Uniforms shared with Swift. Every field is a float4 or float4x4 so the Swift
    // and Metal structs have identical layout without manual padding.
    struct WarpUniforms {
        // Off-axis projection for the current eye position, in the screen frame.
        float4x4 projection;
        // Head position in the screen frame, metres. w unused.
        float4 head;
        // xy = screen half width and half height in metres, z = near plane, w = far plane.
        float4 screen;
        // x = content plane distance in metres, y = parallax scale, z = parallax clamp,
        // w = 1 when a depth texture is bound, 0 otherwise.
        float4 params;
        // x = debug mode (0 off, 2 depth, 3 full screen), yzw unused.
        float4 debug;
        // x = raymarch steps, y = bisection refinements, z = 1 for layered
        // foreground/background composite, w unused.
        float4 ray;
        float4 relief; // near/far behind screen, reference eye distance, enabled
        // xy = texture-coordinate scale that centre-crops the source to the view's
        // aspect, zw = the offset that keeps the crop centred.
        float4 crop;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    // Unit quad corners in {-1, 1} for a four-vertex triangle strip.
    static inline float2 quadCorner(uint vertexID) {
        return float2(float((vertexID << 1) & 2), float(vertexID & 2)) - 1.0;
    }

    // Projected-plane path.
    //
    // The content is a rectangle placed `planeDistance` behind the screen and grown so
    // that it exactly covers the screen rectangle when the viewer is centred. Drawing
    // it with the off-axis projection makes the screen a window onto that plane: the
    // visible portion is whatever the frustum admits, so moving the head reveals a
    // different part of the image with correct perspective.
    vertex VertexOut planeVertex(uint vertexID [[vertex_id]],
                                 constant WarpUniforms &u [[buffer(0)]]) {
        float2 corner = quadCorner(vertexID);
        float eyeDistance = max(u.head.z, 0.001);
        float planeDistance = max(u.params.x, 0.001);
        // Grow the plane so its intersection with the screen rectangle is the image.
        float grow = (eyeDistance + planeDistance) / eyeDistance;
        float3 point = float3(corner * u.screen.xy * grow, -planeDistance);

        VertexOut out;
        out.position = u.projection * float4(point - u.head.xyz, 1.0);
        // Decoder textures use a top-left origin; flip v so screen top samples
        // the first decoded row rather than the last one.
        out.uv = float2(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5);
        return out;
    }

    // Fragment-warp path: the quad is the screen itself, so it always fills the display
    // and the displacement happens in the texture lookup. This is the cheap reference
    // implementation, kept for comparison against the projected-plane path.
    vertex VertexOut warpVertex(uint vertexID [[vertex_id]]) {
        float2 corner = quadCorner(vertexID);
        VertexOut out;
        out.position = float4(corner, 0.0, 1.0);
        out.uv = float2(corner.x * 0.5 + 0.5, 0.5 - corner.y * 0.5);
        return out;
    }

    // Displacement applied to the sampled coordinate.
    //
    // Undisplaced at zero head offset, growing as the viewer moves off centre and as
    // the content sits closer. The magnitude is clamped so the warp cannot pull texture
    // from beyond the image and tear the edges.
    static inline float2 warpOffset(constant WarpUniforms &u, float depthSample) {
        float z = u.params.x;
        if (u.params.w > 0.5) {
            z = mix(u.screen.w, u.screen.z, depthSample);
        }
        z = max(z, 0.001);
        float2 offset = (u.head.xy / z) * u.params.y;
        float limit = max(u.params.z, 0.0);
        return clamp(offset, float2(-limit), float2(limit));
    }

    // Texture coordinate of the surface point at a normalised depth sample.
    //
    // A sample of 1 is the near plane and 0 the far plane, matching the authored
    // depth track. Points along one view ray share this line: a nearer surface is
    // displaced further than a far one, so walking the sample from 1 to 0 walks the
    // ray away from the viewer.
    static inline float2 rayPointUV(constant WarpUniforms &u, float2 screenUV, float sample) {
        if (u.relief.w > 0.5) {
            float d = mix(u.relief.y, u.relief.x, sample);
            float eyeZ = max(u.head.z, 0.2);
            float reference = max(u.relief.z, 0.2);
            float2 panel = max(2.0 * u.screen.xy, float2(0.001));
            float2 point = (screenUV - 0.5) * panel * float2(1, -1);
            float2 surface = point * (1.0 + d / eyeZ)
                           - u.head.xy * u.params.y * d / eyeZ;
            float2 uv = 0.5 + surface / (panel * (1.0 + d / reference)) * float2(1, -1);
            return screenUV + clamp(uv - screenUV, -u.params.z, u.params.z);
        }
        float z = max(mix(u.screen.w, u.screen.z, sample), 0.001);
        return screenUV - (u.head.xy * u.params.y) / z;
    }

    // Centre crop: a view whose aspect differs from the source's would otherwise
    // stretch the image. Scaling the sampled coordinate about the centre keeps the
    // pixel aspect correct and lets the view's edges cut off the overflow.
    static inline float2 cropUV(constant WarpUniforms &u, float2 uv) {
        return (uv - 0.5) * u.crop.xy + 0.5 + u.crop.zw;
    }

    static inline float4 shade(VertexOut in,
                               texture2d<float> colour,
                               texture2d<float> depth,
                               constant WarpUniforms &u,
                               sampler s,
                               float2 uv) {
        // Depth view: show the depth track as greyscale, near is white.
        if (u.debug.x > 1.5 && u.debug.x < 2.5 && u.params.w > 0.5) {
            float d = depth.sample(s, cropUV(u, in.uv)).r;
            return float4(d, d, d, 1.0);
        }
        return colour.sample(s, uv);
    }

    // Walk one eye ray through a depth surface and return the source texel that
    // owns the first visible point. If the ray leaves the image, the original
    // screen coordinate remains visible rather than a clamped border texel.
    static inline float2 marchUV(texture2d<float> depth,
                                 float2 screenUV,
                                 constant WarpUniforms &u,
                                 sampler s) {
        int steps = clamp(int(u.ray.x), 4, 128);
        int refinements = clamp(int(u.ray.y), 0, 12);
        float previous = 1.0;
        float2 hit = screenUV;

        for (int i = 1; i <= 128; i++) {
            if (i > steps) break;
            float sample = 1.0 - float(i) / float(steps);
            float2 uv = rayPointUV(u, screenUV, sample);
            if (any(uv < 0.0) || any(uv > 1.0)) {
                previous = sample;
                continue;
            }

            float d = depth.sample(s, uv).r;
            if (d >= sample) {
                float inside = sample;
                float outside = previous;
                for (int r = 0; r < 12; r++) {
                    if (r >= refinements) break;
                    float mid = (inside + outside) * 0.5;
                    float2 midUV = rayPointUV(u, screenUV, mid);
                    if (any(midUV < 0.0) || any(midUV > 1.0)) {
                        outside = mid;
                        continue;
                    }
                    float md = depth.sample(s, midUV).r;
                    if (md >= mid) {
                        inside = mid;
                    } else {
                        outside = mid;
                    }
                }
                return rayPointUV(u, screenUV, inside);
            }
            previous = sample;
        }
        return hit;
    }

    static inline float3 marchForeground(texture2d<float> depth, texture2d<float> alpha,
                                 float2 screenUV,
                                 constant WarpUniforms &u,
                                 sampler s) {
        int steps = clamp(int(u.ray.x), 4, 128);
        int refinements = clamp(int(u.ray.y), 0, 12);
        float previous = 1.0;
        float2 hit = screenUV;

        for (int i = 1; i <= 128; i++) {
            if (i > steps) break;
            float sample = 1.0 - float(i) / float(steps);
            float2 uv = rayPointUV(u, screenUV, sample);
            if (any(uv < 0.0) || any(uv > 1.0)) {
                previous = sample;
                continue;
            }

            float d = depth.sample(s, uv).r;
            if (d >= sample && alpha.sample(s, uv).r > 0.01) {
                float inside = sample;
                float outside = previous;
                for (int r = 0; r < 12; r++) {
                    if (r >= refinements) break;
                    float mid = (inside + outside) * 0.5;
                    float2 midUV = rayPointUV(u, screenUV, mid);
                    if (any(midUV < 0.0) || any(midUV > 1.0)) {
                        outside = mid;
                        continue;
                    }
                    float md = depth.sample(s, midUV).r;
                    if (md >= mid && alpha.sample(s, midUV).r > 0.01) {
                        inside = mid;
                    } else {
                        outside = mid;
                    }
                }
                return float3(rayPointUV(u, screenUV, inside), 1);
            }
            previous = sample;
        }
        return float3(hit, 0);
    }

    fragment float4 planeFragment(VertexOut in [[stage_in]],
                                  texture2d<float> colour [[texture(0)]],
                                  texture2d<float> depth [[texture(1)]],
                                  constant WarpUniforms &u [[buffer(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 uv = in.uv;
        if (u.params.w > 0.5) {
            uv += warpOffset(u, depth.sample(s, in.uv).r);
        }
        return shade(in, colour, depth, u, s, cropUV(u, uv));
    }

    fragment float4 warpFragment(VertexOut in [[stage_in]],
                                 texture2d<float> colour [[texture(0)]],
                                 texture2d<float> depth [[texture(1)]],
                                 constant WarpUniforms &u [[buffer(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float d = u.params.w > 0.5 ? depth.sample(s, in.uv).r : 1.0;
        float2 uv = in.uv + warpOffset(u, d);
        return shade(in, colour, depth, u, s, cropUV(u, uv));
    }

    // Heightfield raymarch.
    //
    // The depth track is treated as a displaced surface rather than as a per-pixel
    // lookup offset. Each pixel walks its view ray from the near plane to the far
    // plane, takes the first position where the depth map is in front of the ray, and
    // bisects that bracket. Near geometry therefore occludes far geometry instead of
    // being stretched across it, which is the artefact the offset warp produces at a
    // depth discontinuity. The source image is still sampled directly: this path only
    // decides which texel is visible, it never resynthesises colour.
    fragment float4 raymarchFragment(VertexOut in [[stage_in]],
                                     texture2d<float> colour [[texture(0)]],
                                     texture2d<float> depth [[texture(1)]],
                                     constant WarpUniforms &u [[buffer(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);

        // Without a depth track the ray degenerates to the content plane.
        if (u.params.w < 0.5) {
            return shade(in, colour, depth, u, s, cropUV(u, in.uv));
        }

        if (u.debug.x > 1.5 && u.debug.x < 2.5) {
            float d = depth.sample(s, cropUV(u, in.uv)).r;
            return float4(d, d, d, 1.0);
        }

        return shade(in, colour, depth, u, s, cropUV(u, marchUV(depth, in.uv, u, s)));
    }

    // Layered depth video. The recovered background and the source foreground
    // each receive their own depth-correct ray hit. A temporal matte blends the
    // untouched source over the background, exposing recovered pixels that the
    // source frame never contained.
    fragment float4 layeredRaymarchFragment(
        VertexOut in [[stage_in]],
        texture2d<float> foregroundColour [[texture(0)]],
        texture2d<float> foregroundDepth [[texture(1)]],
        texture2d<float> backgroundColour [[texture(2)]],
        texture2d<float> backgroundDepth [[texture(3)]],
        texture2d<float> foregroundAlpha [[texture(4)]],
        constant WarpUniforms &u [[buffer(0)]]
    ) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        if (u.params.w < 0.5 || u.ray.z < 0.5) {
            return shade(in, foregroundColour, foregroundDepth, u, s, cropUV(u, in.uv));
        }
        if (u.debug.x > 1.5 && u.debug.x < 2.5) {
            float d = foregroundDepth.sample(s, cropUV(u, in.uv)).r;
            return float4(d, d, d, 1.0);
        }

        float3 fgHit = marchForeground(foregroundDepth, foregroundAlpha, in.uv, u, s);
        float2 fgUV = fgHit.xy;
        float2 bgUV = marchUV(backgroundDepth, in.uv, u, s);
        float4 fg = foregroundColour.sample(s, cropUV(u, fgUV));
        float4 bg = backgroundColour.sample(s, cropUV(u, bgUV));
        float alpha = fgHit.z * clamp(foregroundAlpha.sample(s, cropUV(u, fgUV)).r, 0.0, 1.0);
        return mix(bg, fg, alpha);
    }
    """#
}
