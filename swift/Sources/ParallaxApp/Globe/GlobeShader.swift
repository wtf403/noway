#if os(iOS)
enum GlobeShader {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float3 eye;
        float2 resolution;
        float tanHalfFov;
        float theme;
        float3 background;
        float3 ocean;
        float time;
        float motion;
    };

    struct VertexOut { float4 position [[position]]; float2 uv; };

    vertex VertexOut globeVertex(uint id [[vertex_id]]) {
        float2 uv = float2((id << 1) & 2, id & 2);
        VertexOut out;
        out.position = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1);
        out.uv = uv;
        return out;
    }

    float3 linearRGB(float3 c) {
        return select(pow((c + 0.055) / 1.055, float3(2.4)), c / 12.92, c <= 0.04045);
    }

    // Integer hashing keeps each star's position stable on different GPUs.
    uint starHash(uint n) {
        n ^= n >> 16u; n *= 0x7feb352du; n ^= n >> 15u;
        n *= 0x846ca68bu; return n ^ (n >> 16u);
    }

    float unitHash(uint n) { return float(starHash(n) >> 8u) * (1.0 / 16777216.0); }

    float3 nightSky(float2 p, float aspect, float height, float time, float motion) {
        float2 uv = float2(p.x * aspect, p.y);
        float3 base = float3(0.006, 0.010, 0.022) * smoothstep(0.2, 1.2, length(uv));
        float2 g = uv * 9.0;
        int2 cell = int2(floor(g));
        uint key = as_type<uint>(cell.x) * 0x85ebca6bu ^ as_type<uint>(cell.y) * 0xc2b2ae35u;
        float seed = unitHash(key);
        if (seed < 0.55) { return base; }
        // Every disc/halo ends strictly inside its own cell. A cell edge can
        // only return the smooth background; no derivative or neighbouring
        // star can brighten a whole row or column.
        float2 center = 0.105 + 0.79 * float2(unitHash(key + 1u), unitHash(key + 2u));
        float d = distance(fract(g), center);
        if (d >= 0.1) { return base; }
        float weight = unitHash(key + 3u);
        float radius = mix(0.008, 0.028, weight * weight);
        float aa = clamp(9.0 / max(height, 1.0), 0.0004, 0.02);
        float core = 1.0 - smoothstep(radius - aa, radius + aa, d);
        float glow = seed > 0.94 ? 0.12 * (1.0 - smoothstep(radius, 0.09, d)) : 0.0;
        float phase = unitHash(key + 4u) * (2.0 * M_PI_F);
        float twinkle = motion > 0.5 ? 0.55 + 0.45 * sin(time * (0.6 + seed) + phase) : 0.8;
        return base + float3(0.93, 0.96, 1.0) * (core + glow) * twinkle * (0.35 + 0.65 * weight);
    }

    fragment float4 globeFragment(VertexOut in [[stage_in]],
                                  constant Uniforms &u [[buffer(0)]],
                                  texture2d<float> earth [[texture(0)]]) {
        constexpr sampler sample(filter::linear, s_address::repeat, t_address::clamp_to_edge);
        float aspect = u.resolution.x / max(u.resolution.y, 1.0);
        float2 p = float2(in.uv.x * 2.0 - 1.0, 1.0 - in.uv.y * 2.0);
        float3 forward = normalize(-u.eye);
        float3 right = normalize(cross(forward, float3(0, 1, 0)));
        float3 up = cross(right, forward);
        float3 dir = normalize(forward
            + p.x * aspect * u.tanHalfFov * right
            + p.y * u.tanHalfFov * up);

        float b = dot(u.eye, dir);
        float c = dot(u.eye, u.eye) - 1.0;
        float disc = b * b - c;
        float closest = sqrt(max(0.0, dot(u.eye, u.eye) - b * b));
        float edge = max(fwidth(closest) * 1.5, 0.0005);
        float coverage = 1.0 - smoothstep(1.0 - edge, 1.0, closest);

        float3 sky = u.background;
        if (u.theme > 0.5) {
            sky = nightSky(p, aspect, u.resolution.y, u.time, u.motion);
            // A thin atmospheric halo just outside the limb, so the planet
            // still reads against the black sky.
            float halo = exp(-max(closest - 1.0, 0.0) * 10.0);
            sky += float3(0.15, 0.35, 0.7) * halo * 0.12;
        }

        float3 color = linearRGB(u.ocean);
        if (disc > 0.0) {
            float t = -b - sqrt(disc);
            if (t > 0.0) {
                float3 hit = u.eye + t * dir;
                float lon = atan2(hit.x, hit.z);
                float lat = asin(clamp(hit.y, -1.0, 1.0));
                // The bundled atlases are equirectangular: +180/-180 is
                // the only wrap. The north and south poles are not neighbours.
                float2 uv = float2((lon + M_PI_F) / (2.0 * M_PI_F),
                                   0.5 - lat / M_PI_F);
                color = earth.sample(sample, uv).rgb;
                // Limb darkening: the surface facing the viewer stays bright,
                // the edge turns away and darkens, which reads as a sphere.
                float facing = saturate(dot(normalize(hit), -normalize(dir)));
                float shade = 0.72 + 0.28 * pow(facing, 0.6);
                color *= shade;
            }
        }
        // The sRGB texture sampler already linearized the atlas. Sky and
        // fallback water are authored in display sRGB, so convert them once.
        float3 background = linearRGB(sky);
        return float4(mix(background, color, coverage), 1.0);
    }
    """
}
#endif
