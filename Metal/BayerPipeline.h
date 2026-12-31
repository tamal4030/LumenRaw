#ifndef LUMEN_RAW_BAYER_PIPELINE
#define LUMEN_RAW_BAYER_PIPELINE
#include <metal_stdlib>
using namespace metal;

struct OpticalParams {
    float4 k0,k1,k2,k3;
    float4 warp,tangent;
    float4 radial,vignette;
    float4 noise; // green S, O, ISO crossover, high-ISO green balance
};
struct Calibration {
    float4 black, reciprocalRange, gains;
    float3x3 transform;
    uint4 geometry;
    float4 limits;
    OpticalParams optics;
};
static_assert(sizeof(Calibration)==272, "Calibration stride");
static_assert(__builtin_offsetof(Calibration, optics)==128, "Optics offset");

namespace bayer {
static constant float3 p3Luma = float3(0.2289746f,0.6917385f,0.0792869f);
inline float high(float3 v) { return max(v.r,max(v.g,v.b)); }
inline float low(float3 v) { return min(v.r,min(v.g,v.b)); }
inline uint site(int2 p) { return uint((p.x&1)|((p.y&1)<<1)); }
inline uint channel(int2 p,uint red) {
    uint i=site(p)^red;
    return i==3u ? 2u : min(i,1u);
}
inline uint2 reflectSite(int2 p,int2 last) {
    return uint2(last-int2(abs(last-int2(abs(p)))));
}
inline float supported(float4 a) { return max(min(a.x,a.y),min(a.z,a.w)); }

inline float opposed(float a,float b) {
    float r=0.5f*(pow(max(a,0.0f),1.0f/3.0f)+pow(max(b,0.0f),1.0f/3.0f));
    return r*r*r;
}

inline float poly4(float4 k,float x,float carry) {
    return (((carry*x+k.w)*x+k.z)*x+k.y)*x+k.x;
}
inline float pull(float r,constant OpticalParams& o) {
    float t=clamp(r,o.warp.z,o.warp.w);
    float top=(o.k3.z*t+o.k3.y)*t+o.k3.x;
    float f=poly4(o.k0,t,poly4(o.k1,t,poly4(o.k2,t,top)));
    if (!(f>0.001f)) return 1.0f;
    return o.k3.w!=0.0f ? 1.0f/f : f;
}
inline float falloff(float r2,constant OpticalParams& o) {
    return clamp(1.0f+o.tangent.w*r2*poly4(o.radial,r2,o.vignette.x),0.0f,16.0f);
}
inline float4 cubic(float t) {
    float t2=t*t,t3=t2*t;
    return float4(-0.5f*t+t2-0.5f*t3,1.0f-2.5f*t2+1.5f*t3,
                  0.5f*t+2.0f*t2-1.5f*t3,0.5f*(t3-t2));
}
inline float2 relative(float2 point,float2 dim,float2 center) {
    float2 c=dim*center;
    return (point-c)/length(max(c,dim-c));
}
inline float3 lens(texture2d<float,access::read> rgb,uint2 at,constant OpticalParams& o) {
    float2 dim=float2(float(rgb.get_width()),float(rgb.get_height()));
    float2 point=float2(at)+0.5f;
    float3 result;
    if (o.tangent.z==0.0f) result=rgb.read(at).rgb;
    else {
        float2 c=dim*o.warp.xy;
        float m=length(max(c,dim-c));
        float2 d=(point-c)/m;
        float r2=dot(d,d);
        float2 tang=o.tangent.yx;
        float2 pos=c+m*(d*pull(sqrt(r2),o)+r2*tang+2.0f*d*dot(d,tang))-0.5f;
        pos=clamp(pos,float2(0),dim-1.0f);
        int2 p=int2(pos);
        float4 wx=cubic(fract(pos.x)),wy=cubic(fract(pos.y));
        float3 lo(1e30f),hi(-1e30f);
        result=float3(0);
        for (int y=0;y<4;++y) {
            float3 row(0);
            for (int x=0;x<4;++x) {
                int2 q=clamp(p+int2(x,y)-1,int2(0),int2(dim)-1);
                float3 f=rgb.read(uint2(q)).rgb;
                row+=wx[x]*f;
                if (x>=1 && x<=2 && y>=1 && y<=2) { lo=min(lo,f); hi=max(hi,f); }
            }
            result+=wy[y]*row;
        }
        result=clamp(result,lo,hi);
    }
    float2 v=relative(point,dim,o.vignette.yz);
    return o.vignette.w==0.0f ? result : result*falloff(min(dot(v,v),1.0f),o);
}

constant float3x3 AGX_P3_IN = float3x3(
    float3(0.650047f,0.138215f,0.086884f),float3(0.260556f,0.745977f,0.108831f),
    float3(0.089397f,0.115808f,0.804285f));
constant float3x3 AGX_P3_OUT = float3x3(
    float3(1.673294f,-0.288017f,-0.141787f),float3(-0.569275f,1.467275f,-0.137046f),
    float3(-0.104019f,-0.179258f,1.278833f));

inline float3 tone(float3 rgb,uint look,float2 noise) {
    rgb=select(float3(0),rgb,isfinite(rgb));
    float y=max(0.0f,dot(rgb,p3Luma));
    if (!(y>0.0f)) return float3(0);
    // The noise model is in linear working units. Below 3 sigma,
    // ease both the toe and chroma without imposing a positive black.
    float sigma=sqrt(max(0.0f,noise.x*y+noise.y));
    float sn=smoothstep(0.0f,max(1e-8f,3.0f*sigma),y);
    rgb=mix(float3(y),rgb,sn)*(0.7f+0.3f*sn);
    float ev=look==2u ? 0.15f : (look==3u ? 0.35f : 0.0f);
    float power=look==2u ? 1.10f : (look==3u ? 1.18f : 1.0f);
    float sat=look==2u ? 1.08f : (look==3u ? 0.80f : 1.0f);
    float3 v=max(AGX_P3_IN*(rgb*exp2(ev)),1e-10f);
    float3 x=saturate((log2(v)+12.47393f)/16.5f);
    float3 p=(((((15.5f*x-40.14f)*x+31.96f)*x-6.868f)*x+0.4298f)*x+0.1191f)*x;
    p=pow(saturate(p/1.0009f),float3(power));
    float l=dot(p,float3(0.2627f,0.6780f,0.0593f));
    float3 out=AGX_P3_OUT*max(l+sat*(p-l),0.0f);
    // Bring only outside-P3 values back along a line to neutral.
    float extent=max((high(out)-l)/max(1.0f-l,1e-6f),(l-low(out))/max(l,1e-6f));
    return pow(saturate(l+(out-l)/max(1.0f,extent)),float3(2.2f));
}
inline float hdrGain(float3 scene,float3 sdr) {
    // A single bounded luminance gain preserves the rendered hue. Anchor
    // the entire shadow range to the base, even in a missing RGB channel.
    float light=dot(scene,p3Luma);
    if (!isfinite(light) || !(light>1.0f)) return 1.0f;
    return 1.0f+smoothstep(0.25f,0.75f,dot(sdr,p3Luma))*clamp(light-1.0f,0.0f,7.0f);
}
// Reuse the unused skip-last component of the 16-bit master. Zero
// denotes a protected shadow. Other codes map linearly from 1 to 8.
inline float gainCode(float3 scene,float3 sdr) {
    if (dot(sdr,p3Luma)<=0.25f) return 0.0f;
    return (1.0f+(hdrGain(scene,sdr)-1.0f)*(65534.0f/7.0f))/65535.0f;
}
inline float3 encodeP3(float3 linear) {
    return select(1.055f*pow(max(linear,0.0f),float3(1.0f/2.4f))-0.055f,
                  12.92f*linear,linear<=0.0031308f);
}
}
#endif
