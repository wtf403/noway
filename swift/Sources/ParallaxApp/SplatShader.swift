#if os(iOS)
enum SplatShader {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;
    struct Splat { packed_float3 position; packed_float3 scale; uchar4 rgba; uchar4 rotation; };
    struct Camera { float4 lens; float4 eye; };
    struct Vertex { float4 position [[position]]; float2 uv; float4 color; };
    float3 linearRGB(float3 c) {
        return select(pow((c+0.055)/1.055, float3(2.4)), c/12.92, c <= 0.04045);
    }
    vertex Vertex splatVertex(uint v [[vertex_id]], uint i [[instance_id]],
                             device const Splat *splats [[buffer(0)]],
                             constant Camera &camera [[buffer(1)]]) {
        const float2 corners[6] = {float2(-1,-1),float2(1,-1),float2(-1,1),
                                  float2(-1,1),float2(1,-1),float2(1,1)};
        Splat s = splats[i];
        float3 p = float3(s.position) - camera.eye.xyz;
        Vertex out;
        out.uv = corners[v]*3.0;
        out.color = float4(linearRGB(float3(s.rgba.xyz)/255.0), float(s.rgba.w)/255.0);
        if (p.z <= 0.01) { out.position=float4(2,2,2,1); return out; }
        // The packed quaternion is w,x,y,z. Its axes define the full 3D covariance.
        float4 q = normalize((float4(s.rotation)-128.0)/128.0);
        float w=q.x, x=q.y, y=q.z, z=q.w;
        float3x3 R = float3x3(
            float3(1-2*(y*y+z*z),2*(x*y+w*z),2*(x*z-w*y)),
            float3(2*(x*y-w*z),1-2*(x*x+z*z),2*(y*z+w*x)),
            float3(2*(x*z+w*y),2*(y*z-w*x),1-2*(x*x+y*y)));
        float3 scale = float3(s.scale);
        float3x3 A = float3x3(R[0]*scale.x,R[1]*scale.y,R[2]*scale.z);
        float3x3 C = A*transpose(A);
        float fx=camera.lens.x, fy=camera.lens.y;
        float3 jx=float3(fx/p.z,0,-fx*p.x/(p.z*p.z));
        float3 jy=float3(0,fy/p.z,-fy*p.y/(p.z*p.z));
        float a=dot(jx,C*jx)+0.3, b=dot(jx,C*jy), d=dot(jy,C*jy)+0.3;
        float delta=sqrt(max(0.0,(a-d)*(a-d)*0.25+b*b));
        float l1=max(0.3,(a+d)*0.5+delta), l2=max(0.3,(a+d)*0.5-delta);
        float2 axis = abs(b)>0.00001 ? normalize(float2(b,l1-a)) : (a>=d ? float2(1,0):float2(0,1));
        float2 offset = out.uv.x*sqrt(l1)*axis + out.uv.y*sqrt(l2)*float2(-axis.y,axis.x);
        float2 pixel = float2(fx*p.x/p.z,fy*p.y/p.z)+offset;
        out.position=float4(2*pixel.x/camera.lens.z,-2*pixel.y/camera.lens.w,0,1);
        return out;
    }
    fragment float4 splatFragment(Vertex in [[stage_in]]) {
        float power=dot(in.uv,in.uv);
        if (power>9.0) discard_fragment();
        float alpha=min(0.99,in.color.a*exp(-0.5*power));
        if (alpha<1.0/255.0) discard_fragment();
        return float4(in.color.rgb*alpha,alpha);
    }
    struct BlendVertex { float4 position [[position]]; float2 uv; };
    vertex BlendVertex blendVertex(uint id [[vertex_id]]) {
        float2 uv = float2((id << 1) & 2, id & 2);
        BlendVertex out;
        out.position = float4(uv * float2(2,-2) + float2(-1,1), 0, 1);
        out.uv = uv;
        return out;
    }
    fragment float4 blendFragment(BlendVertex in [[stage_in]],
        texture2d<float> current [[texture(0)]], texture2d<float> next [[texture(1)]],
        constant float &fraction [[buffer(0)]]) {
        constexpr sampler sampleFilter(filter::linear, address::clamp_to_edge);
        return mix(current.sample(sampleFilter, in.uv), next.sample(sampleFilter, in.uv), fraction);
    }
    """
}
#endif
