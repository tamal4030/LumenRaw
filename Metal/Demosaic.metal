#include <metal_stdlib>
using namespace metal;

struct Calibration {
    float4 black;
    float4 reciprocalRange; // 1 / (DNG white - site black)
    float4 gains; // RGB neutral multipliers, UInt16 to DNG scale
    float3x3 transform;
    uint4 geometry; // crop origin, red parity, Natural look
    float4 limits; // measured pre-WB saturation knee and clip
};

static_assert(sizeof(Calibration)==128, "Calibration stride");
static_assert(__builtin_offsetof(Calibration, geometry)==96, "Calibration geometry");

using Mosaic = texture2d<ushort, access::read>;
using Green = texture2d<float, access::read>;

inline uint site(int2 p) { return uint((p.x & 1) | ((p.y & 1) << 1)); }

// Mirror with no repeated edge to preserve the CFA phase.
inline int2 reflectPixel(Mosaic raw, int2 p) {
    int2 last = int2(raw.get_width(), raw.get_height()) - 1;
    return last - int2(abs(last - int2(abs(p))));
}

inline float sensorCode(Mosaic raw, int2 p, constant Calibration& c) {
    float black = c.black[site(p)];
    float code = float(raw.read(uint2(reflectPixel(raw, p))).r) * c.gains.w;
    return max(0.0f, (code - black) * c.reciprocalRange[site(p)]);
}

inline float sampleRaw(Mosaic raw, int2 p, constant Calibration& c) {
    uint channel = site(p) ^ c.geometry.z;
    float gain = channel == 0 ? c.gains.x : (channel == 3 ? c.gains.z : c.gains.y);
    return sensorCode(raw,p,c) * gain;
}

// A clipped neighbour across an edge must not bleach the dark side. Require
// support on both sides along a CFA axis, even when the centre is a weak channel.
// Use measured codes, never WB-amplified values or interpolation overshoot.
inline float supported(Mosaic raw, int2 p, int2 d, constant Calibration& c) {
    return min(sensorCode(raw,p-d,c), sensorCode(raw,p+d,c));
}

inline float saturationMask(Mosaic raw, int2 p, constant Calibration& c) {
    constexpr int2 X(1, 0), Y(0, 1);
    float own = sensorCode(raw,p,c);
    float adjacent = max(supported(raw,p,X,c), supported(raw,p,Y,c));
    float diagonal = max(supported(raw,p,X+Y,c), supported(raw,p,X-Y,c));
    float evidence = max(own, max(adjacent, diagonal));
    return smoothstep(c.limits.x, c.limits.y, evidence);
}

// Desaturate in linear P3. The neutral has exactly the original luminance,
// independent of the sensor mask, WB multipliers and chosen output look.
constant float3 rawP3Y = float3(0.2289746f, 0.6917385f, 0.0792869f);
inline float3 recoverChroma(float3 linear, float mask) {
    return mix(linear, float3(dot(linear, rawP3Y)), mask);
}

inline float3 shoulder(float3 linear, bool natural, float toe) {
    float y = dot(linear, rawP3Y);
    float light = max(0.0f, y);
    float gain = 1.0f + 0.42f * (1.0f - smoothstep(0.22f, 0.80f, light)) * light / (light + toe);
    float lifted = light * gain;
    // Unit slope at the join. A rational tail keeps meaningful separation
    // even several stops above diffuse white.
    float mapped = natural
        ? (lifted > 0.65f ? 1.0f - 0.1225f / (lifted - 0.30f) : lifted)
        : min(1.0f, light);
    float peak = max(linear.r, max(linear.g, linear.b));
    float saturation = (peak - min(linear.r, min(linear.g, linear.b))) / max(peak, 1e-7f);
    float vibrance = natural ? 1.0f + 0.22f * saturate(1.0f - saturation) : 1.0f;
    float3 chroma = (linear - y) * (vibrance * mapped / max(light, 1e-7f));
    float top = max(chroma.r, max(chroma.g, chroma.b));
    float bottom = min(chroma.r, min(chroma.g, chroma.b));
    float scale = min(1.0f, min((1.0f-mapped)/max(top, 1e-7f), mapped/max(-bottom, 1e-7f)));
    return mapped + scale * chroma;
}

