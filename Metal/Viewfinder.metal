#include <metal_stdlib>
using namespace metal;

struct Vertex {
    float4 position [[position]];
    float2 uv;
};

vertex Vertex viewVertex(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    return {float4(uv.x * 2 - 1, 1 - uv.y * 2, 0, 1), uv};
}

// Both inputs are normalized 8-bit planes from the full-range 420f feed.
constexpr sampler linearPlane(coord::normalized, address::clamp_to_edge, filter::linear);

inline float3 videoRGB(float y, float2 cbcr, uint sd) {
    float2 c = cbcr - 128.0f / 255.0f;
    float3 d = sd ? float3(1.402f*c.y, -0.344136f*c.x - 0.714136f*c.y, 1.772f*c.x)
                  : float3(1.5748f*c.y, -0.187324f*c.x - 0.468124f*c.y, 1.8556f*c.x);
    return saturate(y + d);
}

fragment half4 viewPixel(Vertex v [[stage_in]], texture2d<half> y [[texture(0)]],
                         texture2d<half> uv [[texture(1)]], constant uint4& p [[buffer(0)]],
                         constant float4& viewport [[buffer(1)]], device const uchar* mask [[buffer(2)]]) {
    float2 t = viewport.xy + (v.uv - 0.5f) * viewport.zw;
    if (p.x == 1) t = float2(t.y, 1 - t.x);
    if (p.x == 2) t = 1 - t;
    if (p.x == 3) t = float2(1 - t.y, t.x);
    float l = y.sample(linearPlane, t).r;
    float2 c = float2(uv.sample(linearPlane, t).rg);
    // A measurement feed may be full- or video-range 10-bit, MSB aligned.
    if ((p.w & 6u)!=0u) {
        bool limited=(p.w & 4u)!=0u;
        l=(l*(65535.0f/64.0f)-(limited ? 64.0f : 0.0f))/(limited ? 876.0f : 1023.0f);
        c=(c*(65535.0f/64.0f)-512.0f)/(limited ? 896.0f : 1023.0f)+128.0f/255.0f;
    }
    float3 rgb = videoRGB(l,c,p.w & 1u);
    uint2 cell=min(uint2(saturate(t)*float2(504,378)),uint2(503,377));
    uchar level=p.y ? mask[cell.y*504u+cell.x] : uchar(0);
    if (level!=0) {
        float stripe = fract((v.position.x + v.position.y) / 24.0f);
        rgb = mix(rgb, stripe < 0.5f ? float3(0.02f) : (level==2 ? float3(1) : float3(1,0.65f,0)), 0.85f);
    }
    if (p.z != 0) {
        // One drawable pixel per tap, even when the 12 MP feed is downsampled
        // or rotated. A unit vertical/horizontal step has magnitude one.
        float2 pitch = max(fwidth(t), 1.0f / float2(y.get_width(), y.get_height()));
        float2 dx = float2(pitch.x, 0), dy = float2(0, pitch.y);
        float tl = y.sample(linearPlane, t-dx-dy).r, tr = y.sample(linearPlane, t+dx-dy).r;
        float bl = y.sample(linearPlane, t-dx+dy).r, br = y.sample(linearPlane, t+dx+dy).r;
        float left = y.sample(linearPlane, t-dx).r, right = y.sample(linearPlane, t+dx).r;
        float top = y.sample(linearPlane, t-dy).r, bottom = y.sample(linearPlane, t+dy).r;
        float2 sobel = 0.25f * float2(tr + 2*right + br - tl - 2*left - bl,
                                    bl + 2*bottom + br - tl - 2*top - tr);
        float edge = smoothstep(0.045f, 0.105f, length(sobel));
        rgb = mix(rgb, float3(1.0f, 0.16f, 0.14f), edge);
    }
    return half4(half3(rgb), 1);
}

kernel void liveHistogram(texture2d<half, access::read> y [[texture(0)]],
                          texture2d<half, access::read> uv [[texture(1)]],
                          device atomic_uint* bins [[buffer(0)]], constant uint4& p [[buffer(1)]],
                          constant uint4& rect [[buffer(2)]], uint2 id [[thread_position_in_grid]]) {
    uint2 at = rect.xy + id * 8 + 4;
    float l = y.read(at).r;
    float3 rgb = videoRGB(l, float2(uv.read(at / 2).rg), p.w);
    uint4 values = uint4(round(float4(rgb, l) * 255.0f));
    for (uint i = 0; i < 4; ++i)
        atomic_fetch_add_explicit(bins + i * 256 + values[i], 1u, memory_order_relaxed);
}
