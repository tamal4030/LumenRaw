#include "BayerPipeline.h"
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
inline float sensorCode(Mosaic raw, int2 p, constant Calibration& c) {
    uint i = bayer::site(p);
    uint2 q = bayer::reflectSite(p,int2(raw.get_width(),raw.get_height())-1);
    return (float(raw.read(q).r)*c.gains.w-c.black[i])*c.reciprocalRange[i];
}

kernel void developBayer(Mosaic raw [[texture(0)]], texture2d<float, access::write> target [[texture(1)]],
                         constant Calibration& c [[buffer(0)]], device float4* samples [[buffer(1)]],
                         uint2 at [[thread_position_in_grid]]) {
    constexpr int2 x(1,0), y(0,1);
    int2 p = int2(at+c.geometry.xy);
    bayer::Stencil tile = {
        sensorCode(raw,p,c),
        float4(sensorCode(raw,p-x,c), sensorCode(raw,p+x,c), sensorCode(raw,p-y,c), sensorCode(raw,p+y,c)),
        float4(sensorCode(raw,p-x-y,c), sensorCode(raw,p+x+y,c), sensorCode(raw,p+x-y,c), sensorCode(raw,p-x+y,c)),
        float4(sensorCode(raw,p-2*x,c), sensorCode(raw,p+2*x,c), sensorCode(raw,p-2*y,c), sensorCode(raw,p+2*y,c))
    };
    float3 rgb = bayer::mhc(tile,bayer::site(p)^c.geometry.z,c.gains.xyz);
    float3 linear = bayer::recover(c.transform*rgb,bayer::evidence(tile),c.limits.xy);
    if (at.x % 15 == 0 && at.y % 15 == 0) {
        uint stride = (target.get_width()+14)/15;
        samples[(at.y/15)*stride+at.x/15] = float4(linear,1);
    }
    float3 display = bayer::proDisplay(linear/c.limits.w,c.geometry.w != 0u,c.limits.z);
    target.write(float4(bayer::encodeP3(display),1),at);
}

kernel void highlightRamp(device float4 *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    float x = float(i)/4095.0f;
    float3 rgb = x*float3(2.28f,1.0f,1.88f);
    float3 p = bayer::recover(rgb,x,float2(0.78353f,0.83354f));
    out[i] = float4(bayer::naturalY(1.263f*x,0.001875f),dot(p,bayer::p3Luma),
                    dot(rgb,bayer::p3Luma),bayer::high(p));
}
