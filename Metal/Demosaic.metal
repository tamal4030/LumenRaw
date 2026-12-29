#include <metal_stdlib>
using namespace metal;

struct Calibration {
    float4 black;
    float4 reciprocalRange; // 1 / (DNG white - site black)
    float4 gains; // RGB neutral multipliers, UInt16 to DNG scale
    float3x3 transform;
    uint4 geometry; // crop origin, red parity, reserved
};

using Mosaic = texture2d<ushort, access::read>;
using Green = texture2d<float, access::read>;

inline uint site(int2 p) { return uint((p.x & 1) | ((p.y & 1) << 1)); }

// Mirror with no repeated edge to preserve the CFA phase.
inline int2 reflectPixel(Mosaic raw, int2 p) {
    int2 last = int2(raw.get_width(), raw.get_height()) - 1;
    return last - int2(abs(last - int2(abs(p))));
}

inline float sampleRaw(Mosaic raw, int2 p, constant Calibration& c) {
    uint channel = site(p) ^ c.geometry.z;
    float gain = channel == 0 ? c.gains.x : (channel == 3 ? c.gains.z : 1.0f);
    float black = c.black[site(p)];
    float code = float(raw.read(uint2(reflectPixel(raw, p))).r) * c.gains.w;
    float normalized = max(0.0f, (code - black) * c.reciprocalRange[site(p)]);
    return normalized * gain;
}

// Hamilton–Adams green with second differences and a continuous direction blend.
kernel void directionalGreen(Mosaic raw [[texture(0)]], texture2d<float, access::write> green [[texture(1)]],
                             constant Calibration& c [[buffer(0)]], uint2 at [[thread_position_in_grid]]) {
    constexpr int2 X(1, 0), Y(0, 1);
    int2 p = int2(at);
    float center = sampleRaw(raw, p, c);
    if (site(p) == 0 || site(p) == 3) {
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

inline float delta(Mosaic raw, Green g, int2 p, constant Calibration& c) {
    return sampleRaw(raw,p,c) - g.read(uint2(reflectPixel(raw,p))).r;
}

inline float interpolate(Mosaic raw, Green g, int2 p, int2 axis, constant Calibration& c) {
    return 0.5f * (delta(raw,g,p-axis,c) + delta(raw,g,p+axis,c));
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
        rgb.r += interpolate(raw,g,p,channel == 1 ? X : Y,c);
        rgb.b += interpolate(raw,g,p,channel == 1 ? Y : X,c);
    } else {
        float4 d = float4(delta(raw,g,p-X-Y,c), delta(raw,g,p+X+Y,c),
                          delta(raw,g,p+X-Y,c), delta(raw,g,p-X+Y,c));
        float2 w = 1.0f / (abs(d.xz - d.yw) + 0.0001f);
        float other = center + 0.5f * dot(d.xz + d.yw, w) / (w.x + w.y);
        float own = sampleRaw(raw,p,c);
        rgb.rb = channel == 0 ? float2(own, other) : float2(other, own);
    }
    // At three-channel sensor saturation WB no longer carries chromatic
    // information. Fade only those blown highlights toward neutral white.
    float3 sensor = rgb / c.gains.xyz;
    float clipped = smoothstep(0.92f, 1.0f, min(sensor.r, min(sensor.g, sensor.b)));
    float3 linear = max(c.transform * mix(rgb, float3(1), clipped), 0.0f);
    if (at.x % 15 == 0 && at.y % 15 == 0) {
        uint stride = (target.get_width() + 14) / 15;
        samples[(at.y / 15) * stride + at.x / 15] = float4(linear, 1);
    }
    // Linear shadows and midtones. A differentiable shoulder preserves hue.
    float peak = max(max(linear.r,linear.g),linear.b);
    if (peak > 0.75f) linear *= (1.0f - 0.25f * exp(-4.0f * (peak-0.75f))) / peak;
    // Display P3 uses the sRGB transfer curve. Encode once into RGBA16Unorm.
    float3 encoded = select(1.055f * pow(linear, float3(1.0f/2.4f)) - 0.055f,
                            12.92f * linear, linear <= 0.0031308f);
    target.write(float4(encoded, 1), at);
}
