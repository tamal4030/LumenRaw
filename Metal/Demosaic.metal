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

// Estimate local color differences from phase-balanced CFA samples.
// Keep the signed MHC luminance exactly. Only blend chroma within the
// sensor noise envelope, tapering to zero across edges and highlights.
inline float3 cleanChroma(Mosaic raw, int2 p, constant Calibration& c,
                          bayer::Stencil tile, float3 linear) {
    float noise=c.limits.z;
    float spread=bayer::largestTap(abs(tile.cross2-tile.center));
    // At base ISO the read-noise estimate is at the old zero-weight
    // endpoint. Allow a modest correction even there, strongest on UW.
    bool ultra=c.geometry.z==0u;
    float base=ultra ? 0.86f : 0.42f;
    float weight=mix(base,1.0f,smoothstep(0.001875f,0.0042f,noise)) *
        (1.0f-smoothstep(4.0f*noise,12.0f*noise,spread)) *
        (1.0f-smoothstep(0.12f,0.4f,bayer::evidence(tile)));
    if (weight<=0.0f) return linear;
    // Phase-balanced binomials. Widen only the UW shadow chroma estimate.
    // Each parity sums to 8 (5 taps) or 32 (7 taps) per axis.
    bool wideKernel=ultra;
    int radius=wideKernel ? 3 : 2;
    constexpr float smallWeights[7]={0.0f,1.0f,4.0f,6.0f,4.0f,1.0f,0.0f};
    constexpr float largeWeights[7]={1.0f,6.0f,15.0f,20.0f,15.0f,6.0f,1.0f};
    float4 sites(0);
    for (int j=-radius;j<=radius;++j) for (int i=-radius;i<=radius;++i) {
        int2 q=p+int2(i,j);
        float k=wideKernel ? largeWeights[i+3]*largeWeights[j+3] : smallWeights[i+3]*smallWeights[j+3];
        sites[bayer::site(q)^c.geometry.z]+=sensorCode(raw,q,c)*k;
    }
    float divisor=wideKernel ? 1024.0f : 64.0f;
    float3 localP3=c.transform*(float3(sites.x,0.5f*(sites.y+sites.z),sites.w)*c.gains.xyz/divisor);
    float baseline=dot(c.transform*float3(1.0f),bayer::p3Luma);
    float bound=max(0.0001f,noise*baseline);
    // Near-neutral patches whose color is below the local read-noise
    // floor should not acquire random red/blue flecks from WB gain.
    float confidence=smoothstep(bound,3.0f*bound,bayer::high(localP3)-bayer::low(localP3));
    float3 delta=mix(float3(dot(localP3,bayer::p3Luma)),localP3,confidence)-linear;
    delta-=float3(dot(delta,bayer::p3Luma));
    weight*=1.0f-smoothstep(3.0f*bound,9.0f*bound,bayer::high(abs(delta)));
    return linear+weight*delta;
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
    float3 balanced = cleanChroma(raw,p,c,tile,c.transform*rgb);
    float3 linear = bayer::recover(balanced,bayer::evidence(tile),c.limits.xy);
    // Purple fringe on the dark side of a bright edge. Require both
    // red and blue excess, nearby sensor saturation and a steep gradient.
    // Preserve signed luminance, even for negative MHC lobes.
    float neighbor = max(bayer::largestTap(tile.corners),
                         max(bayer::largestTap(tile.cross1),bayer::largestTap(tile.cross2)));
    float purple = min(linear.r,linear.b)-linear.g;
    float luma = dot(linear,bayer::p3Luma);
    float mask = smoothstep(0.015f,0.09f,purple/max(0.05f,luma));
    // The UW fringe can extend past the MHC footprint. Require a bright
    // pair on the same ray so an isolated hot pixel cannot desaturate it.
    if (mask>0.0f && c.geometry.z==0u && neighbor<c.limits.y) {
        constexpr int2 rays[4]={int2(-1,0),int2(1,0),int2(0,-1),int2(0,1)};
        for (uint i=0u;i<4u;++i) {
            float nearCode=sensorCode(raw,p+3*rays[i],c);
            float farCode=sensorCode(raw,p+4*rays[i],c);
            neighbor=max(neighbor,min(nearCode,farCode));
        }
    }
    float edge = smoothstep(0.75f*c.limits.x,c.limits.y,neighbor) *
                 smoothstep(0.22f,0.55f,neighbor-tile.center);
    linear = mix(linear,float3(luma),0.88f*mask*edge);
    if (at.x % 15 == 0 && at.y % 15 == 0) {
        uint stride = (target.get_width()+14)/15;
        samples[(at.y/15)*stride+at.x/15] = float4(linear,1);
    }
    float3 display = bayer::proDisplay(linear/c.limits.w,c.geometry.w != 0u,c.limits.z);
    target.write(float4(bayer::encodeP3(display),1),at);
}

kernel void highlightRamp(device float4 *out [[buffer(0)]], uint i [[thread_position_in_grid]]) {
    float x = float(i)/8191.0f;
    float3 rgb = x*float3(2.28f,1.0f,1.88f);
    float3 p = bayer::recover(rgb,x,float2(0.78353f,0.83354f));
    out[i] = float4(bayer::naturalY(2.20f*x,0.001875f),dot(p,bayer::p3Luma),
                    dot(rgb,bayer::p3Luma),bayer::high(p));
}
