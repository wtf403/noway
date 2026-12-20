/// Lossless source colour on a depth surface. ML appears only in the hidden plate.
enum FirstFrameShader {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Raster { float4 position [[position]]; float2 uv; float valid [[flat]]; float3 sourceCoord; };
    vertex Raster flatVertex(uint id [[vertex_id]]) {
        float2 p = id == 0 ? float2(-1,-1) : (id == 1 ? float2(3,-1) : float2(-1,3));
        return {float4(p,0.999,1),float2(p.x*0.5+0.5,0.5-p.y*0.5),1,float3(0,0,1)};
    }
    fragment float4 flatFragment(Raster in [[stage_in]], constant float4 &eye [[buffer(0)]],
        constant float4 &g [[buffer(1)]], constant uint &original [[buffer(2)]],
        texture2d<float> color [[texture(0)]], texture2d<float> plate [[texture(1)]]) {
        constexpr sampler s(coord::normalized,address::clamp_to_edge,filter::linear);
        if (original != 0) return color.sample(s,in.uv);
        float2 screen = (in.uv-0.5)*g.xy*float2(1,-1);
        float2 world = screen + (screen-eye.xy)*g.w/eye.z;
        float2 extent = g.xy*(eye.w+g.w)/eye.w;
        float2 uv = world/extent*float2(1,-1)+0.5;
        // Plate contains 15% generated overscan on every edge.
        float2 sourceSize = float2(color.get_width(),color.get_height());
        float2 plateSize = float2(plate.get_width(),plate.get_height());
        uv = (uv*sourceSize + (plateSize-sourceSize)*0.5)/plateSize;
        return plate.sample(s,uv);
    }
    vertex Raster meshVertex(uint id [[vertex_id]], uint instance [[instance_id]],
        constant float4 &eye [[buffer(0)]], constant float4 &g [[buffer(1)]],
        texture2d<float> depth [[texture(0)]]) {
        uint2 size = uint2(depth.get_width(),depth.get_height());
        uint2 cell = uint2(instance % (size.x-1),instance/(size.x-1));
        const uint2 offsets[6] = {uint2(0,0),uint2(1,0),uint2(0,1),uint2(1,0),uint2(1,1),uint2(0,1)};
        uint2 pixel = cell+offsets[id];
        float2 uv = float2(pixel)/float2(size-1);
        float d = mix(g.w,g.z,depth.read(pixel).r);
        float2 world = (uv-0.5)*float2(1,-1)*g.xy*(eye.w+d)/eye.w;
        float2 screen = (eye.z*world+d*eye.xy)/(eye.z+d);
        float2 ndc = screen/g.xy*2;
        float low = 1e6, high = 0;
        for (uint i=0;i<3;i++) {
            float z = mix(g.w,g.z,depth.read(cell+offsets[(id/3)*3+i]).r);
            low = min(low,z); high = max(high,z);
        }
        // Reject bridges across depth edges rather than stretching source colours.
        float valid = high-low < 0.025 ? 1 : 0;
        float w = eye.z+d;
        return {float4(ndc*w,d/(g.w+0.001)*w,w),uv,valid,float3(uv*(eye.w+d),eye.w+d)};
    }
    fragment float4 meshFragment(Raster in [[stage_in]],texture2d<float> color [[texture(0)]]) {
        if (in.valid < 0.5) discard_fragment();
        constexpr sampler s(coord::normalized,address::clamp_to_edge,filter::linear);
        return color.sample(s,in.sourceCoord.xy/in.sourceCoord.z);
    }
    """
}
