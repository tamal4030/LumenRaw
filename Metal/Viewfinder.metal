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
                         texture2d<half> uv [[texture(1)]], constant uint4& p [[buffer(0)]]) {
    float2 t = v.uv;
    if (p.x == 1) t = float2(t.y, 1 - t.x);
    if (p.x == 2) t = 1 - t;
    if (p.x == 3) t = float2(1 - t.y, t.x);
    float l = y.sample(linearPlane, t).r;
    float3 rgb = videoRGB(l, float2(uv.sample(linearPlane, t).rg), p.w);
    if (p.z) {
        float2 step = 1.0f / float2(y.get_width(), y.get_height());
        float2 dx = float2(step.x, 0), dy = float2(0, step.y);
        float lap = 4*l - y.sample(linearPlane, t - dx).r - y.sample(linearPlane, t + dx).r
                        - y.sample(linearPlane, t - dy).r - y.sample(linearPlane, t + dy).r;
        float detail = smoothstep(0.10f, 0.32f, abs(lap));
        rgb = mix(rgb, float3(1, 0.12f, 0.08f), 0.94f * detail);
    }
    if (p.y && l > 0.98f) {
        float stripe = fract((v.position.x + v.position.y) / 24.0f);
        rgb = mix(rgb, float3(stripe < 0.5f ? 0.02f : 1.0f), 0.85f);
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