// Hamilton–Adams green with second differences and a continuous direction blend.
kernel void directionalGreen(Mosaic raw [[texture(0)]], texture2d<float, access::write> green [[texture(1)]],
                             constant Calibration& c [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
    constexpr int2 X(1, 0), Y(0, 1);
    int2 p = int2(at);
    float center = sampleRaw(raw, p, c);
    uint channel = site(p) ^ c.geometry.z;
    if (channel == 0 || channel == 3) {
        float2 left = float2(sampleRaw(raw,p-X,c), sampleRaw(raw,p-Y,c));
        float2 right = float2(sampleRaw(raw,p+X,c), sampleRaw(raw,p+Y,c));
        float2 d = 2*center - float2(sampleRaw(raw,p-2*X,c) + sampleRaw(raw,p+2*X,c),
                                    sampleRaw(raw,p-2*Y,c) + sampleRaw(raw,p+2*Y,c));
        float2 gradient = abs(left-right) + abs(d) + 0.0001f;
        float2 w = 1.0f / (gradient * gradient);
        float2 estimate = (left + right)*0.5f + d*0.25f;
        center = max(0.0f, dot(w, estimate)/(w.x+w.y));
    }
    green.write(float4(center), at);
}

inline float delta(Mosaic raw, Green g, int2 p, float center, constant Calibration& c) {
    float neighbor = g.read(uint2(reflectPixel(raw,p))).r;
    // Reject bright-side color differences at dark window frames. This also
    // protects dark pixels whose own saturation mask is correctly zero.
    float spill = smoothstep(0.25f, 0.65f, neighbor - center) * (1.0f - smoothstep(0.08f, 0.3f, center));
    return (sampleRaw(raw,p,c) - neighbor) * (1.0f - spill);
}

inline float interpolate(Mosaic raw, Green g, int2 p, int2 axis, float center, constant Calibration& c) {
    return 0.5f * (delta(raw,g,p-axis,center,c) + delta(raw,g,p+axis,center,c));
}

kernel void developBayer(Mosaic raw [[texture(0)]], Green g [[texture(1)]],
                         texture2d<float, access::write> target [[texture(2)]],
                         constant Calibration& c [[buffer(0)]], device float4* samples [[buffer(1)]],
                         uint2 at [[thread_position_in_grid]]) {
    constexpr int2 X(1, 0), Y(0, 1);
    int2 p = int2(at + c.geometry.xy);
    uint channel = site(p) ^ c.geometry.z;
    float center = g.read(uint2(p)).r;
    float3 rgb = float3(center);
    if (channel == 1 || channel == 2) {
        rgb.r += interpolate(raw,g,p,channel == 1 ? X : Y,center,c);
        rgb.b += interpolate(raw,g,p,channel == 1 ? Y : X,center,c);
    } else {
        float4 d = float4(delta(raw,g,p-X-Y,center,c), delta(raw,g,p+X+Y,center,c),
                          delta(raw,g,p+X-Y,center,c), delta(raw,g,p-X+Y,center,c));
        float2 w = 1.0f / (abs(d.xz - d.yw) + 0.0001f);
        float other = center + 0.5f * dot(d.xz + d.yw, w) / (w.x + w.y);
        float own = sampleRaw(raw,p,c);
        rgb.rb = channel == 0 ? float2(own, other) : float2(other, own);
    }
    float clipped = saturationMask(raw,p,c);
    float3 linear = recoverChroma(c.transform * rgb, clipped);
    if (at.x % 15 == 0 && at.y % 15 == 0) {
        uint stride = (target.get_width() + 14) / 15;
        samples[(at.y / 15) * stride + at.x / 15] = float4(linear, 1);
    }
    linear = shoulder(linear / c.limits.w, c.geometry.w != 0u, c.limits.z);
    // Display P3 uses the sRGB transfer curve. Encode once into RGBA16Unorm.
    float3 encoded = select(1.055f * pow(max(linear, 0.0f), float3(1.0f/2.4f)) - 0.055f,
                            12.92f * linear, linear <= 0.0031308f);
    target.write(float4(encoded, 1), at);
}

// Exercise the very same functions on-device, independent of scene content.
// A strongly tinted ramp makes both forced-white and WB-peak substitutions visible.
kernel void highlightRamp(device float4 *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    float x = 0.70f + float(i) * 0.00005f;
    float3 flat = x * float3(2.28f, 1.0f, 1.88f);
    float3 p = recoverChroma(flat, smoothstep(0.78353f, 0.83354f, x));
    float3 mapped = shoulder(p / 0.83354f, true, 0.001875f);
    out[i] = float4(dot(mapped, rawP3Y), dot(p, rawP3Y), dot(flat, rawP3Y), max(p.x, max(p.y, p.z)));
}
